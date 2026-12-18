// expect-error: name 16:15 unresolved or inaccessible function

interface Source { type Item; }
interface Mark<T> { fn accepts(read value: T): bool; }

copy type Good {}
type Linked<T, U> { value: T; item: U }

extend Good implements Source { type Item = i32 }
extend<T: Source<Item = U>, U> Linked<T, U> implements Mark<T> {
    fn accepts(read value: T): bool { true }
}

fn main(): i32 {
    let linked = Linked(Good(), true)
    if linked.accepts(Good()) { 0 } else { 1 }
}
