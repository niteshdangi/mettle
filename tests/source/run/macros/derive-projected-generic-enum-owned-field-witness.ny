import core.clone.Clone

interface Source { type Item; }
type Owner {}
type Value { number: i32 }
extend Value { fn clone(): Value { Value(-1) } }
extend Value implements Clone {
    fn clone(): Value { Value(self.number + 1) }
}
extend Owner implements Source { type Item = Value }

@derive(Clone)
enum Choice<I: Source> where I.(Source).Item: Clone {
    Empty,
    Named { field: I.(Source).Item },
    Positional(I.Item)
}

fn duplicate<T: Clone>(read value: T): T { value.clone() }

fn main(): i32 {
    let named = Choice<Owner>.Named(field: Value(10))
    match duplicate(read named) {
        Choice.Named(field) => { if field.number != 11 { return 1 } },
        _ => { return 2 }
    }
    match named {
        Choice.Named(field) => { if field.number != 10 { return 3 } },
        _ => { return 4 }
    }
    let positional = Choice<Owner>.Positional(Value(20))
    match duplicate(read positional) {
        Choice.Positional(field) => { if field.number != 21 { return 5 } },
        _ => { return 6 }
    }
    match duplicate(read Choice<Owner>.Empty) {
        Choice.Empty => {},
        _ => { return 7 }
    }
    0
}
