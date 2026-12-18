type Source<region r> { value: read i32 from r }
type Wrapped<T> { value: T }

fn use_effect<region r>(read value: i32 from r): i32 {
    let source = Source(read value)
    let result: Outcome<Source<region r>, i32> = success(source)
    match result {
        success(stored) => *stored.value,
        failure(_) => 0
    }
}

fn use_wrapped<region r>(read value: i32 from r): i32 {
    let source = Source(read value)
    let result: Outcome<Wrapped<Source<region r>>, i32> = success(Wrapped(source))
    match result {
        success(stored) => *stored.value.value,
        failure(_) => 0
    }
}

fn main(): i32 {
    let value = 42
    if use_effect(value) == 42 && use_wrapped(value) == 42 { 0 } else { 1 }
}
