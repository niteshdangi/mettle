// expect-error: ownership 12:5 live exclusive loan
import core.iter
import core.iter.Iterator

fn main(): i32 {
    var source = 1
    var mapped = iter.range(1, 4).map(fn(take value: i32): i32 {
        source += 1
        value + source
    })
    mapped.next()
    source = 9
    mapped.next()
    0
}
