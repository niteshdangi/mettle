import core.iter.Iterator

type Cursor<region r> {
    values: read [usize] from r
    index: usize
}

extend<region r> Cursor<region r> implements Iterator {
    type Item = usize

    mut fn next(): usize? {
        if self.index == self.values.len() { return none }
        let value = self.values[self.index]
        self.index += 1usize
        present(value)
    }

    fn size_hint(): (usize, usize?) {
        let remaining = self.values.len() - self.index
        (remaining, present(remaining))
    }
}

fn sum<region r>(read values: [usize] from r): usize {
    var total = 0usize
    for value in Cursor(read values, 0usize) { total += value }
    total
}

fn main(): i32 {
    let entries = [7usize, 11usize]
    if sum(read entries[..]) == 18usize { 0 } else { 1 }
}
