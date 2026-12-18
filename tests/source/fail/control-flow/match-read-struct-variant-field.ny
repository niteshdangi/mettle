// expect-error: type 7:50 cannot assign immutable binding 'changed' more than once
copy enum Value { Pair { left: i32; right: i32 }; Empty }

fn main(): i32 {
    var value = Value.Pair(right: 2, left: 20)
    match value {
        Value.Pair { right: changed, left } => { changed += left },
        Value.Empty => {}
    }
    0
}
