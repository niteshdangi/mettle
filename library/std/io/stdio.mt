import super.{BufRead, BufferedReader, BufferedWriter, Error, ErrorKind, IsTerminal, Lines, from_kind}
import super.{Reader, Stderr, StderrLock, Stdin, StdinLock}
import super.{Stdout, StdoutLock, Writer, buf_reader, buf_writer, read_fd, write_fd}
import alloc.string.String
import core.fmt
import std.sys


extern "C" {
    unsafe fn atexit(callback: extern "C" fn(): Unit): i32;
}

// Published mutexes and stream state live until process termination.
static STDIN_MUTEX: core.sync.atomic.AtomicPtr<u8> = core.sync.atomic.AtomicPtr<u8>.new(core.ptr.null_mut<u8>())
static STDOUT_MUTEX: core.sync.atomic.AtomicPtr<u8> = core.sync.atomic.AtomicPtr<u8>.new(core.ptr.null_mut<u8>())
static STDERR_MUTEX: core.sync.atomic.AtomicPtr<u8> = core.sync.atomic.AtomicPtr<u8>.new(core.ptr.null_mut<u8>())
static STDIN_STATE: core.cell.UnsafeCell<core.cell.RefCell<BufferedReader<RawStdin>>?> = core.cell.UnsafeCell.new(none)
static STDOUT_STATE: core.cell.UnsafeCell<core.cell.RefCell<BufferedWriter<RawOutput>>?> = core.cell.UnsafeCell.new(none)

pub type StdioLock {
    raw: ptr<mut u8>
    drop {
        if unsafe { sys.mettle_rt_mutex_unlock(self.raw) } != 0i32 {
            core.intrinsics.abort()
        }
    }
}
extend StdioLock not Transferable
// Sharing the opaque token exposes no operation on its owning-thread lock.
unsafe extend StdioLock implements Shareable {}

fn stream_lock(read slot: core.sync.atomic.AtomicPtr<u8>): StdioLock {
    let order = core.sync.atomic.Ordering.Acquire
    var raw = slot.load(order)
    if raw == core.ptr.null_mut<u8>() {
        let candidate = unsafe { sys.mettle_rt_reentrant_mutex_new() }
        if candidate == core.ptr.null_mut<u8>() { core.intrinsics.abort() }
        match slot.compare_exchange(core.ptr.null_mut<u8>(), candidate,
            core.sync.atomic.Ordering.AcqRel, order) {
            success(_) => { raw = candidate },
            failure(published) => {
                unsafe { sys.mettle_rt_mutex_free(candidate) }
                raw = published
            }
        }
    }
    if unsafe { sys.mettle_rt_mutex_lock(raw) } != 0i32 { core.intrinsics.abort() }
    StdioLock(raw)
}

// Caller holds the stream lock; initialization publishes once without user callbacks.
fn stream_state<T, F: fn(): T>(
    read cell: core.cell.UnsafeCell<core.cell.RefCell<T>?>, take initialize: F
): read core.cell.RefCell<T> from cell {
    match unsafe { read *cell.get() } {
        present(state) => { return read state },
        none => {}
    }
    let initialized = core.cell.RefCell.new(initialize())
    unsafe { *cell.get() = present(initialized) }
    match unsafe { read *cell.get() } {
        present(state) => read state,
        none => { core.intrinsics.abort() }
    }
}

pub type RawStdin {}
extend RawStdin implements Reader {
    mut fn read_some(mut bytes: [u8]): usize throws Error { try read_fd(0i32, mut bytes) }
}
pub type RawOutput { fd: i32 }
extend RawOutput implements Writer {
    mut fn write_some(read bytes: [u8]): usize throws Error { try write_fd(self.fd, bytes) }
    mut fn flush(): Unit throws Error {}
}

fn input_state(): read core.cell.RefCell<BufferedReader<RawStdin>> from static {
    stream_state(STDIN_STATE, fn(): BufferedReader<RawStdin> { buf_reader(RawStdin()) })
}

fn output_state(): read core.cell.RefCell<BufferedWriter<RawOutput>> from static {
    stream_state(STDOUT_STATE, fn(): BufferedWriter<RawOutput> {
        let writer = buf_writer(RawOutput(1i32))
        if unsafe { atexit(stdout_cleanup) } != 0i32 { core.intrinsics.abort() }
        writer
    })
}

extern "C" fn stdout_cleanup(): Unit {
    let lock = stream_lock(STDOUT_MUTEX)
    match unsafe { read *STDOUT_STATE.get() } {
        present(state) => {
            match take state.try_borrow_mut() {
                success(guard) => {
                    var guard = guard
                    let _ = capture guard.get_mut().flush()
                },
                failure(_) => {}
            }
        },
        none => {}
    }
}

@cfg(target_os = "linux")
extern "C" {
    unsafe fn fcntl(fd: i32, command: i32, ...): i32;
}

@cfg(target_os = "linux")
// Safety: the descriptor must not be closed for the chosen borrow region.
unsafe fn borrow_standard_fd<region r>(raw: i32): std.os.fd.BorrowedFd<region r> {
    if unsafe { fcntl(raw, 1i32) } < 0i32 {
        core.panic.panic("standard descriptor is not open")
    }
    unsafe { std.os.fd.BorrowedFd<region r>.borrow_raw(raw) }
}

@cfg(target_os = "linux")
extend Stdin implements std.os.fd.AsRawFd { fn as_raw_fd(): i32 { 0i32 } }
@cfg(target_os = "linux")
extend Stdout implements std.os.fd.AsRawFd { fn as_raw_fd(): i32 { 1i32 } }
@cfg(target_os = "linux")
extend Stderr implements std.os.fd.AsRawFd { fn as_raw_fd(): i32 { 2i32 } }
@cfg(target_os = "linux")
extend StdinLock implements std.os.fd.AsRawFd { fn as_raw_fd(): i32 { 0i32 } }
@cfg(target_os = "linux")
extend StdoutLock implements std.os.fd.AsRawFd { fn as_raw_fd(): i32 { 1i32 } }
@cfg(target_os = "linux")
extend StderrLock implements std.os.fd.AsRawFd { fn as_raw_fd(): i32 { 2i32 } }

@cfg(target_os = "linux")
extend Stdin implements std.os.fd.AsFd {
    fn as_fd<region r>(receiver read self: Self from r): std.os.fd.BorrowedFd<region r> {
        unsafe { borrow_standard_fd(0i32) }
    }
}
@cfg(target_os = "linux")
extend Stdout implements std.os.fd.AsFd {
    fn as_fd<region r>(receiver read self: Self from r): std.os.fd.BorrowedFd<region r> {
        unsafe { borrow_standard_fd(1i32) }
    }
}
@cfg(target_os = "linux")
extend Stderr implements std.os.fd.AsFd {
    fn as_fd<region r>(receiver read self: Self from r): std.os.fd.BorrowedFd<region r> {
        unsafe { borrow_standard_fd(2i32) }
    }
}
@cfg(target_os = "linux")
extend StdinLock implements std.os.fd.AsFd {
    fn as_fd<region r>(receiver read self: Self from r): std.os.fd.BorrowedFd<region r> {
        unsafe { borrow_standard_fd(0i32) }
    }
}
@cfg(target_os = "linux")
extend StdoutLock implements std.os.fd.AsFd {
    fn as_fd<region r>(receiver read self: Self from r): std.os.fd.BorrowedFd<region r> {
        unsafe { borrow_standard_fd(1i32) }
    }
}
@cfg(target_os = "linux")
extend StderrLock implements std.os.fd.AsFd {
    fn as_fd<region r>(receiver read self: Self from r): std.os.fd.BorrowedFd<region r> {
        unsafe { borrow_standard_fd(2i32) }
    }
}
extend StdinLock not Transferable
extend StdoutLock not Transferable
extend StderrLock not Transferable
// Shared guard views expose neither mutable state nor the retained borrow counter.
unsafe extend StdinLock implements Shareable {}
unsafe extend StdoutLock implements Shareable {}
unsafe extend StderrLock implements Shareable {}

extend Stdin {
    pub fn lock(): StdinLock { StdinLock(stream_lock(STDIN_MUTEX), none) }
    pub fn read_line(mut out: String): usize throws Error {
        var locked = self.lock()
        try locked.read_line(mut out)
    }
    pub take fn lines(): Lines<StdinLock> { self.lock().lines() }
}
extend Stdout {
    pub fn lock(): StdoutLock { StdoutLock(stream_lock(STDOUT_MUTEX)) }
}
extend Stderr {
    pub fn lock(): StderrLock { StderrLock(stream_lock(STDERR_MUTEX)) }
}

extend StdinLock implements Reader {
    mut fn read_some(mut bytes: [u8]): usize throws Error {
        core.mem.drop(self.loan.`take`())
        if bytes.len() == 0usize { return 0usize }
        var borrowed = input_state().borrow_mut()
        try borrowed.get_mut().read_some(mut bytes)
    }
    mut fn read_exact(mut bytes: [u8]): Unit throws Error {
        core.mem.drop(self.loan.`take`())
        if bytes.len() == 0usize { return }
        var borrowed = input_state().borrow_mut()
        try borrowed.get_mut().read_exact(mut bytes)
    }
}
extend StdinLock implements BufRead {
    mut fn fill_buf(): read [u8] from self throws Error {
        core.mem.drop(self.loan.`take`())
        let available = {
            var borrowed = input_state().borrow_mut()
            try BufferedReader<RawStdin>.(BufRead).fill_buf(
                mut *borrowed.get_mut()
            ).len()
        }
        if available == 0usize { return "".as_bytes() }
        self.loan = present(input_state().borrow())
        match self.loan.as_view() {
            present(borrowed) => borrowed.get_ref().buffer(),
            none => { core.intrinsics.abort() }
        }
    }
    mut fn consume(count: usize): Unit {
        core.mem.drop(self.loan.`take`())
        var borrowed = input_state().borrow_mut()
        borrowed.get_mut().consume(count)
    }
}

extend StdoutLock implements Writer {
    mut fn write_some(read bytes: [u8]): usize throws Error {
        var borrowed = output_state().borrow_mut()
        var writer = borrowed.get_mut()
        var line_end = 0usize
        var index = 0usize
        while index < bytes.len() {
            if bytes[index] == 10u8 { line_end = index + 1usize }
            index += 1usize
        }
        if line_end == 0usize { return try writer.write_some(bytes) }
        try writer.flush()
        let prefix = try writer.get_mut().write_some(bytes.split_at(line_end).0)
        if prefix > line_end { throw from_kind(ErrorKind.InvalidData) }
        if prefix < line_end || line_end == bytes.len() { return prefix }
        match take capture writer.write_some(bytes.split_at(line_end).1) {
            success(suffix) => line_end + suffix,
            failure(_) => line_end
        }
    }
    mut fn flush(): Unit throws Error {
        var borrowed = output_state().borrow_mut()
        try borrowed.get_mut().flush()
    }
}
extend StderrLock implements Writer {
    mut fn write_some(read bytes: [u8]): usize throws Error { try write_fd(2i32, bytes) }
    mut fn flush(): Unit throws Error {}
}

extend StdinLock implements fmt.Debug {
    fn fmt(mut f: fmt.Formatter): Unit throws fmt.Error { try f.write_str("StdinLock") }
}
extend StdoutLock implements fmt.Debug {
    fn fmt(mut f: fmt.Formatter): Unit throws fmt.Error { try f.write_str("StdoutLock") }
}
extend StderrLock implements fmt.Debug {
    fn fmt(mut f: fmt.Formatter): Unit throws fmt.Error { try f.write_str("StderrLock") }
}

extend Stdin implements fmt.Debug {
    fn fmt(mut f: fmt.Formatter): Unit throws fmt.Error { try f.write_str("Stdin") }
}
extend Stdout implements fmt.Debug {
    fn fmt(mut f: fmt.Formatter): Unit throws fmt.Error { try f.write_str("Stdout") }
}
extend Stderr implements fmt.Debug {
    fn fmt(mut f: fmt.Formatter): Unit throws fmt.Error { try f.write_str("Stderr") }
}

extend Stdin implements IsTerminal {
    fn is_terminal(): bool { sys.is_terminal(0i32) }
}
extend StdinLock implements IsTerminal {
    fn is_terminal(): bool { sys.is_terminal(0i32) }
}
extend Stdout implements IsTerminal {
    fn is_terminal(): bool { sys.is_terminal(1i32) }
}
extend StdoutLock implements IsTerminal {
    fn is_terminal(): bool { sys.is_terminal(1i32) }
}
extend Stderr implements IsTerminal {
    fn is_terminal(): bool { sys.is_terminal(2i32) }
}
extend StderrLock implements IsTerminal {
    fn is_terminal(): bool { sys.is_terminal(2i32) }
}


extend Stdin implements Reader {
    mut fn read_some(mut buf: [u8]): usize throws Error {
        var locked = self.lock()
        try locked.read_some(mut buf)
    }
}
extend<region r> read Stdin from r implements Reader {
    mut fn read_some(mut buf: [u8]): usize throws Error {
        var locked = self.lock()
        try locked.read_some(mut buf)
    }
}
extend Stdout implements Writer {
    mut fn write_some(read buf: [u8]): usize throws Error {
        var locked = self.lock()
        try locked.write_some(buf)
    }
    mut fn flush(): Unit throws Error {
        var locked = self.lock()
        try locked.flush()
    }
}
extend<region r> read Stdout from r implements Writer {
    mut fn write_some(read buf: [u8]): usize throws Error {
        var locked = self.lock()
        try locked.write_some(buf)
    }
    mut fn flush(): Unit throws Error {
        var locked = self.lock()
        try locked.flush()
    }
}
extend Stderr implements Writer {
    mut fn write_some(read buf: [u8]): usize throws Error {
        var locked = self.lock()
        try locked.write_some(buf)
    }
    mut fn flush(): Unit throws Error {
        var locked = self.lock()
        try locked.flush()
    }
}
extend<region r> read Stderr from r implements Writer {
    mut fn write_some(read buf: [u8]): usize throws Error {
        var locked = self.lock()
        try locked.write_some(buf)
    }
    mut fn flush(): Unit throws Error {
        var locked = self.lock()
        try locked.flush()
    }
}
