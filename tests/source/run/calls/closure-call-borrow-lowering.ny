// profiles: debug release

fn main(): i32 {
    var value = 4
    var increment = fn(take amount: i32): i32 {
        value += amount
        value
    }
    assert(increment(3) == 7, "a named closure calls its body")
    assert(increment(2) == 9, "a named closure keeps its capture between calls")
    assert(value == 9, "the closure writes through its captured place")
    let limit = 8
    let below = fn(read item: i32): bool { item < limit }
    assert(below(7) && !below(8), "a read capture stays live across calls")
    let empty = fn(): Unit {}
    empty()
    empty()
    let constant = fn(): i32 { 17 }
    assert(constant() == 17, "an empty environment still calls its own body")
    let nested = fn(): i32 { constant() + 1 }
    assert(nested() == 18, "a local closure can call an enclosing closure")
    var captured = fn(): i32 { value += 1; value }
    var outer = fn(): i32 { captured() }
    assert(outer() == 10, "a nested call keeps an enclosing closure's mutable capture")
    0
}
