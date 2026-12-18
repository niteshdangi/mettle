copy enum Value { Pair { left: i32; right: i32 }; Empty }

fn main(): i32 {
    var value = Value.Pair(right: 2, left: 20)
    match mut value {
        Value.Pair { right: changed, left } => { changed += left; left += 1 },
        Value.Empty => {}
    }
    match mut value {
        Value.Empty => {},
        Value.Pair { right, .. } => { right += 1 }
    }
    var empty = Value.Empty
    match mut empty {
        Value.Empty => {},
        Value.Pair { left, .. } => { left = 99 }
    }
    let result = match value {
        Value.Pair { right, left } => if left == 21 && right == 23 { 0 } else { 1 },
        Value.Empty => 2
    }
    if result != 0 { return result }
    match empty {
        Value.Empty => 0,
        Value.Pair { .. } => 3
    }
}
