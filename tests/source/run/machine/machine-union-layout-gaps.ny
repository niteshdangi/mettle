// flags: --sanitize address
union Direct { byte: u8; wide: u64; small: u16 }
union Generic<T> { byte: u8; value: T }
union Zero { value: Unit }
union OutcomeField { value: Outcome<u8, u16>; flags: u64 }
fn main() {
    let direct = Direct(wide: 0x0007000700070007u64)
    let small = unsafe { direct.small }
    let generic = Generic<u32>(value: 42u32)
    let value = unsafe { generic.value }
    let zero = Zero(value: ())
    let _ = unsafe { zero.value }
    let outcome = OutcomeField(value: success(42u8))
    let value_outcome = unsafe { outcome.value }
    let matched = match value_outcome { success(value) => value == 42u8, failure(_) => false }
    if small == 7u16 && value == 42u32 &&
        matched && core.mem.size_of<OutcomeField>() == 8usize &&
        core.mem.size_of<Direct>() == 8usize && core.mem.align_of<Direct>() == 8usize &&
        core.mem.size_of<Generic<u64>>() == 8usize && core.mem.size_of<Generic<u32>>() == 4usize &&
        core.mem.align_of<Generic<u64>>() == 8usize && core.mem.align_of<Generic<u32>>() == 4usize &&
        core.mem.size_of<Zero>() == 0usize && core.mem.align_of<Zero>() == 1usize { 0 } else { 1 }
}
