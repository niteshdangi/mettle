interface Base<T> { fn value(): i32; }
interface Mid<U>: Base<U> {}
interface Child<V>: Mid<V> {}
interface Fixed: Mid<bool> {}

type Number { value: i32 }
extend Number implements Base<i32> { fn value(): i32 { self.value + 1 } }
extend Number implements Base<bool> { fn value(): i32 { self.value + 2 } }
extend Number implements Mid<i32> {}
extend Number implements Mid<bool> {}
extend Number implements Child<i32> {}
extend Number implements Child<bool> {}
extend Number implements Fixed {}

fn integer<T: Child<i32>>(read value: T): i32 { value.value() }
fn boolean<T: Child<bool>>(read value: T): i32 { value.value() }
fn fixed<T: Fixed>(read value: T): i32 { value.value() }
fn mid<T: Mid<i32>>(read value: T): i32 { value.value() }

fn main(): i32 {
    let number = Number(40)
    if integer(read number) != 41 { return 1 }
    if boolean(read number) != 42 { return 2 }
    if fixed(read number) != 42 { return 3 }
    if mid(read number) != 41 { return 4 }
    0
}
