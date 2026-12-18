// expect-error: ownership 10:5 moved
type Owned { value: i32 }
copy type Envelope<T> { items: [T; 2] }

fn use_field(): i32 {
    let first = Owned(1)
    let second = Owned(2)
    let envelope = Envelope([first, second])
    let copied = envelope
    envelope.items[0].value + copied.items[0].value
}

fn main(): i32 { 0 }
