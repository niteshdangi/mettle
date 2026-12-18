// expect-error: ownership 4:13 moved

fn duplicate<T>(take value: T): [T; 2] {
    [value, value]
}

fn main(): i32 { 0 }
