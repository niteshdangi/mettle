fn main(): i32 { 99 }

@test
fn unit_test(): Unit { panic("not a benchmark") }

module nested {
    copy type Fault { code: u32 }

    @bench
    fn sample(): u64 throws Fault { throw Fault(7u32) }

    @bench
    @ignore("isolated failure")
    fn panics(): Unit { panic("benchmark panic") }
}
