// expect: open-one disk-one
import std.io
import alloc.hash_map.Map
import alloc.string.{ String, from_text }

type Store { open: Map<u32, String>; disk: Map<u32, String> }

extend Store {
    fn pick(is_open: bool, key: u32): read String from self {
        if is_open { self.open.get(key).or_panic() } else { self.disk.get(key).or_panic() }
    }
}

fn main(): i32 {
    var s = Store(Map<u32, String>(), Map<u32, String>())
    let _ = s.open.insert(1u32, from_text("open-one"))
    let _ = s.disk.insert(1u32, from_text("disk-one"))
    io.print(f"{s.pick(true, 1u32).as_text()} {s.pick(false, 1u32).as_text()}\n")
    0
}
