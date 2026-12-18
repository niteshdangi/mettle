copy type Source<region r> { value: read i32 from r }
copy type Envelope<T> { items: [T; 2] }
type OutcomeEnvelope<T, E> { result: Outcome<T, E> }
enum ArrayPayload<T> { Items([T; 2]) }

fn use_fields<region r>(read value: i32 from r): i32 {
    let source = Source(read value)
    let envelope = Envelope([source, source])
    let effect: OutcomeEnvelope<Envelope<Source<region r>>, i32> = OutcomeEnvelope(success(envelope))
    let array: ArrayPayload<Source<region r>> = ArrayPayload.Items([source, source])
    let sum = match effect.result {
        success(stored) => *stored.items[0].value + *stored.items[1].value,
        failure(_) => 0
    }
    match array {
        ArrayPayload.Items(items) => sum + *items[0].value + *items[1].value
    }
}

fn main(): i32 {
    let value = 21
    if use_fields(value) == 84 { 0 } else { 1 }
}
