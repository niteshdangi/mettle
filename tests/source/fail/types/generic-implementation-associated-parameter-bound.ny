// expect-error: type 18:8 no implementation of

interface Source { type Item; }
interface Mark<T> { fn accepts(read value: T): bool; }

copy type Good {}
type Linked<T, U> { value: T; item: U }

extend Good implements Source { type Item = i32 }
extend<T: Source<Item = U>, U> Linked<T, U> implements Mark<T> {
    fn accepts(read value: T): bool { true }
}

fn accepts<T, M: Mark<T>>(read item: M, read value: T): bool { item.accepts(value) }

fn main(): i32 {
    let linked = Linked(Good(), true)
    if accepts(linked, Good()) { 0 } else { 1 }
}
