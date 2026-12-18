// expect-error: type 7:23 value does not match the expected nominal product type
copy type Item { number: i32 }
copy type Other { number: i32 }
type Envelope { items: [Item; 2] }

fn main(): i32 {
    let _ = Envelope([Other(3), Other(7)])
    0
}
