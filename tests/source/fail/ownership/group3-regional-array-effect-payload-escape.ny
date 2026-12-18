// expect-error: region 4:87 declared relationship
copy type Source<region r> { value: read i32 from r }

fn escape<region r>(read value: i32 from r): Outcome<[Source<region static>; 2], i32> {
    let source = Source(read value)
    success([source, source])
}

fn main(): i32 { 0 }
