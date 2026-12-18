// expect-error: ownership 7:5 mutable place required for mutable borrow or receiver
interface Probe { fn probe(): i32; }
type ProbeItem { value: i32 }
extend ProbeItem implements Probe { fn probe(): i32 { self.value } }
type Item { value: i32; mut fn update(read probe: Probe) { self.value = probe.probe() } }
unsafe fn update(pointer: ptr<read Item>, read probe: ProbeItem) {
    pointer.update(probe)
}
fn main(): i32 { 0 }
