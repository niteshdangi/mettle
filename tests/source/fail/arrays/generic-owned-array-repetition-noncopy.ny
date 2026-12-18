// expect-error: ownership 4:5 array repetition requires Copy elements

fn repeat<T>(value: T): [T; 2] {
    [value; 2]
}

fn main(): i32 { 0 }
