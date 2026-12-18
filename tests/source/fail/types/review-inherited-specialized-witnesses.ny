// expect-error: type 14:48 expected i32, found bool
interface Base<T> { fn value(): T; }
interface Mid<U>: Base<U> {}
interface Child<V>: Mid<V> {}

type Number { value: i32 }
extend Number implements Base<i32> { fn value(): i32 { self.value } }
extend Number implements Base<bool> { fn value(): bool { true } }
extend Number implements Mid<i32> {}
extend Number implements Mid<bool> {}
extend Number implements Child<i32> {}
extend Number implements Child<bool> {}

fn boolean<T: Child<bool>>(read value: T): i32 { value.value() }

fn main(): i32 {
    let number = Number(40)
    boolean(read number)
}
