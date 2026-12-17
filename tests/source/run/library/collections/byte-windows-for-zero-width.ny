// expect-exit: 101
// expect-stderr: "window size must be nonzero"
fn count(read bytes: [u8], width: usize): usize {
    var matches = 0usize
    for _ in bytes.windows(width) { matches += 1usize }
    matches
}

fn main(): i32 {
    if count(b"", 0usize) == 0usize { 0 } else { 1 }
}
