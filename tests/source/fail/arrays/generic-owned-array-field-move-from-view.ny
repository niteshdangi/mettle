// expect-error: ownership 7:10 cannot move out of a viewed place

type Envelope<T> { items: [T; 2] }
type Box { value: i32 }

fn field<T>(read envelope: Envelope<T>): [T; 2] {
    take envelope.items
}

fn main(): i32 {
    let envelope = Envelope([Box(20), Box(22)])
    let _ = field(envelope)
    0
}
