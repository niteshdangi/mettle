type Inner { value: i32; drop {} }
type Outer { inner: Inner? }

extend Outer {
    take fn read_inner(): i32 {
        let value = match self.inner.as_view() {
            present(inner) => inner.value,
            none => 0
        }
        let moved = self.inner
        match take moved {
            present(inner) => inner.value,
            none => value
        }
    }
}

fn main(): i32 {
    let outer = Outer(present(Inner(7)))
    if outer.read_inner() != 7 { return 1 }
    0
}
