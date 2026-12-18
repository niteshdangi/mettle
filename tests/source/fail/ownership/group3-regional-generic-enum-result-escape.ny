// expect-error: region 9:82 declared relationship
copy type Source<region r> { value: read i32 from r }
enum RegionalCarrier<region r, T> { Empty, Value(Source<region r>, T) }

fn wrap_regional<region r, T>(read origin: i32 from r, take value: T): RegionalCarrier<region r, T> {
    RegionalCarrier.Value(Source(read origin), value)
}

fn escape<region r>(read value: i32 from r): RegionalCarrier<region static, i32> {
    wrap_regional(read value, 1)
}

fn main(): i32 { 0 }
