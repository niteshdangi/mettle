import core.clone.Clone
import core.default.Default

interface Source { type Item; }
type Owner {}
extend Owner implements Source { type Item = i32 }

@derive(Clone, Default)
type Holder<I: Source> where I.(Source).Item: Clone + Default {
    field: I.(Source).Item
}

fn duplicate<T: Clone>(read value: T): T { value.clone() }
fn default<T: Default>(): T { T.(Default).default() }

fn main(): i32 {
    let value = default<Holder<Owner>>()
    if value.field != 0 { return 1 }
    let cloned = duplicate(read value)
    if cloned.field != 0 { return 2 }
    0
}
