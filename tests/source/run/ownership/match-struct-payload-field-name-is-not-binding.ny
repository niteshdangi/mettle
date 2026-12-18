type Owned { value: i32 }
enum Value { Fields { item: Owned, other: i32 } }
fn consume(take value: Owned): i32 { value.value }
fn extract(take value: Value): i32 {
    match take value {
        Value.Fields { item: other, other: _ } => consume(other)
    }
}
fn extract_owned(take value: Value): Owned {
    match take value {
        Value.Fields { item: other, other: _ } => other
    }
}
fn inspect(value: Value): i32 {
    match value {
        Value.Fields { item: other, other: number } => other.value + number
    }
}
fn main(): i32 {
    if extract(Value.Fields { item: Owned(40), other: 2 }) == 40 &&
        extract_owned(Value.Fields { item: Owned(42), other: 0 }).value == 42 &&
        inspect(Value.Fields { item: Owned(20), other: 22 }) == 42 &&
        inspect_nested(NestedValue.Fields { inner: Inner.Ready }) == 42 &&
        take_nested(NestedValue.Fields { inner: Inner.Ready }) == 42 { 0 } else { 1 }
}

enum Inner { Ready }
enum NestedValue { Fields { inner: Inner } }
fn inspect_nested(value: NestedValue): i32 {
    match value {
        NestedValue.Fields { inner: bound } => match bound { Inner.Ready => 42 }
    }
}
fn take_nested(take value: NestedValue): i32 {
    match take value {
        NestedValue.Fields { inner: bound } => match take bound { Inner.Ready => 42 }
    }
}
