import alloc.vec.List

type Entry { value: i32 }

fn change(mut entries: List<List<Entry>>): Unit {
    let entry = mut entries[0usize][0usize]
    entry.value += 2
}

fn main(): i32 {
    var group = List<Entry>()
    group.push(Entry(40))
    var entries = List<List<Entry>>()
    entries.push(take group)
    change(mut entries)
    if entries[0usize][0usize].value == 42 { 0 } else { 1 }
}
