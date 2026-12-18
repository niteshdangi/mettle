// expect-error: type 20:8 no implementation of

interface Source { type Item; }
interface Mark<T> { fn accepts(read value: T): bool; }

copy type Good {}
copy type Wrong {}
type Box<T> { value: T }

extend Good implements Source { type Item = i32 }
extend Wrong implements Source { type Item = bool }
extend<T: Source<Item = i32>> Box<T> implements Mark<T> {
    fn accepts(read value: T): bool { true }
}

fn accepts<T, M: Mark<T>>(read item: M, read value: T): bool { item.accepts(value) }

fn main(): i32 {
    let box = Box(Wrong())
    if accepts(box, Wrong()) { 0 } else { 1 }
}
