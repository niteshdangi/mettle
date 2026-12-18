import core.clone.Clone
import core.default.Default

interface Source { type Item; }
interface BoundedSource { type Item: Clone + Default; }
interface Other {}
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
extend Owner implements BoundedSource { type Item = Value }
extend Owner implements Other {}

@derive(Clone, Default)
type Holder<I: Source> where I.(Source).Item: Clone + Default {
    field: I.Item
}

@derive(Clone, Default)
type Marked<I: Source + Sized> where I.(Source).Item: Clone + Default {
    field: I.Item
}

@derive(Clone, Default)
type Multiple<I: Source + Other> where I.(Source).Item: Clone + Default {
    field: I.Item
}

@derive(Clone, Default)
type Bounded<I: BoundedSource> { field: I.Item }

fn duplicate<T: Clone>(read value: T): T { value.clone() }
fn default<T: Default>(): T { T.(Default).default() }

fn main(): i32 {
    let value = default<Holder<Owner>>()
    if value.field.number != 7 { return 1 }
    let cloned = duplicate(read value)
    if cloned.field.number != 8 { return 2 }
    if value.field.number != 7 { return 3 }
    let marked = duplicate(read default<Marked<Owner>>())
    if marked.field.number != 8 { return 4 }
    let multiple = duplicate(read default<Multiple<Owner>>())
    if multiple.field.number != 8 { return 5 }
    let bounded = duplicate(read default<Bounded<Owner>>())
    if bounded.field.number != 8 { return 6 }
    0
}
