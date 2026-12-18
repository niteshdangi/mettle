module contracts {
    pub interface Source { type Item; }
    pub interface Choice<T> { type Item; }
}

copy type First {}
copy type Second {}
type Wrapped<T> { value: T }
type Input<T> { value: T }
type Output<T> { value: T }

extend First implements contracts.Source { type Item = Second }
extend Second implements contracts.Source { type Item = i32 }
extend<T> Wrapped<T> implements contracts.Source { type Item = T }
extend<T> Wrapped<T> implements contracts.Choice<i32> { type Item = i32 }
extend<T> Wrapped<T> implements contracts.Choice<bool> { type Item = bool }
extend<T> Wrapped<T> implements contracts.Choice<First> { type Item = T }
extend<T> Input<T> implements contracts.Source {
    type Item = Wrapped<T>.(contracts.Choice<First>).Item
}
extend<T: contracts.Source> Output<T> implements contracts.Source {
    type Item = Wrapped<T>.(contracts.Source).Item.(contracts.Source).Item
}

fn input<T: contracts.Source<Item = i32>>(read value: T): i32 { 0 }
fn output<T: contracts.Source<Item = Second>>(read value: T): i32 { 0 }
fn qualified<T: contracts.Choice<i32>>(read value: T, take item: T.(contracts.Choice<i32>).Item): T.(contracts.Choice<i32>).Item { take item }
fn unqualified<T: contracts.Choice<i32>>(read value: T, take item: T.Item): T.Item { take item }

fn main(): i32 {
    let input_value = Input(42)
    let output_value = Output(First())
    let wrapped = Wrapped(First())
    if qualified(wrapped, 42) != 42 || unqualified(wrapped, 42) != 42 { return 1 }
    input(input_value) + output(output_value)
}
