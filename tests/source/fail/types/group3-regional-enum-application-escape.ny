// expect-error: region 5:75 declared relationship
copy type Source<region r> { value: read i32 from r }
enum Regional<region r, T> { Empty, Borrowed(read T from r), Stored(Source<region r>) }

fn escape<region r>(read value: i32 from r): Regional<region static, i32> {
    Regional.Stored(Source(read value))
}

fn main(): i32 { 0 }
