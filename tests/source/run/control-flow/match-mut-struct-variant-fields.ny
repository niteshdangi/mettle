copy enum Value { Pair { left: i32; right: i32 }; Empty }

fn main(): i32 {
    var value = Value.Pair(right: 2, left: 20)
    match mut value {
        Value.Pair { left, right: changed } => { changed += left; left += 1 },
        Value.Empty => {}
    }
    match value {
        Value.Pair { left, right } => if left == 21 && right == 22 { 0 } else { 1 },
        Value.Empty => 2
    }
}
