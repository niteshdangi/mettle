interface Source { type Item; }
interface Mark<T> { fn accepts(read value: T): bool; }

copy type Good {}
copy type Wrong {}
type Box<T> { value: T }
type Linked<T, U> { value: T; item: U }

extend Good implements Source { type Item = i32 }
extend Wrong implements Source { type Item = bool }
extend<T: Source<Item = i32>> Box<T> implements Mark<T> {
    fn accepts(read value: T): bool { true }
}
extend<T: Source<Item = U>, U> Linked<T, U> implements Mark<T> {
    fn accepts(read value: T): bool { true }
}

fn accepts<T, M: Mark<T>>(read item: M, read value: T): bool { item.accepts(value) }

fn main(): i32 {
    let box = Box(Good())
    let linked = Linked(Good(), 42)
    if accepts(box, Good()) && accepts(linked, Good()) && box.accepts(Good()) && linked.accepts(Good()) { 0 } else { 1 }
}
