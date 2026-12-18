copy type Source<region r> { value: read i32 from r }

fn use_effect<region r>(read value: i32 from r): i32 {
    let source = Source(read value)
    let result: Outcome<[Source<region r>; 2], i32> = success([source, source])
    match result {
        success(stored) => *stored[0].value + *stored[1].value,
        failure(_) => 0
    }
}

fn main(): i32 {
    let value = 21
    if use_effect(value) == 42 { 0 } else { 1 }
}
