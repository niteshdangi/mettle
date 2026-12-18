// expect-error: type 3:13 union field must have a sized type
type Tail { data: [u8] }
union Raw { value: Outcome<Tail, u8> }
fn main() { 0 }
