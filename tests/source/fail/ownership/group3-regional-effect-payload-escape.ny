// expect-error: region 4:82 declared relationship
type Source<region r> { value: read i32 from r }

fn escape<region r>(read value: i32 from r): Outcome<Source<region static>, i32> {
    let source = Source(read value)
    success(source)
}

fn main(): i32 { 0 }
