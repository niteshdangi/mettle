import core.clone.Clone
import core.default.Default

interface Source { type Item; }
type Owner {}
type Value { number: i32 }
extend Value {
    fn clone(): Value { Value(-1) }
    static fn default(): Value { Value(-1) }
}
extend Value implements Clone {
    fn clone(): Value { Value(self.number + 1) }
}
extend Value implements Default {
    static fn default(): Value { Value(7) }
}
extend Owner implements Source { type Item = Value }

@derive(Clone, Default)
type Holder<I: Source> where I.(Source).Item: Clone + Default {
    field: I.(Source).Item
}

fn duplicate<T: Clone>(read value: T): T { value.clone() }
fn default<T: Default>(): T { T.(Default).default() }

fn main(): i32 {
    let value = default<Holder<Owner>>()
    if value.field.number != 7 { return 1 }
    let cloned = duplicate(read value)
    if cloned.field.number != 8 || value.field.number != 7 { return 2 }
    0
}
