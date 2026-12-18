module contracts { pub interface Source { type Item; } }

type First {}
type Second {}
type Third {}
extend First implements contracts.Source { type Item = Second }
extend Second implements contracts.Source { type Item = Third }
extend Third implements contracts.Source { type Item = i32 }

type Wrapped<T> { value: T }
extend<T: contracts.Source> Wrapped<T> implements contracts.Source {
    type Item = T.(contracts.Source).Item
}

type Nested<T: contracts.Source> where T.(contracts.Source).Item: contracts.Source {
    value: T.(contracts.Source).Item.(contracts.Source).Item
}

fn main(): i32 {
    let wrapped = Wrapped(First())
    let _ = wrapped
    let nested = Nested<First>(Third())
    let _ = nested
    0
}
