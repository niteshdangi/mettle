// expect-error: type 9:23 expected Item, found Other
// expect-error: type 9:33 expected Item, found Other
// expect-error-count: 2
copy type Item { number: i32 }
copy type Other { number: i32 }
type Envelope { items: [Item; 2] }

fn main(): i32 {
    let _ = Envelope([Other(3), Other(7)])
    0
}
