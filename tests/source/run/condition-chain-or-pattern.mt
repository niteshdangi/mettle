copy enum Value { Read(i32); Borrow(i32); Other }

fn select(value: Value, enabled: bool): i32 {
    if enabled, let Value.Read(inner) | Value.Borrow(inner) = value {
        return inner
    }
    0
}

fn sum_twice(value: Value): i32 {
    var steps = 0
    var sum = 0
    while steps < 2, let Value.Read(inner) | Value.Borrow(inner) = value {
        sum += inner
        steps += 1
    }
    sum
}

fn main(): i32 {
    if select(Value.Read(3), true) != 3 || select(Value.Borrow(5), true) != 5 { return 1 }
    if select(Value.Read(3), false) != 0 || select(Value.Other, true) != 0 { return 2 }
    if sum_twice(Value.Borrow(5)) != 10 || sum_twice(Value.Other) != 0 { return 3 }
    0
}
