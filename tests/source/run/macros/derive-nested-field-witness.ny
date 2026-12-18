import core.clone.Clone
import core.default.Default

interface Source { type Item; }
type Owner {}
type Value { number: i32 }
extend Value { fn clone(): Value { Value(-1) } }
extend Value implements Clone {
    fn clone(): Value { Value(self.number + 1) }
}
extend Owner implements Source { type Item = Value }

@derive(Clone, Default)
type Holder<I: Source> where I.(Source).Item: Clone {
    field: I.Item?
}

fn duplicate<T: Clone>(read value: T): T { value.clone() }
fn default<T: Default>(): T { T.(Default).default() }

fn main(): i32 {
    let empty = default<Holder<Owner>>()
    if empty.field.is_present() { return 1 }
    let holder = Holder<Owner>(present(Value(12)))
    let cloned = duplicate(read holder)
    match cloned.field {
        present(field) => { if field.number != 13 { return 2 } },
        none => { return 3 }
    }
    match holder.field {
        present(field) => { if field.number != 12 { return 4 } },
        none => { return 5 }
    }
    0
}
