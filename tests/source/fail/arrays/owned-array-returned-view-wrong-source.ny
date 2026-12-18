// expect-error: ownership 5:5 returned view escapes local storage or its declared input sources

type Box { value: i32 }
fn wrong(read first: [Box; 2], read second: [Box; 2]): read [Box; 2] from second {
    read first
}

fn main(): i32 {
    let first = [Box(20), Box(22)]
    let second = [Box(19), Box(23)]
    let _ = wrong(first, second)
    0
}
