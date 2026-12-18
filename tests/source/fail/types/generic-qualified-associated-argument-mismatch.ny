// expect-error: type 14:24 expected i32, found bool
module contracts { pub interface Choice<T> { type Item; } }

type Wrapped<T> { value: T }
extend<T> Wrapped<T> implements contracts.Choice<i32> { type Item = i32 }
extend<T> Wrapped<T> implements contracts.Choice<bool> { type Item = bool }

fn qualified<T: contracts.Choice<i32>>(read value: T, take item: T.(contracts.Choice<i32>).Item): T.(contracts.Choice<i32>).Item {
    take item
}

fn main(): i32 {
    let wrapped = Wrapped(0)
    qualified(wrapped, true)
    0
}
