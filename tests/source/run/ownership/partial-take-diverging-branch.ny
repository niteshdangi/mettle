type Item {
    value: i32
    drop {}
}

type Pair {
    first: Item
    second: Item
}

fn inspect(read item: Item): i32 { item.value }

fn select(take pair: Pair, take_first: bool): i32 {
    if take_first {
        let first = take pair.first
        return inspect(first)
    }
    inspect(pair.first) + inspect(pair.second)
}

fn join(take pair: Pair, take extra: Item, take_first: bool): i32 {
    let value = if take_first {
        let first = take pair.first
        inspect(first)
    } else { 0 }
    value + inspect(pair.second) + inspect(extra)
}

fn main(): i32 {
    if select(Pair(Item(17), Item(25)), true) == 17 &&
        select(Pair(Item(17), Item(25)), false) == 42 &&
        join(Pair(Item(17), Item(25)), Item(3), true) == 45 &&
        join(Pair(Item(17), Item(25)), Item(3), false) == 28 { 0 } else { 1 }
}
