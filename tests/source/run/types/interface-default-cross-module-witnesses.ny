module contracts {
    pub interface Base<T> { fn value(read argument: T): i32; }
    pub interface Child: Base<i32> {
        fn defaulted(read argument: i32): i32 { self.value(argument) + 1 }
    }
    pub interface Bare { fn weight(): i32; }
}

type Number { value: i32 }
extend Number implements contracts.Base<i32> {
    fn value(read argument: i32): i32 { self.value + argument }
}
extend Number implements contracts.Child {}
extend Number implements contracts.Bare { fn weight(): i32 { self.value } }

fn inherited<T: contracts.Child>(read value: T): i32 { value.value(1) }
fn defaulted<T: contracts.Child>(read value: T): i32 { value.defaulted(1) }
fn bare(read value: contracts.Bare): i32 { value.weight() }

fn main(): i32 {
    let number = Number(41)
    if inherited(read number) != 42 { return 1 }
    if defaulted(read number) != 43 { return 2 }
    if bare(read number) != 41 { return 3 }
    0
}
