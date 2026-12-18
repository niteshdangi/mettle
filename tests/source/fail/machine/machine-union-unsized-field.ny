// expect-error: type 2:20 union field must have a sized type
union Raw { bytes: [u8] }
fn main() { 0 }
