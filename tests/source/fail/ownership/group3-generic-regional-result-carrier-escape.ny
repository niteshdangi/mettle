// expect-error: region 7:77 declared relationship
copy type Source<region r> { value: read i32 from r }
enum Carrier<T> { Empty, Value(T) }

fn wrap_enum<T>(take value: T): Carrier<T> { Carrier.Value(value) }

fn escape<region r>(read value: i32 from r): Carrier<Source<region static>> {
    wrap_enum(Source(read value))
}

fn main(): i32 { 0 }
