import alloc.vec

pub fn main(): i32 {
    var total = 0usize
    for item in [b"a".to_vec(), b"bc".to_vec(), b"def".to_vec()] {
        total += item.len()
        if total >= 3usize { break }
    }
    for (item, factor) in [(b"a".to_vec(), 1usize), (b"bc".to_vec(), 2usize)] {
        total += item.len() * factor
    }
    if total == 8usize { 0 } else { 1 }
}
