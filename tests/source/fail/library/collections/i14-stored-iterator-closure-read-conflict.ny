// expect-error: ownership 11:5 live read loan
import core.iter
import core.iter.Iterator

type Source { value: i32 }
fn main(): i32 {
    var source = Source(1)
    let view = read source
    var mapped = iter.range(1, 4).map(fn(take value: i32): i32 { value + view.value })
    mapped.next()
    source.value = 9
    mapped.next()
    0
}
