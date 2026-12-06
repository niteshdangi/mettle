import super.{Error, ErrorKind, IsTerminal, PipeReader, PipeWriter, Reader, Writer, last_os_error}
import core.convert.From
import core.fmt
import core.slice
import std.sys


pub fn read_fd(fd: i32, mut buf: [u8]): usize throws Error {
    if buf.len() == 0usize { return 0usize }
    while true {
        let n = unsafe { sys.`read`(fd, sys.data_mut(mut buf), buf.len()) }
        if n >= 0isize { return n as usize }
        let e = last_os_error()
        if !e.kind().is(ErrorKind.Interrupted) { throw e }
    }
    0usize
}

pub fn write_fd(fd: i32, read buf: [u8]): usize throws Error {
    if buf.len() == 0usize { return 0usize }
    while true {
        let n = unsafe { sys.write(fd, slice.data(buf), buf.len()) }
        if n >= 0isize { return n as usize }
        let e = last_os_error()
        if !e.kind().is(ErrorKind.Interrupted) { throw e }
    }
    0usize
}

@cfg(target_os = "linux")
extend PipeReader implements std.os.fd.AsRawFd {
    fn as_raw_fd(): i32 { self.descriptor.as_raw_fd() }
}
@cfg(target_os = "linux")
extend PipeWriter implements std.os.fd.AsRawFd {
    fn as_raw_fd(): i32 { self.descriptor.as_raw_fd() }
}
@cfg(target_os = "linux")
extend PipeReader implements std.os.fd.AsFd {
    fn as_fd<region r>(
        receiver read self: Self from r
    ): std.os.fd.BorrowedFd<region r> {
        std.os.fd.OwnedFd.(std.os.fd.AsFd).as_fd(self.descriptor)
    }
}
@cfg(target_os = "linux")
extend PipeWriter implements std.os.fd.AsFd {
    fn as_fd<region r>(
        receiver read self: Self from r
    ): std.os.fd.BorrowedFd<region r> {
        std.os.fd.OwnedFd.(std.os.fd.AsFd).as_fd(self.descriptor)
    }
}
@cfg(target_os = "linux")
extend PipeReader implements std.os.fd.FromRawFd {
    unsafe static fn from_raw_fd(raw: i32): PipeReader {
        PipeReader(unsafe { sys.OwnedFd.from_raw_fd(raw) })
    }
}
@cfg(target_os = "linux")
extend PipeWriter implements std.os.fd.FromRawFd {
    unsafe static fn from_raw_fd(raw: i32): PipeWriter {
        PipeWriter(unsafe { sys.OwnedFd.from_raw_fd(raw) })
    }
}
@cfg(target_os = "linux")
extend PipeReader implements std.os.fd.IntoRawFd {
    take fn into_raw_fd(): i32 { self.descriptor.into_raw_fd() }
}
@cfg(target_os = "linux")
extend PipeWriter implements std.os.fd.IntoRawFd {
    take fn into_raw_fd(): i32 { self.descriptor.into_raw_fd() }
}

fn clone_pipe_descriptor(fd: i32): sys.OwnedFd throws Error {
    let cloned = unsafe { sys.mettle_rt_dup(fd) }
    if cloned < 0i32 { throw last_os_error() }
    unsafe { sys.OwnedFd.from_raw_fd(cloned) }
}

pub fn pipe(): (PipeReader, PipeWriter) throws Error {
    var descriptors = [-1i32, -1i32]
    if unsafe { sys.mettle_rt_pipe(core.ptr.from_mut(mut descriptors).cast<i32>()) } != 0i32 {
        throw last_os_error()
    }
    let reader = PipeReader(unsafe { sys.OwnedFd.from_raw_fd(descriptors[0usize]) })
    let writer = PipeWriter(unsafe { sys.OwnedFd.from_raw_fd(descriptors[1usize]) })
    (reader, writer)
}

extend PipeReader {
    pub fn try_clone(): PipeReader throws Error {
        PipeReader(try clone_pipe_descriptor(self.descriptor.as_raw_fd()))
    }
}

extend PipeWriter {
    pub fn try_clone(): PipeWriter throws Error {
        PipeWriter(try clone_pipe_descriptor(self.descriptor.as_raw_fd()))
    }
}
extend PipeReader implements fmt.Debug {
    fn fmt(mut f: fmt.Formatter): Unit throws fmt.Error {
        var debug = try f.debug_struct("PipeReader")
        try debug.field("fd", self.descriptor.as_raw_fd())
        try debug.finish()
    }
}
extend PipeWriter implements fmt.Debug {
    fn fmt(mut f: fmt.Formatter): Unit throws fmt.Error {
        var debug = try f.debug_struct("PipeWriter")
        try debug.field("fd", self.descriptor.as_raw_fd())
        try debug.finish()
    }
}

extend PipeReader implements Reader {
    mut fn read_some(mut bytes: [u8]): usize throws Error {
        try read_fd(self.descriptor.as_raw_fd(), mut bytes)
    }
}

extend<region r> read PipeReader from r implements Reader {
    mut fn read_some(mut bytes: [u8]): usize throws Error {
        try read_fd(self.descriptor.as_raw_fd(), mut bytes)
    }
}

extend PipeWriter implements Writer {
    mut fn write_some(read bytes: [u8]): usize throws Error {
        try write_fd(self.descriptor.as_raw_fd(), bytes)
    }
    mut fn flush(): Unit throws Error {}
}

extend<region r> read PipeWriter from r implements Writer {
    mut fn write_some(read bytes: [u8]): usize throws Error {
        try write_fd(self.descriptor.as_raw_fd(), bytes)
    }
    mut fn flush(): Unit throws Error {}
}

extend PipeReader implements From<sys.OwnedFd> {
    static fn from(take descriptor: sys.OwnedFd): PipeReader { PipeReader(descriptor) }
}

extend PipeWriter implements From<sys.OwnedFd> {
    static fn from(take descriptor: sys.OwnedFd): PipeWriter { PipeWriter(descriptor) }
}
extend sys.OwnedFd implements IsTerminal {
    fn is_terminal(): bool { sys.is_terminal(self.as_raw_fd()) }
}
