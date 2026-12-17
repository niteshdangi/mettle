import alloc.vec.new

type Owner {
    number: i32
    drop {}
}

enum Wrapper { Holds(Owner?) }

fn inspect(read wrapper: Wrapper): i32 {
    match read wrapper {
        Wrapper.Holds(input) => {
            if input.is_none() { return 0 }
            input.as_view().or_panic().number
        }
    }
}

fn read_then_take(take input: Owner?): i32 {
    let observed = if let present(view) = input.as_view() { view.number } else { 0 }
    match take input {
        present(value) => observed + value.number,
        none => observed
    }
}

fn inspect_all(read items: [Owner?]): i32 {
    if items[0usize].as_view().or_panic().number != 21 { return -1 }
    var total = 0
    for item in items {
        if let present(view) = item.as_view() { total += view.number }
    }
    total
}

fn main(): i32 {
    let held = Wrapper.Holds(present(Owner(21)))
    let empty = Wrapper.Holds(none)
    var items = new<Owner?>()
    items.push(present(Owner(21)))
    items.push(none)
    if items[0usize].is_present() && items[1usize].is_none() &&
        inspect(read held) == 21 && inspect(read empty) == 0 && inspect_all(read items.as_slice()) == 21 &&
        read_then_take(present(Owner(21))) == 42 && read_then_take(none) == 0 { 0 } else { 1 }
}
