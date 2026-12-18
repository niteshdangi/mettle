import core.clone.Clone
import core.default.Default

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

@derive(Clone, Default)
type Holder<T> { first: T; second: Value }

@derive(Clone, Default)
type Quoted<`T`> { value: T }

@derive(Clone)
enum Choice<T> { Empty, Named { value: T }, Positional(T) }

fn duplicate<T: Clone>(read value: T): T { value.clone() }
fn default<T: Default>(): T { T.(Default).default() }

fn main(): i32 {
    let holder = default<Holder<i32>>()
    if holder.first != 0 || holder.second.number != 7 { return 1 }
    let copied = duplicate(read holder)
    if copied.first != 0 || copied.second.number != 8 { return 2 }
    if holder.second.number != 7 { return 3 }
    let quoted = duplicate(read default<Quoted<i32>>())
    if quoted.value != 0 { return 8 }
    let choice = Choice.Named(value: Value(12))
    match duplicate(read choice) {
        Choice.Named(value) => { if value.number != 13 { return 4 } },
        _ => { return 5 }
    }
    let positional = Choice.Positional(Value(20))
    match duplicate(read positional) {
        Choice.Positional(value) => { if value.number != 21 { return 6 } },
        _ => { return 7 }
    }
    0
}
