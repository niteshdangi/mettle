@layout(C,u8)
copy enum Packet { Empty = 7; Number(i32) = 9; Big(u64, u64, u64) = 42 }
@layout(C,u8)
copy enum Tag { One; Two }

@export_name("nylon_group2_packet")
extern "C" fn packet(value: Packet): Packet { value }
extern "C" fn tag_value(value: Tag): Tag { value }

fn main(): i32 {
    let callback: extern "C" fn(Packet): Packet = packet
    if core.mem.size_of<Packet>() != 32usize || core.mem.align_of<Packet>() != 8usize { return 1 }
    let direct = match packet(Packet.Number(42)) { Packet.Number(value) => value, _ => 0 }
    let indirect = match callback(Packet.Big(7u64, 14u64, 21u64)) {
        Packet.Big(first, second, third) => first + second + third,
        _ => 0u64
    }
    let tag = unsafe { core.mem.transmute<[u8; 32]>(Packet.Big(1u64, 2u64, 3u64)) }[0]
    let fieldless = match tag_value(Tag.Two) { Tag.Two => true, _ => false }
    if direct == 42 && indirect == 42u64 && tag == 42u8 && fieldless { 0 } else { 2 }
}
