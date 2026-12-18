copy type Item { value: i32 }
type Box<T> { value: T }
type Envelope<T> { items: [T; 2] }
type ConcreteEnvelope { items: [Box<i32>; 2] }

fn pair<T>(take first: T, take second: T): [T; 2] {
    [first, second]
}

fn repeat<T: Copy>(value: T): [T; 2] {
    [value; 2]
}

fn field<T>(take envelope: Envelope<T>): [T; 2] {
    take envelope.items
}

fn read_items<T>(read items: [T; 2]): read [T; 2] from items {
    read items
}

fn read_field<T>(read envelope: Envelope<T>): read [T; 2] from envelope {
    read envelope.items
}

fn concrete_field(read envelope: ConcreteEnvelope): read [Box<i32>; 2] from envelope {
    read envelope.items
}

fn main(): i32 {
    let generic = pair(Item(20), Item(22))
    let repeated = repeat(Item(21))
    let envelope = Envelope([Item(19), Item(23)])
    let projected = field(take envelope)
    let boxed = [Box(20), Box(22)]
    let view = read_items(boxed)
    let local_view = read boxed
    let field_envelope = Envelope([Item(20), Item(22)])
    let field_view = read_field(field_envelope)
    let concrete = ConcreteEnvelope([Box(20), Box(22)])
    let concrete_view = concrete_field(concrete)
    let local_field_view = read concrete.items
    if generic[0].value + generic[1].value == 42 &&
        repeated[0].value + repeated[1].value == 42 &&
        projected[0].value + projected[1].value == 42 &&
        view[0].value + view[1].value == 42 &&
        local_view[0].value + local_view[1].value == 42 &&
        field_view[0].value + field_view[1].value == 42 &&
        concrete_view[0].value + concrete_view[1].value == 42 &&
        local_field_view[0].value + local_field_view[1].value == 42 { 0 } else { 1 }
}
