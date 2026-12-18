// expect-error: region 4:73 declared relationship
copy type Source<region r> { value: read i32 from r }

fn escape<region r>(read value: i32 from r): [Source<region static>; 2] {
    let source = Source(read value)
    [source, source]
}

fn main(): i32 { 0 }
