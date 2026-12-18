// profiles: debug release
import core.iter
import core.iter.Iterator

fn positive(read value: i32): bool { value > 0 }

fn main(): i32 {
    let double = fn(take value: i32): i32 { value * 2 }
    assert(iter.range(1, 4).map(double).sum<i32>() == 12, "map accepts a named local closure")

    let even = fn(read value: i32): bool { value % 2 == 0 }
    assert(iter.range(0, 6).filter(even).count() == 3usize, "filter accepts a named local predicate")

    let base = 3
    let over_base = fn(read value: i32): bool { positive(value) && value > base }
    assert(iter.range(1, 6).filter(over_base).count() == 2usize, "a named predicate captures a copy and calls a global function")

    let offset = 10
    let shifted = take fn(take value: i32): i32 { value + offset }
    assert(iter.range(1, 4).map(shifted).sum<i32>() == 36, "map builds a named closure's owned copy capture")

    let mapper = fn(take value: i32): i32 { value + 1 }
    let mapped = iter.range(1, 4).map((mapper))
    assert(mapped.sum<i32>() == 9, "a named closure can be passed inside a group")

    let select = fn(take value: i32): i32? {
        if value % 2 == 0 { present(value) } else { none }
    }
    assert(iter.range(0, 5).filter_map(select).sum<i32>() == 6, "a named closure can return an optional adapter item")

    let pair = fn(take value: i32): iter.Range<i32> { iter.range(value, value + 2) }
    assert(iter.range(1, 3).flat_map(pair).sum<i32>() == 8, "a named closure can return an owned inner iterator")
    0
}
