copy type Source<region r> { value: read i32 from r }
enum Regional<region r, T> { Empty, Borrowed(read T from r), Stored(Source<region r>) }

fn use_enum<region r>(read value: i32 from r): i32 {
    let source = Source(read value)
    let stored: Regional<region r, i32> = Regional.Stored(source)
    let borrowed: Regional<region r, i32> = Regional.Borrowed(read value)
    let left = match stored {
        Regional.Stored(item) => *item.value,
        _ => 0
    }
    let right = match borrowed {
        Regional.Borrowed(item) => *item,
        _ => 0
    }
    left + right
}

fn main(): i32 {
    let value = 21
    if use_enum(value) == 42 { 0 } else { 1 }
}
