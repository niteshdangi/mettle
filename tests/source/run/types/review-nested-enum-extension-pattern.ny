copy enum Inner<T> { Value(T) }
copy enum Outer<T> { Value(T) }
copy enum Other<T> { Value(T) }

interface Nested<T> { type Item; }
extend<T> Outer<Inner<T>> implements Nested<T> { type Item = T }

type IntHolder<T: Nested<i32>> { value: T.(Nested<i32>).Item }
type BoolHolder<T: Nested<bool>> { value: T.(Nested<bool>).Item }

fn main(): i32 {
    let integer = IntHolder<Outer<Inner<i32>>>(42)
    let boolean = BoolHolder<Outer<Inner<bool>>>(true)
    let nested = Outer<Inner<i32>>.Value(Inner<i32>.Value(7))
    let other = Other<Inner<i32>>.Value(Inner<i32>.Value(8))
    if integer.value != 42 || !boolean.value { return 1 }
    match nested { Outer.Value(value) => match value { Inner.Value(number) => if number != 7 { return 2 } } }
    match other { Other.Value(value) => match value { Inner.Value(number) => if number != 8 { return 3 } } }
    0
}
