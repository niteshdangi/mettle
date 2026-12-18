interface Probe { fn probe(): i32; }
type ProbeItem { value: i32 }
extend ProbeItem implements Probe { fn probe(): i32 { self.value } }

type Item {
    value: i32
    fn inspect(read probe: Probe): i32 { self.value + probe.probe() }
    mut fn update(read probe: Probe) { self.value = probe.probe() }
}

unsafe fn inspect(pointer: ptr<read Item>, read probe: ProbeItem): i32 {
    pointer.inspect(probe)
}

unsafe fn inspect_mut(pointer: ptr<mut Item>, read probe: ProbeItem): i32 {
    pointer.inspect(probe)
}

unsafe fn update(pointer: ptr<mut Item>, read probe: ProbeItem) {
    pointer.update(probe)
}

fn main(): i32 {
    let probe = ProbeItem(9)
    var item = Item(4)
    if unsafe { inspect(read item as ptr<read Item>, probe) } != 13 { return 1 }
    if unsafe { inspect_mut(mut item as ptr<mut Item>, probe) } != 13 { return 3 }
    unsafe { update(mut item as ptr<mut Item>, probe) }
    if item.value != 9 { return 2 }
    0
}
