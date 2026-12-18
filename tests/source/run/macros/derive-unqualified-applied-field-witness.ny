import core.clone.Clone

interface Source<T> { type Item; }
interface Other {}
type Owner {}
type Value { number: i32 }
extend Value { fn clone(): Value { Value(-1) } }
extend Value implements Clone {
    fn clone(): Value { Value(self.number + 1) }
}
extend Owner implements Source<i32> { type Item = Value }
extend Owner implements Source<bool> { type Item = bool }
extend Owner implements Other {}

@derive(Clone)
type Bounded<I: Sized + Source<i32>> where I.(Source<i32>).Item: Clone {
    field: I.Item
}

@derive(Clone)
type Constrained<I: Other + Source<i32>> where I.(Source<i32>).Item: Clone {
    field: I.Item
}

interface BoundedSource<T> { type Item: Clone; }
extend Owner implements BoundedSource<i32> { type Item = Value }

@derive(Clone)
type Associated<I: Sized + BoundedSource<i32>> { field: I.Item }

fn duplicate<T: Clone>(read value: T): T { value.clone() }

fn main(): i32 {
    let bounded = Bounded<Owner>(Value(10))
    let cloned = duplicate(read bounded)
    if cloned.field.number != 11 || bounded.field.number != 10 { return 1 }
    let constrained = Constrained<Owner>(Value(20))
    let cloned = duplicate(read constrained)
    if cloned.field.number != 21 || constrained.field.number != 20 { return 2 }
    let associated = Associated<Owner>(Value(30))
    let cloned = duplicate(read associated)
    if cloned.field.number != 31 || associated.field.number != 30 { return 3 }
    0
}
