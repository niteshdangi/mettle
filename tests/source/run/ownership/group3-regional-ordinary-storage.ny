type Source<region r> { value: read i32 from r }
type Holder<region r> { source: Source<region r> }
type Wrapped<T> { value: T }

fn use_holder<region r>(read value: i32 from r): i32 {
    let source = Source(read value)
    let holder = Holder(source)
    *holder.source.value
}

fn use_wrapped<region r>(read value: i32 from r): i32 {
    let source = Source(read value)
    let wrapped = Wrapped(source)
    *wrapped.value.value
}

fn main(): i32 {
    let value = 42
    if use_holder(value) == 42 && use_wrapped(value) == 42 { 0 } else { 1 }
}
