type Item {
    value: i32
    drop {}
}

fn load(mode: i32): Item? throws i32 {
    if mode == 0 { return present(Item(42)) }
    if mode == 1 { return none }
    throw 1
}

fn read_item(mode: i32): i32 {
    let item = match take capture load(mode) {
        success(present(value)) => take value,
        success(none) => { return -1 },
        failure(_) => { return -2 }
    }
    item.value
}

fn read_item_none_first(mode: i32): i32 {
    let item = match take capture load(mode) {
        success(none) => { return -1 },
        success(present(value)) => take value,
        failure(_) => { return -2 }
    }
    item.value
}

fn main(): i32 {
    if read_item(0) == 42 && read_item(1) == -1 && read_item(2) == -2 &&
        read_item_none_first(0) == 42 && read_item_none_first(1) == -1 &&
        read_item_none_first(2) == -2 { 0 } else { 1 }
}
