import super.{BufferedReader, BufferedWriter, BufRead, Error, ErrorKind, IntoInnerError, from_kind}
import super.{Reader, Seek, SeekFrom, Writer, WriterPanicked}
import super.{buf_reader, buf_reader_with_capacity, buf_writer, buf_writer_with_capacity}
import alloc.string.String
import alloc.vec.List
import core.convert.From
import core.error.{Error as CoreError}
import core.fmt
import core.ops.DerefMut
import core.text.Text


extend<R: Reader> BufferedReader<R> {
    pub static fn new(take inner: R): BufferedReader<R> { buf_reader(take inner) }
    pub static fn with_capacity(capacity: usize, take inner: R): BufferedReader<R> {
        buf_reader_with_capacity(capacity, take inner)
    }
}

extend<R: Reader> BufferedReader<R> {
    pub fn buffer(): read [u8] from self {
        self.buf.as_slice().split_at(self.filled).0.split_at(self.pos).1
    }
    pub fn capacity(): usize { self.buf.len() }
    pub fn get_ref(): read R from self { read self.inner }
    pub mut fn get_mut(): mut R from self { mut self.inner }
    pub take fn into_inner(): R { self.inner }

    // Replaces `buf` with the next line, LF or CRLF included, and views it;
    // none only at end of input with no bytes left. The last line may lack a
    // terminator. The view depends on `buf`, so `buf` cannot be changed while
    // it lives. Memory is the longest line plus this reader's buffer. Bytes that
    // are not UTF-8 fail with `InvalidData` after consuming the line, leaving
    // `buf` empty. An I/O failure also leaves `buf` empty (consumed input is lost).
    pub mut fn read_line_into(mut buf: String): (read Text from buf)? throws Error {
        buf.clear()
        let n = try self.read_line(mut buf)
        if n == 0usize { return none }
        present(buf.as_text())
    }

    // As `read_line_into` for arbitrary bytes: no validation, so only an I/O
    // failure (which leaves the bytes read so far in `buf`) can fail.
    pub mut fn read_bytes_line_into(mut buf: List<u8>): (read [u8] from buf)? throws Error {
        buf.clear()
        let n = try self.read_until(10u8, mut buf)
        if n == 0usize { return none }
        present(buf.as_slice())
    }
}

extend<R: Reader> BufferedReader<R> implements BufRead {
    mut fn fill_buf(): read [u8] from self throws Error {
        if self.pos >= self.filled {
            let n = try self.inner.read_some(self.buf.as_mut_slice())
            if n > self.buf.len() { throw from_kind(ErrorKind.InvalidData) }
            self.pos = 0usize
            self.filled = n
        }
        self.buf.as_slice().split_at(self.filled).0.split_at(self.pos).1
    }
    mut fn consume(n: usize): Unit {
        let remaining = self.filled - self.pos
        self.pos += if n < remaining { n } else { remaining }
    }
}

extend<R: Reader + Seek> BufferedReader<R> implements Seek {
    mut fn seek(pos: SeekFrom): u64 throws Error {
        let unread = self.filled - self.pos
        let adjusted = match pos {
            SeekFrom.Current(offset) => {
                if (unread as u64) > 9223372036854775807u64 {
                    throw from_kind(ErrorKind.InvalidInput)
                }
                let skipped = unread as i64
                let minimum = -9223372036854775807i64 - 1i64
                if offset < minimum + skipped {
                    throw from_kind(ErrorKind.InvalidInput)
                }
                SeekFrom.Current(offset - skipped)
            },
            _ => pos
        }
        let position = try self.inner.seek(adjusted)
        self.pos = 0usize
        self.filled = 0usize
        position
    }

    mut fn stream_position(): u64 throws Error {
        let position = try self.inner.stream_position()
        match position.checked_sub((self.filled - self.pos) as u64) {
            present(logical) => logical,
            none => { core.panic.panic("buffered reader position precedes its buffer") }
        }
    }

    mut fn seek_relative(offset: i64): Unit throws Error {
        if offset >= 0i64 {
            let advance = offset as u64
            if advance <= (self.filled - self.pos) as u64 {
                self.pos += advance as usize
                return
            }
        } else {
            let rewind = (-(offset + 1i64)) as u64 + 1u64
            if rewind <= self.pos as u64 {
                self.pos -= rewind as usize
                return
            }
        }
        let _ = try self.seek(SeekFrom.Current(offset))
    }
}

extend<R: Reader> BufferedReader<R> implements Reader {
    mut fn read_some(mut buf: [u8]): usize throws Error {
        if buf.len() == 0usize { return 0usize }
        let avail = try self.fill_buf()
        var n = buf.len()
        if avail.len() < n { n = avail.len() }
        var i = 0usize
        while i < n {
            buf[i] = avail[i]
            i += 1usize
        }
        self.consume(n)
        n
    }
}

extend<R: Reader + fmt.Debug> BufferedReader<R> implements fmt.Debug {
    fn fmt(mut f: fmt.Formatter): Unit throws fmt.Error {
        var debug = try f.debug_struct("BufferedReader")
        try debug.field("inner", self.inner)
        try debug.field("buffer", self.buf.as_slice())
        try debug.field("position", self.pos)
        try debug.field("filled", self.filled)
        try debug.finish()
    }
}

extend<W: Writer> BufferedWriter<W> {
    pub static fn new(take inner: W): BufferedWriter<W> { buf_writer(take inner) }
    pub static fn with_capacity(capacity: usize, take inner: W): BufferedWriter<W> {
        buf_writer_with_capacity(capacity, take inner)
    }
}

type BufferedDrain<region r> {
    bytes: mut List<u8> from r
    written: usize
    drop {
        let remaining = self.bytes.len() - self.written
        var index = 0usize
        while index < remaining {
            self.bytes[index] = self.bytes[self.written + index]
            index += 1usize
        }
        self.bytes.truncate(remaining)
    }
}

fn tracked_write<W: Writer>(mut inner: W, mut panicked: bool, read bytes: [u8]): usize throws Error {
    let previous = panicked
    panicked = true
    let result = capture inner.write_some(bytes)
    panicked = previous
    match take result {
        success(count) => count,
        failure(error) => throw error
    }
}

extend<W: Writer> BufferedWriter<W> {
    pub fn buffer(): read [u8] from self { self.buf.as_slice() }
    pub fn capacity(): usize { self.capacity }
    pub fn get_ref(): read W from self { read self.inner }
    pub mut fn get_mut(): mut W from self { mut self.inner }
    pub fn buffered(): usize { self.buf.len() }
}

pub fn flush_buffer<W: Writer>(mut writer: BufferedWriter<W>): Unit throws Error {
    var drain = BufferedDrain(mut writer.buf, 0usize)
    while drain.written < drain.bytes.len() {
        let result = capture tracked_write(
            mut writer.inner, mut writer.panicked,
            drain.bytes.as_slice().split_at(drain.written).1
        )
        let count = match take result {
            success(count) => count,
            failure(error) => {
                if error.kind().is(ErrorKind.Interrupted) { continue }
                throw error
            }
        }
        if count == 0usize { throw from_kind(ErrorKind.WriteZero) }
        if count > drain.bytes.len() - drain.written {
            throw from_kind(ErrorKind.InvalidData)
        }
        drain.written += count
    }
}

extend<W: Writer> BufferedWriter<W> implements Writer {
    mut fn write_some(read buf: [u8]): usize throws Error {
        if buf.len() > self.capacity - self.buf.len() { try flush_buffer(mut self) }
        if buf.len() >= self.capacity {
            return try tracked_write(mut self.inner, mut self.panicked, buf)
        }
        self.buf.extend_from_slice(buf)
        buf.len()
    }
    mut fn flush(): Unit throws Error {
        try flush_buffer(mut self)
        try self.inner.flush()
    }
}
extend<W> IntoInnerError<W> not core.marker.RefUnwindSafe;

extend<W> IntoInnerError<W> {
    pub fn error(): read Error from self { read self.error }
    pub take fn into_error(): Error { self.error }
    pub take fn into_inner(): W { self.writer }
    pub take fn into_parts(): (Error, W) { (self.error, self.writer) }
}

extend<W> IntoInnerError<W> implements fmt.Display {
    fn fmt(mut f: fmt.Formatter): Unit throws fmt.Error {
        try Error.(fmt.Display).fmt(self.error, mut f)
    }
}
extend<W> IntoInnerError<W> implements fmt.Debug {
    fn fmt(mut f: fmt.Formatter): Unit throws fmt.Error {
        try Error.(fmt.Debug).fmt(self.error, mut f)
    }
}
extend<W> IntoInnerError<W> implements core.error.Error {}

extend<W> Error implements From<IntoInnerError<W>> {
    static fn from(take value: IntoInnerError<W>): Error { value.error }
}
extend WriterPanicked {
    pub take fn into_inner(): List<u8> { self.bytes }
}
extend WriterPanicked implements fmt.Display {
    fn fmt(mut f: fmt.Formatter): Unit throws fmt.Error {
        try f.write_str("writer panicked with unknown output progress")
    }
}
extend WriterPanicked implements fmt.Debug {
    fn fmt(mut f: fmt.Formatter): Unit throws fmt.Error {
        try f.write_str("WriterPanicked")
    }
}
extend WriterPanicked implements CoreError {}

fn buffered_writer_parts<W: Writer>(take writer: BufferedWriter<W>): (W, Outcome<List<u8>, WriterPanicked>) {
    var owner = core.mem.ManuallyDrop.new(writer)
    let panicked = owner.deref_mut().panicked
    // Safety: the suppressed writer drop is replaced by one move of each owned field.
    let inner = unsafe {
        core.ptr.`read`(core.ptr.from_mut(mut owner.deref_mut().inner))
    }
    let buffer = unsafe {
        core.ptr.`read`(core.ptr.from_mut(mut owner.deref_mut().buf))
    }
    if panicked { (inner, failure(WriterPanicked(buffer))) } else { (inner, success(buffer)) }
}

extend<W: Writer> BufferedWriter<W> {
    pub take fn into_parts(): (W, Outcome<List<u8>, WriterPanicked>) {
        buffered_writer_parts(take self)
    }

    pub take fn into_inner(): W throws IntoInnerError<BufferedWriter<W>> {
        var this = self
        let flushed = capture flush_buffer(mut this)
        match take flushed {
            success(_) => {
                let parts = this.into_parts()
                let _ = parts.1
                parts.0
            },
            failure(error) => { throw IntoInnerError(this, error) }
        }
    }
}

extend<W: Writer + Seek> BufferedWriter<W> implements Seek {
    mut fn seek(pos: SeekFrom): u64 throws Error {
        try flush_buffer(mut self)
        try self.inner.seek(pos)
    }
}

extend<W: Writer + fmt.Debug> BufferedWriter<W> implements fmt.Debug {
    fn fmt(mut f: fmt.Formatter): Unit throws fmt.Error {
        var debug = try f.debug_struct("BufferedWriter")
        try debug.field("inner", self.inner)
        try debug.field("buffer", self.buf.as_slice())
        try debug.field("capacity", self.capacity)
        try debug.finish()
    }
}
