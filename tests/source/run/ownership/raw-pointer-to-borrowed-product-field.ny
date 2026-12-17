type Inner { value: i32 }
type Outer { inner: Inner }

extend Outer {
    take fn read_inner(): i32 {
        let pointer = core.ptr.from_ref(self.inner)
        unsafe { (*pointer).value }
    }
}

fn main(): i32 {
    let outer = Outer(Inner(7))
    if outer.read_inner() != 7 { return 1 }
    0
}
