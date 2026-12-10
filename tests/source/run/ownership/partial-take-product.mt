type Owner {
    value: i32
    drop {}
}

copy type Offset { value: i32 }

type Pending {
    required: Owner?
    other: Owner
    offset: Offset?
}

fn offset_value(offset: Offset?): i32 { offset.or_panic().value }

fn has_offset(read pending: Pending): bool { pending.offset.is_present() }

fn finish(take pending: Pending): i32 {
    let initialized = has_offset(read pending)
    let present(first) = take pending.required else { return -1 }
    let second = take pending.other
    if initialized { first.value + second.value + offset_value(pending.offset) } else { -2 }
}

fn main(): i32 {
    if finish(Pending(present(Owner(11)), Owner(22), present(Offset(9)))) == 42 &&
        finish(Pending(none, Owner(3), none)) == -1 { 0 } else { 1 }
}
