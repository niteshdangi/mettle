// profiles: debug release
import core.iter
import core.iter.Iterator

type Source { value: i32 }
type Holder<F: mut fn(): Unit> { f: F }
type Guard<region r> {
    log: mut i32 from r
    drop { *self.log += 1 }
}
fn inspect(read guard: Guard): Unit { let _ = *guard.log }

fn main(): i32 {
    var source = Source(1)
    let view = read source
    var calls = 0
    {
        let mapper = fn(take value: i32): i32 { calls += 1; value + view.value }
        var mapped = iter.range(1, 4).map(mapper)
        assert(mapped.next() == present(2), "a named closure retains its read capture")
        assert(mapped.next() == present(3), "a named closure is reusable")
        assert(mapped.next() == present(4), "the iterator retains the closure through its last item")
    }
    assert(calls == 3, "the mutable capture is shared across calls")
    source.value += 1
    assert(source.value == 2, "the read capture is released with the iterator")

    var dropped = 0
    {
        let guard = Guard(mut dropped)
        let adapter = take fn(take value: i32): i32 { inspect(guard); value }
        var mapped = iter.range(1, 3).map(adapter)
        assert(mapped.next() == present(1), "the stored owned capture remains available")
        assert(dropped == 0, "calling the adapter does not drop its owned capture")
    }
    assert(dropped == 1, "the stored owned capture drops exactly once at scope exit")
    var counter = 0
    {
        let alias = mut counter
        var holder = Holder(fn(): Unit { *alias += 1 })
        holder.f()
        holder.f()
    }
    assert(counter == 2, "a stored closure retains an exclusive scalar alias across calls")
    0
}
