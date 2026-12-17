copy type Marker { value: i32 }

static FIRST: i32 = 17
static UNUSED: Marker = Marker(0)
static LAST: i32 = 25

fn main(): i32 { if FIRST + LAST == 42 { 0 } else { 1 } }
