// expect-error: unsafe 7:5 operation requires an unsafe block or unsafe function
interface Probe { fn probe(): i32; }
type ProbeItem { value: i32 }
extend ProbeItem implements Probe { fn probe(): i32 { self.value } }
type Item { value: i32; fn inspect(read probe: Probe): i32 { self.value + probe.probe() } }
fn inspect(pointer: ptr<read Item>, read probe: ProbeItem): i32 {
    pointer.inspect(probe)
}
fn main(): i32 { 0 }
