copy enum Payload { Product(i32), Other }
copy enum Kind { Optional(Payload), Other }

fn extract(value: Kind): i32 {
    let Kind.Optional(Payload.Product(id)) = value else { return 7 }
    id
}

fn main(): i32 {
    if extract(Kind.Optional(Payload.Product(42))) == 42 &&
        extract(Kind.Optional(Payload.Other)) == 7 && extract(Kind.Other) == 7 { 0 } else { 1 }
}
