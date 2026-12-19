interface Parent<T> { fn value(): T; }
interface Child: Parent<i32> {}
interface GenericParent<T> { fn accepts(read value: T): bool; }
interface GenericChild: GenericParent<i32> {}

type Number { value: i32 }
extend Number implements Parent<i32> { fn value(): i32 { self.value } }
extend Number implements Parent<bool> { fn value(): bool { true } }
extend Number implements Child {}

type GenericNumber {}
extend<T> GenericNumber implements GenericParent<T> { fn accepts(read value: T): bool { true } }
extend GenericNumber implements GenericChild {}

fn inherited<T: Child>(read value: T): i32 { value.value() }
fn generic<T: GenericChild>(read value: T): bool { value.accepts(read 7) }

fn main(): i32 {
    let number = Number(40)
    let generic_number = GenericNumber()
    if inherited(read number) == 40 && generic(read generic_number) { 0 } else { 1 }
}
