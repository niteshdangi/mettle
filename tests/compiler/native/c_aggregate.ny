@layout(C)
copy type Pair { first: i32; second: i32 }

extern "C" fn add(value: Pair): Pair { Pair(value.first + 1, value.second + 1) }

fn main(): i32 {
    let value = add(Pair(19, 21))
    if value.first == 20 && value.second == 22 { 0 } else { 1 }
}
