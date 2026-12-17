import core.ptr
import core.slice
import std.{ fs, io }
import std.io.Reader

extern "C" {
    unsafe fn mmap(address: ptr<mut u8>, length: usize, protection: i32, flags: i32, fd: i32, offset: i64): ptr<mut u8>;
    unsafe fn mprotect(address: ptr<mut u8>, length: usize, protection: i32): i32;
    unsafe fn munmap(address: ptr<mut u8>, length: usize): i32;
}

const PROT_READ: i32 = 1
const PROT_WRITE: i32 = 2
const MAP_PRIVATE: i32 = 2
@cfg(target_os = "linux")
const MAP_ANONYMOUS: i32 = 32
@cfg(target_os = "macos")
const MAP_ANONYMOUS: i32 = 4096

pub type Mapping {
    address: ptr<mut u8>
    length: usize

    drop {
        if self.length != 0 { let _ = unsafe { munmap(self.address, self.length) } }
    }
}

extend Mapping {
    pub fn bytes(): read [u8] from self {
        unsafe { slice.from_raw_parts(self.address.cast_const(), self.length) }
    }
}

pub fn snapshot(mut source: fs.File, length: usize): Mapping? throws io.Error {
    let mapping = if length == 0 {
        Mapping(ptr.dangling_mut<u8>(), 0)
    } else {
        let address = unsafe { mmap(core.ptr.null_mut<u8>(), length, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0) }
        if address.addr() == usize.MAX { throw io.last_os_error() }
        let allocated = Mapping(address, length)
        if address.is_null() { throw io.from_kind(io.ErrorKind.OutOfMemory) }
        {
            var body = unsafe { slice.from_raw_parts_mut(address, length) }
            match take capture source.read_exact(mut body) {
                success(_) => (),
                failure(error) => {
                    if error.kind().is(io.ErrorKind.UnexpectedEof) { return none }
                    throw take error
                }
            }
        }
        if unsafe { mprotect(address, length, PROT_READ) } != 0 { throw io.last_os_error() }
        allocated
    }
    var extra = [0u8; 1]
    if (try source.read_some(mut extra)) != 0 { return none }
    present(take mapping)
}
