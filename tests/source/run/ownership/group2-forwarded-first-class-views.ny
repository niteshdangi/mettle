fn forward(read value: (read i32)): read i32 from value {
    read *value
}

fn use_forwarded(read value: (read i32)): i32 {
    let function = forward
    *function(value)
}

fn main(): i32 {
    var value = 40
    {
        let view = read value
        if use_forwarded(view) != 40 { return 1 }
    }
    value += 2
    if value == 42 { 0 } else { 2 }
}
