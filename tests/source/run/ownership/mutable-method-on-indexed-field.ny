import alloc.vec.List

copy type Counter { value: usize }

extend Counter {
    mut fn change(amount: usize): Unit {
        self.value += amount
    }
}

copy type Entry { own: Counter; total: Counter }

fn main(): i32 {
    var entries = List<Entry>()
    entries.push(Entry(Counter(1usize), Counter(4usize)))
    entries[0usize].total.change(2usize)
    if entries[0usize].own.value == 1usize && entries[0usize].total.value == 6usize { 0 } else { 1 }
}
