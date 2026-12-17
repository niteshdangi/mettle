import alloc.hash_map.Map
import alloc.string.{ String, from_text }

type Box {
    number: i32
    name: String
}

enum OwnedEnum { Full(Box), Empty }

type Holder { value: OwnedEnum? }

fn inspect(read value: OwnedEnum): i32 {
    match value {
        OwnedEnum.Full(item) => if item.name.as_text() == "owned" { item.number } else { -2 },
        OwnedEnum.Empty => 0,
    }
}

fn view_field(read holder: Holder): i32 {
    let present(value) = holder.value.as_view() else { return -1 }
    inspect(value)
}

fn with_default(take value: Box?, flag: bool = false): i32 {
    let present(item) = take value else { return -1 }
    if flag { 0 } else { item.number }
}

type Slot { value: Box? }

extend Slot {
    mut fn remove(): Box? { self.value.`take`() }
}

fn main(): i32 {
    let holder = Holder(present(OwnedEnum.Full(Box(42, from_text("owned")))))
    if view_field(read holder) != 42 || view_field(read holder) != 42 { return 1 }
    if view_field(Holder(none)) != -1 { return 2 }

    if with_default(present(Box(7, from_text("owned")))) != 7 { return 3 }

    var map = Map<usize, OwnedEnum>()
    map.insert(0usize, OwnedEnum.Full(Box(11, from_text("owned"))))
    let present(entry) = map.get(0usize) else { return 4 }
    if inspect(entry) != 11 { return 5 }

    var stored = present(Box(21, from_text("owned")))
    let present(local_value) = stored.`take`() else { return 6 }
    if local_value.number != 21 || stored.is_present() { return 7 }

    var slot = Slot(present(Box(22, from_text("owned"))))
    let present(field_value) = slot.remove() else { return 8 }
    if field_value.number != 22 || slot.value.is_present() { return 9 }
    0
}
