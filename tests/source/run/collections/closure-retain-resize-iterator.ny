// profiles: debug release
import core.iter.{Iterator, OwnedIterable}

type Counter { current: i32; end: i32 }
extend Counter implements Iterator {
    type Item = i32
    mut fn next(): i32? {
        if self.current >= self.end { return none }
        let value = self.current
        self.current += 1
        present(value)
    }
}

fn main(): i32 {
    var values = alloc.vec.new<i32>()
    var next = 1
    values.resize_with(5usize, fn(): i32 { let value = next; next += 1; value })
    assert(next == 6 && values.len() == 5usize, "resize invokes the generator for each new element")
    values.resize_with(5usize, fn(): i32 { panic("equal length must not call the generator") })
    values.resize_with(2usize, fn(): i32 { panic("shrinking must not call the generator") })
    assert(next == 6 && values.len() == 2usize, "shrinking leaves the generator uncalled")
    var visits = 0
    values.retain(fn(read value: i32): bool { visits += 1; value == visits })
    assert(visits == 2 && values.len() == 2usize, "retain visits each element")
    values.retain_mut(fn(mut value: i32): bool { value += 10; value != 11 })
    assert(values.len() == 1usize && values[0usize] == 12, "retain_mut preserves mutations")

    var sequence = [3, 4, 5].into_iter()
    assert(sequence.next() == present(3), "iterator yields the first item")
    assert(sequence.nth(1usize) == present(5), "nth skips exactly one item")
    assert(sequence.next().is_none() && sequence.next().is_none(), "exhaustion is stable")
    var source = [1, 2, 3, 4].into_iter()
    var observed = 0
    assert(source.any(fn(take value: i32): bool { observed += 1; value == 2 }), "any stops at a match")
    assert(observed == 2 && source.next() == present(3), "any leaves the unvisited suffix")
    var counted = Counter(1, 4)
    assert(counted.next() == present(1), "a concrete iterator advances directly")
    var total = 0
    for value in mut counted { total += value }
    assert(total == 5 && counted.next().is_none(), "for uses the same concrete iterator and preserves exhaustion")
    0
}
