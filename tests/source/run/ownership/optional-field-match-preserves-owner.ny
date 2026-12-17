type Item {
    value: i32
    drop {}
}

copy type Marker { value: i32 }

type Record {
    marker: Marker
    item: Item?
}

fn finish(take record: Record): i32 { record.marker.value }

fn inspect(take record: Record): i32 {
    var sum = 0
    if let present(item) = record.item { sum = item.value }
    sum + finish(take record)
}

fn main(): i32 {
    if inspect(Record(Marker(22), present(Item(20)))) == 42 &&
        inspect(Record(Marker(22), none)) == 22 { 0 } else { 1 }
}
