// expect-error: type 20:26 unsatisfied interface obligation
// expect-error-count: 1
import core.clone.Clone

interface Source<T> { type Item; }
interface Other {}
type Owner {}
type Value { number: i32 }
extend Value { fn clone(): Value { Value(self.number) } }
extend Owner implements Source<i32> { type Item = Value }
extend Owner implements Source<bool> { type Item = bool }
extend Owner implements Other {}

@derive(Clone)
type Holder<I: Other + Source<i32>> where I.(Source<i32>).Item: Clone {
    field: I.Item
}

fn duplicate<T: Clone>(read value: T): T { value.clone() }
fn main(): i32 { let _ = duplicate(read Holder<Owner>(Value(1))); 0 }
