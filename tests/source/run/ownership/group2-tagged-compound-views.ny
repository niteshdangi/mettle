copy enum Inner { Number(i32); Other }
copy enum Outer { Inner(Inner); Other }
copy enum Named { Pair { left: i32; right: i32 }; Empty }
copy enum Container { Fields { inner: Named; other: i32 } }

fn nested(value: Outer): i32 {
    match value {
        Outer.Inner(Inner.Number(number)) => number,
        Outer.Inner(Inner.Other) | Outer.Other => 0
    }
}

fn outcome(value: Outcome<Inner?, i32>): i32 {
    match value {
        success(present(Inner.Number(number))) => number,
        success(present(Inner.Other)) => 1,
        success(none) => 2,
        failure(_) => 3
    }
}

fn named(value: Container): i32 {
    match value {
        Container.Fields { inner: Named.Pair { right, left }, other } => left + right + other,
        Container.Fields { inner: Named.Empty, .. } => 0
    }
}

fn named_wildcard(value: Container): i32 {
    match value {
        Container.Fields { inner: _, other } => other
    }
}

fn tuple_named(value: Named, extra: i32): i32 {
    match (value, extra) {
        (Named.Pair { left, right }, amount) => left + right + amount,
        (Named.Empty, amount) => amount
    }
}

fn tuple_named_or(value: Named, extra: i32): i32 {
    match (value, extra) {
        (Named.Pair { left: _, right: _ } | Named.Empty, amount) => amount
    }
}

fn mutable_named(mut value: Container): i32 {
    match mut value {
        Container.Fields { inner: Named.Pair { right, .. }, .. } => { right += 2 },
        _ => {}
    }
    named(value)
}

fn main(): i32 {
    if nested(Outer.Inner(Inner.Number(42))) != 42 { return 1 }
    if outcome(success(present(Inner.Number(42)))) != 42 { return 2 }
    if outcome(success(none)) != 2 || outcome(failure(7)) != 3 { return 3 }
    if named(Container.Fields(inner: Named.Pair(right: 20, left: 21), other: 1)) != 42 { return 4 }
    if mutable_named(Container.Fields(inner: Named.Pair(left: 20, right: 19), other: 1)) != 42 { return 5 }
    if named_wildcard(Container.Fields(inner: Named.Empty, other: 42)) != 42 { return 6 }
    if tuple_named(Named.Pair(left: 20, right: 21), 1) != 42 || tuple_named(Named.Empty, 42) != 42 { return 7 }
    if tuple_named_or(Named.Pair(left: 20, right: 21), 42) != 42 || tuple_named_or(Named.Empty, 42) != 42 { return 8 }
    0
}
