module contracts {
    pub interface Base { fn base(): i32; fn defaulted(): i32 { self.base() + 1 } }
    pub interface Child: Base {}
}

type Number { value: i32 }
extend Number implements contracts.Base {
    fn base(): i32 { self.value }
}
extend Number implements contracts.Child {}

fn inherited<T: contracts.Child>(read value: T): i32 { value.base() }
fn defaulted<T: contracts.Child>(read value: T): i32 { value.defaulted() }

fn main(): i32 {
    let number = Number(41)
    if inherited(read number) != 41 { return 2 }
    if defaulted(read number) != 42 { return 3 }
    0
}
