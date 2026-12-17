fn count(read bytes: [u8], width: usize, read needle: [u8]): usize {
    var matches = 0usize
    for window in bytes.windows(width) {
        if window == needle { matches += 1usize }
    }
    matches
}

fn main(): i32 {
    if count(b"ababa", 3usize, b"aba") != 2usize { return 1 }
    if count(b"ababa", 5usize, b"ababa") != 1usize { return 2 }
    if count(b"ababa", 6usize, b"ababa") != 0usize { return 3 }
    if count(b"", 1usize, b"a") != 0usize { return 4 }
    0
}
