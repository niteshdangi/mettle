interface Show { fn value(): i32; }

copy type Number { value: i32 }
extend Number implements Show { fn value(): i32 { self.value } }

fn wrap<T: Show>(take value: T): heap any Show { heap value }

fn main(): i32 {
    let shown = wrap(Number(42))
    if shown.value() == 42 { 0 } else { 1 }
}
