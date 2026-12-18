copy type Source<region r> { value: read i32 from r }

fn use_array<region r>(read value: i32 from r): i32 {
    let source = Source(read value)
    let array: [Source<region r>; 2] = [source, source]
    *array[0].value + *array[1].value
}

fn main(): i32 {
    let value = 21
    if use_array(value) == 42 { 0 } else { 1 }
}
