type Empty {}
type Raw { data: ptr<read u8>; len: usize }

unsafe fn pointer(read bytes: [u8]): ptr<read [u8]> throws Empty {
    if bytes.is_empty() { throw Empty() }
    unsafe { core.mem.transmute<ptr<read [u8]>>(Raw(core.slice.data(bytes), bytes.len())) }
}

pub fn main(): i32 {
    let bytes = [12u8, 34u8]
    let outcome = unsafe { capture pointer(read bytes[..]) }
    match take outcome {
        success(raw) => {
            let view = unsafe { read *raw }
            if view.len() != 2usize || view[1usize] != 34u8 { 1 } else { 0 }
        },
        failure(_) => 2
    }
}
