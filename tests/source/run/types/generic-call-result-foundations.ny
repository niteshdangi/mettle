copy type Box<T> { value: T }

fn identity<T>(take value: T): T { take value }
fn boxed<T: Copy>(value: T): Box<T> { Box(value) }
fn unbox<T: Copy>(value: Box<T>): T { value.value }
fn choose<T: Copy>(first: T, second: T): T { if true { first } else { second } }
fn empty<T>(): T? { none }
fn optional<T: Copy>(value: T): T? { present(value) }
fn array_count<const N: usize>(read values: [i32; N]): usize { N }
fn byte_count<const N: usize>(read values: [u8; N]): usize { N }
fn default_count<const N: usize = 3>(): usize { N }
fn caller_default<T>(): usize { default_count() }
fn dependent_default<const N: usize, const M: usize = N + 1usize>(): usize { M }
fn chained_default<const N: usize, const M: usize = N + 1usize, const K: usize = M + 1usize>(): usize { K }
fn array_default<const N: usize, const M: usize = N>(read values: [i32; N]): usize { M }
fn pair<const N: usize, T>(read values: [i32; N], take value: T): (usize, T) {
    (N, value)
}

fn main(): i32 {
    let a = identity(42)
    let b = unbox(boxed(a))
    let c = choose(b, 1)
    let array = [1, 2, 3]
    let bytes = [1u8, 2u8]
    let p = pair(array, c)
    let absent: i32? = empty()
    let value: i32? = optional(42)
    if p.0 != 3usize || p.1 != 42 || array_count(array) != 3usize ||
       byte_count(bytes) != 2usize || default_count() != 3usize || caller_default<i32>() != 3usize ||
       dependent_default<2usize>() != 3usize || dependent_default<2usize, 7usize>() != 7usize ||
       chained_default<2usize>() != 4usize || array_default(array) != 3usize { 1 } else {
        match (absent, value) {
            (none, present(42)) => 0,
            _ => 1
        }
    }
}
