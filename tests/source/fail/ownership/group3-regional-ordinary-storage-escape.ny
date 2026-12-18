// expect-error: region 5:68 declared relationship
type Source<region r> { value: read i32 from r }
type Holder<region r> { source: Source<region r> }

fn escape<region r>(read value: i32 from r): Holder<region static> {
    let source = Source(read value)
    Holder(source)
}

fn main(): i32 { 0 }
