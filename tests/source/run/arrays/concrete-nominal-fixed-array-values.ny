copy type Item { number: i32 }
type Envelope { items: [Item; 2] }

fn field(take value: Envelope): [Item; 2] { take value.items }
fn head(read values: [Item]): i32 { values[0].number }

fn main(): i32 {
    let values: [Item; 2] = [Item(3), Item(7)]
    let envelope = Envelope(values)
    let projected = field(take envelope)
    let inferred = [Item(4), Item(8)]
    let repeated = [Item(5); 2]
    if projected[0].number + projected[1].number == 10 &&
        inferred[1].number == 8 && repeated[0].number == 5 &&
        head([Item(9)]) == 9 { 0 } else { 1 }
}
