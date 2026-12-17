// expect: some=3 none
import std.io
import alloc.vec.List
import alloc.string.{ String, from_text }

enum Term { Leaf(String), Pair(u32, u32) }

fn first_len(read items: List<Term?>, index: usize): usize? {
    if let present(term) = items[index].as_view() {
        match term {
            Term.Leaf(text) => { return present(text.len()) },
            Term.Pair(_, _) => { return present(2usize) }
        }
    }
    none
}

fn main(): i32 {
    var items = List<Term?>()
    items.push(present(Term.Leaf(from_text("abc"))))
    items.push(none)
    if let present(n) = first_len(items, 0usize) { io.print(f"some={n} ") }
    if first_len(items, 1usize).is_none() { io.print("none\n") }
    0
}
