// expect-error: name 16:12 unresolved or inaccessible function

interface Source { type Item; }
interface Mark<T> { fn accepts(read value: T): bool; }

copy type Wrong {}
type Box<T> { value: T }

extend Wrong implements Source { type Item = bool }
extend<T: Source<Item = i32>> Box<T> implements Mark<T> {
    fn accepts(read value: T): bool { true }
}

fn main(): i32 {
    let box = Box(Wrong())
    if box.accepts(Wrong()) { 0 } else { 1 }
}
