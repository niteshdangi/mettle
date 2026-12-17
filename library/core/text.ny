import super.cmp.Eq
import super.cmp.Ord
import super.cmp.Ordering
import super.cmp.PartialEq
import super.cmp.PartialOrd
import super.clone.Clone
import super.char
import super.iter.{Iterator, BidirectionalIterator, FusedIterator}
import super.fmt.{Debug, Display, Formatter, Error}
import super.ops.RangeEnd
import super.borrow.AsRef
import super.borrow.AsMut

// Unsized, validated UTF-8 view; the view metadata is the byte count. Only
// the checked constructors below create views of Text, which keeps the
// validity invariant: the bytes are well-formed UTF-8.
pub type Text { bytes: [u8] }

pub interface FromStr: Sized {
    type Error;
    static fn from_str(read input: Text): Self throws Self.Error;
}

extend Text {
    pub fn parse<T: FromStr>(): T throws T.Error {
        try T.(FromStr).from_str(read self)
    }
}

// A successful match reports its byte length on a UTF-8 scalar boundary.
// Empty matches stop trimming; a predicate is called only on a present scalar.
pub interface Pattern {
    mut fn match_front(read text: Text): usize?;
    mut fn match_back(read text: Text): usize?;
    mut fn search(read text: Text, reverse: bool): (usize, usize)? {
        var at = if reverse { text.len() } else { 0usize }
        while true {
            let part = if reverse { text.get(0usize, at).or_panic() } else { text.get(at, text.len()).or_panic() }
            let matched = if reverse { self.match_back(part) } else { self.match_front(part) }
            match matched {
                present(length) => {
                    if length > part.len() { super.panic.panic("invalid text pattern length") }
                    let start = if reverse { at - length } else { at }
                    let end = start + length
                    if !text.is_char_boundary(start) || !text.is_char_boundary(end) {
                        super.panic.panic("invalid text pattern boundary")
                    }
                    return present((start, end))
                },
                none => {}
            }
            if reverse {
                if at == 0usize { break }
                at -= 1usize
                while !text.is_char_boundary(at) { at -= 1usize }
            } else {
                if at == text.len() { break }
                at += scalar_width(text.bytes, at)
            }
        }
        none
    }
    mut fn trim_front(read text: Text): read Text from text {
        var start = 0usize
        while start < text.len() {
            let remaining = match text.get(start, text.len()) {
                present(part) => part,
                none => { super.panic.panic("trim pattern boundary invariant failed") }
            }
            match self.match_front(remaining) {
                present(length) => {
                    if length == 0usize { break }
                    if length > remaining.len() || !remaining.is_char_boundary(length) {
                        super.panic.panic("invalid trim pattern boundary")
                    }
                    start += length
                },
                none => { break }
            }
        }
        match text.get(start, text.len()) {
            present(part) => part,
            none => { super.panic.panic("trim pattern boundary invariant failed") }
        }
    }
    mut fn trim_back(read text: Text, keep: usize): read Text from text {
        var end = text.len()
        while end > keep {
            let remaining = match text.get(0usize, end) {
                present(part) => part,
                none => { super.panic.panic("trim pattern boundary invariant failed") }
            }
            match self.match_back(remaining) {
                present(length) => {
                    if length == 0usize { break }
                    if length > end || !remaining.is_char_boundary(end - length) {
                        super.panic.panic("invalid trim pattern boundary")
                    }
                    if length > end - keep { break }
                    end -= length
                },
                none => { break }
            }
        }
        match text.get(0usize, end) {
            present(part) => part,
            none => { super.panic.panic("trim pattern boundary invariant failed") }
        }
    }
}

interface DoubleEndedPattern: Pattern {}
extend char implements DoubleEndedPattern {}
extend<F: mut fn(char): bool> F implements DoubleEndedPattern {}
extend<region r> read [char] from r implements DoubleEndedPattern {}
extend<region r, const N: usize> read [char; N] from r implements DoubleEndedPattern {}
extend<const N: usize> [char; N] implements DoubleEndedPattern {}

interface ClonePattern: Pattern + Sized { fn clone_pattern(): Self; }
extend char implements ClonePattern { fn clone_pattern(): char { self } }
extend<region r> read Text from r implements ClonePattern {
    fn clone_pattern(): read Text from r { self }
}
extend<region r> read [char] from r implements ClonePattern {
    fn clone_pattern(): read [char] from r { self }
}
extend<region r, const N: usize> read [char; N] from r implements ClonePattern {
    fn clone_pattern(): read [char; N] from r { self }
}
extend<const N: usize> [char; N] implements ClonePattern {
    fn clone_pattern(): [char; N] { self }
}
extend<F: mut fn(char): bool + super.clone.Clone> F implements ClonePattern {
    fn clone_pattern(): F { self.clone() }
}

interface DebugPattern: Pattern { fn fmt_pattern(mut f: Formatter): Unit throws Error; }
extend char implements DebugPattern {
    fn fmt_pattern(mut f: Formatter): Unit throws Error { try char.(Debug).fmt(read self, mut f) }
}
extend<region r> read Text from r implements DebugPattern {
    fn fmt_pattern(mut f: Formatter): Unit throws Error { try Text.(Debug).fmt(self, mut f) }
}
extend<region r> read [char] from r implements DebugPattern {
    fn fmt_pattern(mut f: Formatter): Unit throws Error { try self.fmt(mut f) }
}
extend<region r, const N: usize> read [char; N] from r implements DebugPattern {
    fn fmt_pattern(mut f: Formatter): Unit throws Error { try self.fmt(mut f) }
}
extend<const N: usize> [char; N] implements DebugPattern {
    fn fmt_pattern(mut f: Formatter): Unit throws Error { try self.fmt(mut f) }
}
extend<F: mut fn(char): bool + Debug> F implements DebugPattern {
    fn fmt_pattern(mut f: Formatter): Unit throws Error { try F.(Debug).fmt(read self, mut f) }
}
type PatternDebugRef<region r, P> { pattern: read P from r }
extend<region r, P: DebugPattern> PatternDebugRef<region r, P> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error { try self.pattern.fmt_pattern(mut f) }
}

fn find_pattern<P: Pattern>(
    read text: Text, take pattern: P, reverse: bool
): (usize, usize)? {
    var matcher = pattern
    matcher.search(read text, reverse)
}

fn match_text_edge(read text: Text, read pattern: Text, reverse: bool): usize? {
    if pattern.len() > text.len() { return none }
    let start = if reverse { text.len() - pattern.len() } else { 0usize }
    var index = 0usize
    while index < pattern.len() {
        if text.bytes[start + index] != pattern.bytes[index] { return none }
        index += 1usize
    }
    present(pattern.len())
}

fn search_byte(read bytes: [u8], index: usize, reverse: bool): u8 {
    bytes[if reverse { bytes.len() - index - 1usize } else { index }]
}

fn critical_suffix(read bytes: [u8], reverse: bool, less: bool): (usize, usize) {
    var left = 0usize
    var right = 0usize
    var offset = 1usize
    var period = 1usize
    while offset < bytes.len() - right {
        let a = search_byte(bytes, right + offset, reverse)
        let b = search_byte(bytes, left + offset - 1usize, reverse)
        if a == b {
            if offset == period {
                right += period
                offset = 1usize
            } else {
                offset += 1usize
            }
        } else if (a < b) == less {
            right += offset
            offset = 1usize
            period = right - left + 1usize
        } else {
            left = right + 1usize
            right = left
            offset = 1usize
            period = 1usize
        }
    }
    (left, period)
}

fn search_text(read text: Text, read needle: Text, reverse: bool): (usize, usize)? {
    let n = text.len()
    let m = needle.len()
    if m == 0usize {
        let at = if reverse { n } else { 0usize }
        return present((at, at))
    }
    if m > n { return none }
    let first = critical_suffix(needle.bytes, reverse, false)
    let second = critical_suffix(needle.bytes, reverse, true)
    let factor = if first.0 > second.0 { first } else { second }
    let split = factor.0
    var period = factor.1
    var periodic = period <= m - split
    var i = 0usize
    while periodic && i < split {
        if search_byte(needle.bytes, i, reverse) !=
            search_byte(needle.bytes, i + period, reverse) {
            periodic = false
        }
        i += 1usize
    }
    if !periodic {
        let tail = m - split + 1usize
        period = if split > tail { split } else { tail }
    }
    var at = 0usize
    var memory = 0usize
    while at <= n - m {
        var right = if split > memory { split } else { memory }
        while right < m &&
            search_byte(needle.bytes, right, reverse) ==
                search_byte(text.bytes, at + right, reverse) {
            right += 1usize
        }
        if right != m {
            at += right - split + 1usize
            memory = 0usize
        } else {
            var left = split
            while left > memory &&
                search_byte(needle.bytes, left - 1usize, reverse) ==
                    search_byte(text.bytes, at + left - 1usize, reverse) {
                left -= 1usize
            }
            if left <= memory {
                let start = if reverse { n - m - at } else { at }
                return present((start, start + m))
            }
            at += period
            memory = if periodic { m - period } else { 0usize }
        }
    }
    none
}

extend<region r> read Text from r implements Pattern {
    mut fn match_front(read text: Text): usize? {
        match_text_edge(text, self, false)
    }
    mut fn match_back(read text: Text): usize? {
        match_text_edge(text, self, true)
    }
    mut fn search(read text: Text, reverse: bool): (usize, usize)? {
        search_text(text, self, reverse)
    }
}

extend char implements Pattern {
    mut fn match_front(read text: Text): usize? {
        var chars = text.chars()
        match chars.next() {
            present(value) => if value == self { present(value.len_utf8()) } else { none },
            none => none
        }
    }
    mut fn match_back(read text: Text): usize? {
        var chars = text.chars()
        match chars.next_back() {
            present(value) => if value == self { present(value.len_utf8()) } else { none },
            none => none
        }
    }
}

extend<F: mut fn(char): bool> F implements Pattern {
    mut fn match_front(read text: Text): usize? {
        var chars = text.chars()
        match chars.next() {
            present(value) => if self(value) { present(value.len_utf8()) } else { none },
            none => none
        }
    }
    mut fn match_back(read text: Text): usize? {
        var chars = text.chars()
        match chars.next_back() {
            present(value) => if self(value) { present(value.len_utf8()) } else { none },
            none => none
        }
    }
}

fn match_character_set(read text: Text, read values: [char], reverse: bool): usize? {
    var chars = text.chars()
    let next = if reverse { chars.next_back() } else { chars.next() }
    match next {
        present(value) => {
            var index = 0usize
            while index < values.len() {
                if values[index] == value { return present(value.len_utf8()) }
                index += 1usize
            }
            none
        },
        none => none
    }
}

extend<region r> read [char] from r implements Pattern {
    mut fn match_front(read text: Text): usize? { match_character_set(text, self, false) }
    mut fn match_back(read text: Text): usize? { match_character_set(text, self, true) }
}

extend<region r, const N: usize> read [char; N] from r implements Pattern {
    mut fn match_front(read text: Text): usize? { match_character_set(text, self, false) }
    mut fn match_back(read text: Text): usize? { match_character_set(text, self, true) }
}

extend<const N: usize> [char; N] implements Pattern {
    mut fn match_front(read text: Text): usize? { match_character_set(text, read self, false) }
    mut fn match_back(read text: Text): usize? { match_character_set(text, read self, true) }
}

// Byte width of the well-formed scalar starting at `i`, or 0 when the bytes
// there are not well-formed UTF-8 (overlong, surrogate, above U+10FFFF,
// truncated or a stray continuation byte).
fn scalar_width(read bytes: [u8], i: usize): usize {
    let size = bytes.len()
    let first = bytes[i]
    if first < 0x80u8 { return 1usize }
    if first < 0xc2u8 || first > 0xf4u8 { return 0usize }
    let width = if first < 0xe0u8 { 2usize } else if first < 0xf0u8 { 3usize } else { 4usize }
    if size - i < width { return 0usize }
    let second = bytes[i + 1usize]
    var low = 0x80u8
    var high = 0xbfu8
    if first == 0xe0u8 { low = 0xa0u8 }
    if first == 0xedu8 { high = 0x9fu8 }
    if first == 0xf0u8 { low = 0x90u8 }
    if first == 0xf4u8 { high = 0x8fu8 }
    if second < low || second > high { return 0usize }
    var offset = 2usize
    while offset < width {
        if (bytes[i + offset] & 0xc0u8) != 0x80u8 { return 0usize }
        offset += 1usize
    }
    width
}

// Safety: a well-formed scalar of `width` bytes starts at `i`.
fn scalar_at(read bytes: [u8], i: usize, width: usize): char {
    let first = bytes[i] as u32
    var value = first
    if width == 2usize { value = first & 0x1fu32 }
    if width == 3usize { value = first & 0x0fu32 }
    if width == 4usize { value = first & 0x07u32 }
    var offset = 1usize
    while offset < width {
        value = (value << 6u32) | ((bytes[i + offset] as u32) & 0x3fu32)
        offset += 1usize
    }
    unsafe { core.mem.transmute<char>(value) }
}

pub copy type Utf8Error { valid: usize; length: usize? }
extend Utf8Error {
    pub const fn valid_up_to(): usize { self.valid }
    pub const fn error_len(): usize? { self.length }
}
extend Utf8Error implements super.clone.Clone {
    fn clone(): Utf8Error { self }
}
extend Utf8Error implements super.cmp.PartialEq {
    fn eq(read other: Utf8Error): bool {
        self.valid == other.valid && self.length == other.length
    }
}
extend Utf8Error implements super.cmp.Eq {}

extend Utf8Error implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("Utf8Error")
        try debug.field("valid_up_to", self.valid)
        try debug.field("error_len", self.length)
        try debug.finish()
    }
}
extend Utf8Error implements super.fmt.Display {
    fn fmt(mut f: Formatter): Unit throws Error {
        try f.write_str("invalid UTF-8 sequence")
    }
}
extend Utf8Error implements super.error.Error {}

const fn validate_utf8(read bytes: [u8]): Utf8Error? {
    var i = 0usize
    while i < bytes.len() {
        let first = bytes[i]
        if first < 0x80u8 { i += 1usize; continue }
        if first < 0xc2u8 || first > 0xf4u8 { return present(Utf8Error(i, present(1usize))) }
        let needed = if first < 0xe0u8 { 2usize } else if first < 0xf0u8 { 3usize } else { 4usize }
        var offset = 1usize
        while offset < needed {
            if offset == bytes.len() - i { return present(Utf8Error(i, none)) }
            let byte = bytes[i + offset]
            var low = 0x80u8
            var high = 0xbfu8
            if offset == 1usize {
                if first == 0xe0u8 { low = 0xa0u8 }
                if first == 0xedu8 { high = 0x9fu8 }
                if first == 0xf0u8 { low = 0x90u8 }
                if first == 0xf4u8 { high = 0x8fu8 }
            }
            if byte < low || byte > high { return present(Utf8Error(i, present(offset))) }
            offset += 1usize
        }
        i += needed
    }
    none
}

pub const fn from_utf8(read bytes: [u8]): (Outcome<read Text from bytes, Utf8Error>) {
    match validate_utf8(bytes) {
        present(error) => failure(error),
        none => success(unsafe { from_utf8_unchecked(bytes) })
    }
}

pub const fn from_utf8_mut(mut bytes: [u8]): (Outcome<mut Text from bytes, Utf8Error>) {
    match validate_utf8(read bytes) {
        present(error) => failure(error),
        none => success(unsafe { from_utf8_unchecked_mut(mut bytes) })
    }
}

// Safety: `bytes` is well-formed UTF-8.
pub unsafe const fn from_utf8_unchecked(read bytes: [u8]): read Text from bytes {
    let fat = core.ptr.from_ref(bytes)
    let view = unsafe { core.mem.transmute<ptr<read Text>>(fat) }
    unsafe { read *view }
}

// Safety: `bytes` is well-formed UTF-8 and stays so while the view is live.
pub unsafe const fn from_utf8_unchecked_mut(mut bytes: [u8]): mut Text from bytes {
    let fat = core.ptr.from_mut(bytes)
    let view = unsafe { core.mem.transmute<ptr<mut Text>>(fat) }
    unsafe { mut *view }
}

pub type Chars<region r> { bytes: read [u8] from r; front: usize; back: usize }
fn count_chars(read bytes: [u8]): usize {
    var count = 0usize
    var index = 0usize
    while index < bytes.len() {
        index += scalar_width(bytes, index)
        count += 1usize
    }
    count
}
extend<region r> Chars<region r> {
    pub fn len(): usize { count_chars(self.as_str().as_bytes()) }
    pub fn as_str(): read Text from r {
        let bytes = match super.slice.subslice(self.bytes, self.front, self.back) {
            present(part) => part,
            none => { super.panic.panic("character iterator boundary invariant failed") }
        }
        unsafe { from_utf8_unchecked(bytes) }
    }
}
extend<region r> Chars<region r> implements Iterator {
    type Item = char
    fn size_hint(): (usize, usize?) {
        let bytes = self.back - self.front
        (bytes / 4usize + if bytes % 4usize == 0usize { 0usize } else { 1usize }, present(bytes))
    }
    mut fn next(): char? {
        if self.front >= self.back { return none }
        let width = scalar_width(self.bytes, self.front)
        let value = scalar_at(self.bytes, self.front, width)
        self.front += width
        present(value)
    }
}
extend<region r> Chars<region r> implements BidirectionalIterator {
    mut fn next_back(): char? {
        if self.front >= self.back { return none }
        var start = self.back - 1usize
        while start > self.front && (self.bytes[start] & 0xc0u8) == 0x80u8 {
            start -= 1usize
        }
        let width = self.back - start
        let value = scalar_at(self.bytes, start, width)
        self.back = start
        present(value)
    }
}
extend<region r> Chars<region r> implements super.clone.Clone {
    fn clone(): Chars<region r> {
        Chars(self.bytes, self.front, self.back)
    }
}
extend<region r> Chars<region r> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("Chars")
        try debug.field("text", self.as_str())
        try debug.field("remaining", self.len())
        try debug.finish()
    }
}

pub type CharIndices<region r> { bytes: read [u8] from r; front: usize; back: usize }
extend<region r> CharIndices<region r> {
    pub fn len(): usize { count_chars(self.as_str().as_bytes()) }
    pub fn as_str(): read Text from r {
        let bytes = match super.slice.subslice(self.bytes, self.front, self.back) {
            present(part) => part,
            none => { super.panic.panic("character iterator boundary invariant failed") }
        }
        unsafe { from_utf8_unchecked(bytes) }
    }
    pub fn offset(): usize { self.front }
}
extend<region r> CharIndices<region r> implements Iterator {
    type Item = (usize, char)
    fn size_hint(): (usize, usize?) {
        let bytes = self.back - self.front
        (bytes / 4usize + if bytes % 4usize == 0usize { 0usize } else { 1usize }, present(bytes))
    }
    mut fn next(): (usize, char)? {
        if self.front >= self.back { return none }
        let start = self.front
        let width = scalar_width(self.bytes, start)
        let value = scalar_at(self.bytes, start, width)
        self.front += width
        present((start, value))
    }
}
extend<region r> CharIndices<region r> implements BidirectionalIterator {
    mut fn next_back(): (usize, char)? {
        if self.front >= self.back { return none }
        var start = self.back - 1usize
        while start > self.front && (self.bytes[start] & 0xc0u8) == 0x80u8 {
            start -= 1usize
        }
        let width = self.back - start
        let value = scalar_at(self.bytes, start, width)
        self.back = start
        present((start, value))
    }
}
extend<region r> CharIndices<region r> implements super.clone.Clone {
    fn clone(): CharIndices<region r> {
        CharIndices(self.bytes, self.front, self.back)
    }
}
extend<region r> CharIndices<region r> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("CharIndices")
        try debug.field("text", self.as_str())
        try debug.field("remaining", self.len())
        try debug.finish()
    }
}

fn has_cased_after(read text: Text, byte_index: usize): bool {
    match text.get(byte_index, text.len()) {
        present(suffix) => {
            var chars = suffix.chars()
            match chars.next() { present(_) => {}, none => { return false } }
            while true {
                match chars.next() {
                    present(c) => {
                        if !c.is_case_ignorable() { return c.is_cased() }
                    },
                    none => { return false }
                }
            }
            false
        },
        none => false
    }
}

// Tab, line feed, form feed, carriage return and space: not vertical tab.
const fn is_ascii_whitespace(byte: u8): bool {
    byte == 0x09u8 || byte == 0x0au8 || byte == 0x0cu8 || byte == 0x0du8 || byte == 0x20u8
}

pub type LowercaseChars<region r> {
    text: read Text from r;
    source: CharIndices<region r>;
    pending: super.char.CaseMapping;
    pending_ready: bool;
    preceding_cased: bool
}
extend<region r> LowercaseChars<region r> implements Iterator {
    type Item = char
    mut fn next(): char? {
        while true {
            if self.pending_ready {
                match self.pending.next() {
                    present(c) => { return present(c) },
                    none => { self.pending_ready = false }
                }
            }
            match self.source.next() {
                present(item) => {
                    let c = item.1
                    var mapping = c.to_lowercase()
                    if c == '\u{03a3}' && self.preceding_cased &&
                        !has_cased_after(self.text, item.0) {
                        mapping = '\u{03c2}'.to_lowercase()
                    }
                    if !c.is_case_ignorable() {
                        self.preceding_cased = c.is_cased()
                    }
                    self.pending = mapping
                    self.pending_ready = true
                },
                none => { return none }
            }
        }
        none
    }
}

pub type UppercaseChars<region r> {
    source: CharIndices<region r>;
    pending: super.char.CaseMapping;
    pending_ready: bool
}
pub type TextEscape<region r> {
    chars: Chars<region r>;
    pending: super.char.Escape;
    pending_ready: bool;
    unicode: bool;
    debug: bool;
    first: bool
}
extend<region r> TextEscape<region r> implements Iterator {
    type Item = char
    mut fn next(): char? {
        while true {
            if self.pending_ready {
                match self.pending.next() {
                    present(c) => { return present(c) },
                    none => { self.pending_ready = false }
                }
            }
            match self.chars.next() {
                present(c) => {
                    self.pending = if self.unicode { c.escape_unicode() }
                        else if self.debug { c.escape_debug_ext(true, true, self.first) }
                        else { c.escape_default() }
                    self.first = false
                    self.pending_ready = true
                },
                none => { return none }
            }
        }
        none
    }
}
extend<region r> TextEscape<region r> implements FusedIterator {}
extend<region r> TextEscape<region r> implements Clone {
    fn clone(): TextEscape<region r> {
        TextEscape(
            self.chars.clone(),
            self.pending.clone(),
            self.pending_ready,
            self.unicode,
            self.debug,
            self.first
        )
    }
}

fn fmt_text_escape<region r>(mut f: Formatter, read value: TextEscape<region r>): Unit throws Error {
    var chars = value.chars.clone()
    var first = value.first
    if value.pending_ready {
        try char.Escape.(Display).fmt(read value.pending, mut f)
    }
    while true {
        match mut chars.next() {
            present(c) => {
                let escaped = if value.unicode { c.escape_unicode() }
                    else if value.debug { c.escape_debug_ext(true, true, first) }
                    else { c.escape_default() }
                try char.Escape.(Display).fmt(escaped, mut f)
                first = false
            },
            none => { break }
        }
    }
}
extend<region r> TextEscape<region r> implements Display {
    fn fmt(mut f: Formatter): Unit throws Error { try fmt_text_escape(mut f, self) }
}
extend<region r> TextEscape<region r> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try f.write_str("TextEscape(\"")
        try fmt_text_escape(mut f, self)
        try f.write_str("\")")
    }
}
extend<region r> UppercaseChars<region r> implements Iterator {
    type Item = char
    mut fn next(): char? {
        while true {
            if self.pending_ready {
                match self.pending.next() {
                    present(c) => { return present(c) },
                    none => { self.pending_ready = false }
                }
            }
            match self.source.next() {
                present(item) => {
                    self.pending = item.1.to_uppercase()
                    self.pending_ready = true
                },
                none => { return none }
            }
        }
        none
    }
}

pub type Split<region r, P = read Text from r> {
    rest: read Text from r
    pattern: P
    done: bool
    front_empty: bool
    back_empty: bool
}
extend<region r, P: Pattern> Split<region r, P> {
    mut fn finish(): (read Text from r)? {
        if self.done { return none }
        self.done = true
        present(self.rest)
    }
    mut fn next_reverse(): (read Text from r)? {
        if self.done { return none }
        let end = self.rest.len()
        var search_end = end
        if !self.back_empty {
            if end == 0usize { return self.finish() }
            search_end = end - 1usize
            while !self.rest.is_char_boundary(search_end) { search_end -= 1usize }
        }
        let search = self.rest.get(0usize, search_end).or_panic()
        match self.pattern.search(search, true) {
            present((start, stop)) => {
                self.back_empty = stop != start
                let piece = self.rest.get(stop, end).or_panic()
                self.rest = self.rest.get(0usize, start).or_panic()
                present(piece)
            },
            none => self.finish()
        }
    }
}
extend<region r, P: Pattern> Split<region r, P> implements Iterator {
    type Item = read Text from r
    mut fn next(): (read Text from r)? {
        if self.done { return none }
        var search_start = 0usize
        if !self.front_empty {
            if self.rest.is_empty() { return self.finish() }
            search_start = scalar_width(self.rest.bytes, 0usize)
        }
        let search = self.rest.get(search_start, self.rest.len()).or_panic()
        match self.pattern.search(search, false) {
            present((start, stop)) => {
                self.front_empty = stop != start
                let piece = self.rest.get(0usize, search_start + start).or_panic()
                self.rest = self.rest.get(search_start + stop, self.rest.len()).or_panic()
                present(piece)
            },
            none => self.finish()
        }
    }
}
extend<region r, P: DoubleEndedPattern> Split<region r, P> implements BidirectionalIterator {
    mut fn next_back(): (read Text from r)? { self.next_reverse() }
}
extend<region r, P: ClonePattern> Split<region r, P> implements super.clone.Clone {
    fn clone(): Split<region r, P> {
        Split(self.rest, self.pattern.clone_pattern(), self.done, self.front_empty, self.back_empty)
    }
}
extend<region r, P: DebugPattern> Split<region r, P> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("Split")
        try debug.field("rest", self.rest)
        try debug.field("separator", PatternDebugRef(read self.pattern))
        try debug.field("done", self.done)
        try debug.finish()
    }
}
pub type RSplit<region r, P> { inner: Split<region r, P> }
extend<region r, P: ClonePattern> RSplit<region r, P> implements Clone {
    fn clone(): RSplit<region r, P> { RSplit(self.inner.clone()) }
}
extend<region r, P: Pattern> RSplit<region r, P> implements Iterator {
    type Item = read Text from r
    mut fn next(): (read Text from r)? { self.inner.next_reverse() }
}
extend<region r, P: DoubleEndedPattern> RSplit<region r, P> implements BidirectionalIterator {
    mut fn next_back(): (read Text from r)? { self.inner.next() }
}

pub type SplitN<region r> { inner: Split<region r, read Text from r>; remaining: usize }
extend<region r> SplitN<region r> implements super.clone.Clone {
    fn clone(): SplitN<region r> { SplitN(self.inner.clone(), self.remaining) }
}
extend<region r> SplitN<region r> implements Iterator {
    type Item = read Text from r
    mut fn next(): (read Text from r)? {
        if self.remaining == 0usize { return none }
        self.remaining -= 1usize
        if self.remaining == 0usize { self.inner.finish() } else { self.inner.next() }
    }
}
pub type RSplitN<region r> { inner: Split<region r, read Text from r>; remaining: usize }
extend<region r> RSplitN<region r> implements super.clone.Clone {
    fn clone(): RSplitN<region r> { RSplitN(self.inner.clone(), self.remaining) }
}
extend<region r> RSplitN<region r> implements Iterator {
    type Item = read Text from r
    mut fn next(): (read Text from r)? {
        if self.remaining == 0usize { return none }
        self.remaining -= 1usize
        if self.remaining == 0usize { self.inner.finish() } else { self.inner.next_reverse() }
    }
}
type TerminatorSplit<region r, P> {
    inner: Split<region r, P>
    skip_trailing: bool
}
extend<region r, P: ClonePattern> TerminatorSplit<region r, P> implements super.clone.Clone {
    fn clone(): TerminatorSplit<region r, P> {
        TerminatorSplit(self.inner.clone(), self.skip_trailing)
    }
}
extend<region r, P: Pattern> TerminatorSplit<region r, P> {
    mut fn next_front(): (read Text from r)? {
        match self.inner.next() {
            present(piece) => {
                if self.skip_trailing && self.inner.done && piece.is_empty() { return none }
                present(piece)
            },
            none => none
        }
    }
    mut fn next_back_split(): (read Text from r)? {
        match self.inner.next_reverse() {
            present(piece) => {
                if self.skip_trailing {
                    self.skip_trailing = false
                    if piece.is_empty() { return self.inner.next_reverse() }
                }
                present(piece)
            },
            none => none
        }
    }
}

pub type SplitTerminator<region r, P = read Text from r> { inner: TerminatorSplit<region r, P> }
extend<region r, P: Pattern> SplitTerminator<region r, P> implements Iterator {
    type Item = read Text from r
    mut fn next(): (read Text from r)? { self.inner.next_front() }
}
extend<region r, P: DoubleEndedPattern> SplitTerminator<region r, P> implements BidirectionalIterator {
    mut fn next_back(): (read Text from r)? { self.inner.next_back_split() }
}
extend<region r, P: ClonePattern> SplitTerminator<region r, P> implements super.clone.Clone {
    fn clone(): SplitTerminator<region r, P> { SplitTerminator(self.inner.clone()) }
}
pub type RSplitTerminator<region r, P = read Text from r> { inner: TerminatorSplit<region r, P> }
extend<region r, P: Pattern> RSplitTerminator<region r, P> implements Iterator {
    type Item = read Text from r
    mut fn next(): (read Text from r)? { self.inner.next_back_split() }
}
extend<region r, P: DoubleEndedPattern> RSplitTerminator<region r, P> implements BidirectionalIterator {
    mut fn next_back(): (read Text from r)? { self.inner.next_front() }
}
extend<region r, P: ClonePattern> RSplitTerminator<region r, P> implements super.clone.Clone {
    fn clone(): RSplitTerminator<region r, P> { RSplitTerminator(self.inner.clone()) }
}
pub type SplitInclusive<region r> {
    rest: read Text from r
    separator: read Text from r
    done: bool
    first: bool
}
extend<region r> SplitInclusive<region r> implements Clone {
    fn clone(): SplitInclusive<region r> {
        SplitInclusive(self.rest, self.separator, self.done, self.first)
    }
}
extend<region r> SplitInclusive<region r> implements Iterator {
    type Item = read Text from r
    mut fn next(): (read Text from r)? {
        if self.done { return none }
        if self.separator.is_empty() {
            if self.first {
                self.first = false
                if self.rest.is_empty() { self.done = true }
                return self.rest.get(0usize, 0usize)
            }
            if self.rest.is_empty() { self.done = true; return none }
            let end = scalar_width(self.rest.bytes, 0usize)
            let piece = self.rest.get(0usize, end).or_panic()
            self.rest = self.rest.get(end, self.rest.len()).or_panic()
            if self.rest.is_empty() { self.done = true }
            return present(piece)
        }
        if self.rest.is_empty() { self.done = true; return none }
        match self.rest.find(read *self.separator) {
            present(at) => {
                let end = at + self.separator.len()
                let piece = self.rest.get(0usize, end).or_panic()
                self.rest = self.rest.get(end, self.rest.len()).or_panic()
                if self.rest.is_empty() { self.done = true }
                present(piece)
            },
            none => { self.done = true; present(self.rest) }
        }
    }
}

pub type Matches<region r, P = read Text from r> {
    text: read Text from r
    pattern: P
    front: usize
    back: usize
    done: bool
}
extend<region r, P: Pattern> Matches<region r, P> {
    mut fn next_range(reverse: bool): (usize, usize)? {
        if self.done { return none }
        let part = self.text.get(self.front, self.back).or_panic()
        match self.pattern.search(part, reverse) {
            present((start, end)) => {
                let first = self.front + start
                let last = self.front + end
                if first == last {
                    if self.front == self.back { self.done = true }
                    else if reverse {
                        self.back -= 1usize
                        while !self.text.is_char_boundary(self.back) { self.back -= 1usize }
                    } else { self.front += scalar_width(self.text.bytes, self.front) }
                } else if reverse { self.back = first }
                else { self.front = last }
                present((first, last))
            },
            none => { self.done = true; none }
        }
    }
}
extend<region r, P: Pattern> Matches<region r, P> implements Iterator {
    type Item = read Text from r
    mut fn next(): (read Text from r)? {
        match self.next_range(false) {
            present((start, end)) => self.text.get(start, end),
            none => none
        }
    }
}
extend<region r, P: DoubleEndedPattern> Matches<region r, P> implements BidirectionalIterator {
    mut fn next_back(): (read Text from r)? {
        match self.next_range(true) {
            present((start, end)) => self.text.get(start, end),
            none => none
        }
    }
}
pub type RMatches<region r, P> { inner: Matches<region r, P> }
extend<region r, P: Pattern> RMatches<region r, P> implements Iterator {
    type Item = read Text from r
    mut fn next(): (read Text from r)? {
        match self.inner.next_range(true) {
            present((start, end)) => self.inner.text.get(start, end),
            none => none
        }
    }
}
extend<region r, P: DoubleEndedPattern> RMatches<region r, P> implements BidirectionalIterator {
    mut fn next_back(): (read Text from r)? { self.inner.next() }
}
pub type MatchIndices<region r, P = read Text from r> { inner: Matches<region r, P> }
extend<region r, P: Pattern> MatchIndices<region r, P> implements Iterator {
    type Item = (usize, read Text from r)
    mut fn next(): (usize, read Text from r)? {
        match self.inner.next_range(false) {
            present((start, end)) => present((start, self.inner.text.get(start, end).or_panic())),
            none => none
        }
    }
}
extend<region r, P: DoubleEndedPattern> MatchIndices<region r, P> implements BidirectionalIterator {
    mut fn next_back(): (usize, read Text from r)? {
        match self.inner.next_range(true) {
            present((start, end)) => present((start, self.inner.text.get(start, end).or_panic())),
            none => none
        }
    }
}
pub type RMatchIndices<region r, P> { inner: Matches<region r, P> }
extend<region r, P: Pattern> RMatchIndices<region r, P> implements Iterator {
    type Item = (usize, read Text from r)
    mut fn next(): (usize, read Text from r)? {
        match self.inner.next_range(true) {
            present((start, end)) => present((start, self.inner.text.get(start, end).or_panic())),
            none => none
        }
    }
}
extend<region r, P: DoubleEndedPattern> RMatchIndices<region r, P> implements BidirectionalIterator {
    mut fn next_back(): (usize, read Text from r)? {
        match self.inner.next_range(false) {
            present((start, end)) => present((start, self.inner.text.get(start, end).or_panic())),
            none => none
        }
    }
}
extend<region r, P: ClonePattern> Matches<region r, P> implements super.clone.Clone {
    fn clone(): Matches<region r, P> {
        Matches(self.text, self.pattern.clone_pattern(), self.front, self.back, self.done)
    }
}
extend<region r, P: ClonePattern> RMatches<region r, P> implements super.clone.Clone {
    fn clone(): RMatches<region r, P> { RMatches(self.inner.clone()) }
}
extend<region r, P: ClonePattern> MatchIndices<region r, P> implements super.clone.Clone {
    fn clone(): MatchIndices<region r, P> { MatchIndices(self.inner.clone()) }
}
extend<region r, P: ClonePattern> RMatchIndices<region r, P> implements super.clone.Clone {
    fn clone(): RMatchIndices<region r, P> { RMatchIndices(self.inner.clone()) }
}

pub type SplitWhitespace<region r> {
    rest: read Text from r;
    ascii: bool
}
extend<region r> SplitWhitespace<region r> implements Iterator {
    type Item = read Text from r
    mut fn next(): (read Text from r)? {
        var start = 0usize
        while start < self.rest.len() {
            let width = scalar_width(self.rest.bytes, start)
            let whitespace = if self.ascii {
                width == 1usize && is_ascii_whitespace(self.rest.bytes[start])
            } else {
                scalar_at(self.rest.bytes, start, width).is_whitespace()
            }
            if !whitespace { break }
            start += width
        }
        if start == self.rest.len() {
            self.rest = match self.rest.get(start, start) {
                present(empty) => empty,
                none => { super.panic.panic("split boundary invariant failed") }
            }
            return none
        }
        var end = start
        while end < self.rest.len() {
            let width = scalar_width(self.rest.bytes, end)
            let whitespace = if self.ascii {
                width == 1usize && is_ascii_whitespace(self.rest.bytes[end])
            } else {
                scalar_at(self.rest.bytes, end, width).is_whitespace()
            }
            if whitespace { break }
            end += width
        }
        let item = match self.rest.get(start, end) {
            present(value) => value,
            none => { super.panic.panic("split boundary invariant failed") }
        }
        self.rest = match self.rest.get(end, self.rest.len()) {
            present(value) => value,
            none => { super.panic.panic("split boundary invariant failed") }
        }
        present(item)
    }
}
extend<region r> SplitWhitespace<region r> implements BidirectionalIterator {
    mut fn next_back(): (read Text from r)? {
        var end = self.rest.len()
        while end > 0usize {
            var start = end - 1usize
            while start > 0usize && (self.rest.bytes[start] & 0xc0u8) == 0x80u8 {
                start -= 1usize
            }
            let width = end - start
            let whitespace = if self.ascii {
                width == 1usize && is_ascii_whitespace(self.rest.bytes[start])
            } else {
                scalar_at(self.rest.bytes, start, width).is_whitespace()
            }
            if !whitespace { break }
            end = start
        }
        if end == 0usize {
            self.rest = match self.rest.get(0usize, 0usize) {
                present(empty) => empty,
                none => { super.panic.panic("split boundary invariant failed") }
            }
            return none
        }

        var start = end
        while start > 0usize {
            var previous = start - 1usize
            while previous > 0usize &&
                (self.rest.bytes[previous] & 0xc0u8) == 0x80u8 {
                previous -= 1usize
            }
            let width = start - previous
            let whitespace = if self.ascii {
                width == 1usize && is_ascii_whitespace(self.rest.bytes[previous])
            } else {
                scalar_at(self.rest.bytes, previous, width).is_whitespace()
            }
            if whitespace { break }
            start = previous
        }
        let item = match self.rest.get(start, end) {
            present(value) => value,
            none => { super.panic.panic("split boundary invariant failed") }
        }
        self.rest = match self.rest.get(0usize, start) {
            present(value) => value,
            none => { super.panic.panic("split boundary invariant failed") }
        }
        present(item)
    }
}
extend<region r> SplitWhitespace<region r> implements super.clone.Clone {
    fn clone(): SplitWhitespace<region r> { SplitWhitespace(self.rest, self.ascii) }
}
extend<region r> SplitWhitespace<region r> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("SplitWhitespace")
        try debug.field("rest", self.rest)
        try debug.field("ascii", self.ascii)
        try debug.finish()
    }
}

extend<region r, P: DebugPattern> RSplit<region r, P> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("RSplit")
        try debug.field("inner", read self.inner)
        try debug.finish()
    }
}
extend<region r> SplitN<region r> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("SplitN")
        try debug.field("inner", read self.inner)
        try debug.field("remaining", self.remaining)
        try debug.finish()
    }
}
extend<region r> RSplitN<region r> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("RSplitN")
        try debug.field("inner", read self.inner)
        try debug.field("remaining", self.remaining)
        try debug.finish()
    }
}
extend<region r, P: DebugPattern> SplitTerminator<region r, P> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("SplitTerminator")
        try debug.field("inner", read self.inner.inner)
        try debug.field("skip_trailing", self.inner.skip_trailing)
        try debug.finish()
    }
}
extend<region r, P: DebugPattern> RSplitTerminator<region r, P> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("RSplitTerminator")
        try debug.field("inner", read self.inner.inner)
        try debug.field("skip_trailing", self.inner.skip_trailing)
        try debug.finish()
    }
}
extend<region r> SplitInclusive<region r> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("SplitInclusive")
        try debug.field("rest", self.rest)
        try debug.field("separator", self.separator)
        try debug.field("done", self.done)
        try debug.field("first", self.first)
        try debug.finish()
    }
}
extend<region r, P: DebugPattern> Matches<region r, P> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("Matches")
        try debug.field("text", self.text)
        try debug.field("pattern", PatternDebugRef(read self.pattern))
        try debug.field("front", self.front)
        try debug.field("back", self.back)
        try debug.field("done", self.done)
        try debug.finish()
    }
}
extend<region r, P: DebugPattern> RMatches<region r, P> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("RMatches")
        try debug.field("inner", read self.inner)
        try debug.finish()
    }
}
extend<region r, P: DebugPattern> MatchIndices<region r, P> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("MatchIndices")
        try debug.field("inner", read self.inner)
        try debug.finish()
    }
}
extend<region r, P: DebugPattern> RMatchIndices<region r, P> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("RMatchIndices")
        try debug.field("inner", read self.inner)
        try debug.finish()
    }
}

// Concrete iterator storage for native lowering of the forward text iterators.
type TextParts<region r> {
    text: read Text from r
    separator: read Text from r
    separator_char: char
    mode: u8
    offset: usize
    done: bool
}

extend<region r> TextParts<region r> implements Iterator {
    type Item = read Text from r

    mut fn next(): (read Text from r)? {
        if self.done { return none }
        let text = self.text
        let bytes = text.as_bytes()
        let start = self.offset
        let size = bytes.len()
        if self.mode == 1u8 {
            var first = start
            while first < size && is_ascii_whitespace(bytes[first]) { first += 1usize }
            if first == size { self.done = true; return none }
            var end = first + 1usize
            while end < size && !is_ascii_whitespace(bytes[end]) { end += 1usize }
            self.offset = end
            return present(text.split_at(end).0.split_at(first).1)
        }
        if self.mode == 2u8 {
            if start == size { return none }
            var end = start
            while end < size && bytes[end] != b'\n' { end += 1usize }
            self.offset = if end < size { end + 1usize } else { size }
            if end < size && end > start && bytes[end - 1usize] == b'\r' { end -= 1usize }
            return present(text.split_at(end).0.split_at(start).1)
        }
        if self.mode == 0u8 && self.separator.is_empty() {
            if start == 0usize {
                self.offset = 1usize
                return present(text.split_at(0usize).0)
            }
            let first = start - 1usize
            if first == size {
                self.done = true
                return present(text.split_at(size).1)
            }
            let end = first + scalar_width(bytes, first)
            self.offset = end + 1usize
            return present(text.split_at(end).0.split_at(first).1)
        }
        let rest = text.split_at(start).1
        if self.mode == 4u8 {
            var index = start
            let separator = self.separator_char
            for scalar in rest.chars() {
                let end = index + scalar_width(bytes, index)
                if scalar == separator {
                    self.offset = end
                    return present(text.split_at(index).0.split_at(start).1)
                }
                index = end
            }
        } else if let present((part, tail)) = rest.split_once(self.separator) {
            self.offset = size - tail.len()
            return present(part)
        }
        self.done = true
        present(rest)
    }
}

// Lines ended by `\n` or `\r\n`; a final line without a terminator is kept and
// a trailing terminator does not produce an empty line.
pub type Lines<region r> { text: read Text from r; front: usize; back: usize; newline: read Text from r }
extend<region r> Lines<region r> implements Iterator {
    type Item = read Text from r
    mut fn next(): (read Text from r)? {
        if self.front == self.back { return none }
        let rest = self.text.get(self.front, self.back).or_panic()
        match self.newline.search(rest, false) {
            present((start, stop)) => {
                var end = self.front + start
                if end > self.front && self.text.bytes[end - 1usize] == '\r' as u8 {
                    end -= 1usize
                }
                let line = self.text.get(self.front, end).or_panic()
                self.front += stop
                present(line)
            },
            none => {
                let line = self.text.get(self.front, self.back).or_panic()
                self.front = self.back
                present(line)
            }
        }
    }
}
extend<region r> Lines<region r> implements BidirectionalIterator {
    mut fn next_back(): (read Text from r)? {
        if self.front == self.back { return none }
        var end = self.back
        if self.text.bytes[end - 1usize] == '\n' as u8 {
            end -= 1usize
        }
        let rest = self.text.get(self.front, end).or_panic()
        match self.newline.search(rest, true) {
            present((start, stop)) => {
                let line_start = self.front + stop
                var line_end = end
                if end < self.back && line_end > line_start &&
                    self.text.bytes[line_end - 1usize] == '\r' as u8 {
                    line_end -= 1usize
                }
                let line = self.text.get(line_start, line_end).or_panic()
                self.back = self.front + stop
                present(line)
            },
            none => {
                var line_end = end
                if end < self.back && line_end > self.front &&
                    self.text.bytes[line_end - 1usize] == '\r' as u8 {
                    line_end -= 1usize
                }
                let line = self.text.get(self.front, line_end).or_panic()
                self.back = self.front
                present(line)
            }
        }
    }
}
extend<region r> Lines<region r> implements super.clone.Clone {
    fn clone(): Lines<region r> { Lines(self.text, self.front, self.back, self.newline) }
}

pub type Bytes<region r> { bytes: read [u8] from r; front: usize; back: usize }
extend<region r> Bytes<region r> implements Iterator {
    type Item = u8
    fn size_hint(): (usize, usize?) {
        let remaining = self.back - self.front
        (remaining, present(remaining))
    }
    mut fn next(): u8? {
        if self.front >= self.back { return none }
        let value = self.bytes[self.front]
        self.front += 1usize
        present(value)
    }
}
extend<region r> Bytes<region r> implements BidirectionalIterator {
    mut fn next_back(): u8? {
        if self.front >= self.back { return none }
        self.back -= 1usize
        present(self.bytes[self.back])
    }
}
extend<region r> Bytes<region r> implements super.iter.ExactSizeIterator {}
extend<region r> Bytes<region r> implements super.clone.Clone {
    fn clone(): Bytes<region r> { Bytes(self.bytes, self.front, self.back) }
}
extend<region r> Bytes<region r> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("Bytes")
        try debug.field("bytes", self.bytes)
        try debug.field("front", self.front)
        try debug.field("back", self.back)
        try debug.finish()
    }
}

pub type TextUtf16<region r> {
    chars: Chars<region r>;
    front_pending: u16;
    front_pending_ready: bool;
    back_pending: u16;
    back_pending_ready: bool
}
extend<region r> TextUtf16<region r> implements Iterator {
    type Item = u16
    mut fn next(): u16? {
        if self.front_pending_ready {
            self.front_pending_ready = false
            return present(self.front_pending)
        }
        match self.chars.next() {
            present(c) => {
                let value = c as u32
                if value < 0x10000u32 { return present(value as u16) }
                let scalar = value - 0x10000u32
                self.front_pending = (0xdc00u32 + (scalar & 0x3ffu32)) as u16
                self.front_pending_ready = true
                present((0xd800u32 + (scalar >> 10u32)) as u16)
            },
            none => {
                if self.back_pending_ready {
                    self.back_pending_ready = false
                    present(self.back_pending)
                } else {
                    none
                }
            }
        }
    }
}
extend<region r> TextUtf16<region r> implements BidirectionalIterator {
    mut fn next_back(): u16? {
        if self.back_pending_ready {
            self.back_pending_ready = false
            return present(self.back_pending)
        }
        match self.chars.next_back() {
            present(c) => {
                let value = c as u32
                if value < 0x10000u32 { return present(value as u16) }
                let scalar = value - 0x10000u32
                self.back_pending = (0xd800u32 + (scalar >> 10u32)) as u16
                self.back_pending_ready = true
                present((0xdc00u32 + (scalar & 0x3ffu32)) as u16)
            },
            none => {
                if self.front_pending_ready {
                    self.front_pending_ready = false
                    present(self.front_pending)
                } else {
                    none
                }
            }
        }
    }
}
extend<region r> TextUtf16<region r> implements super.clone.Clone {
    fn clone(): TextUtf16<region r> {
        TextUtf16(
            self.chars.clone(), self.front_pending, self.front_pending_ready,
            self.back_pending, self.back_pending_ready
        )
    }
}

extend<region r> Chars<region r> implements FusedIterator {}
extend<region r> CharIndices<region r> implements FusedIterator {}
extend<region r> LowercaseChars<region r> implements FusedIterator {}
extend<region r> UppercaseChars<region r> implements FusedIterator {}
extend<region r, P: Pattern> Split<region r, P> implements FusedIterator {}
extend<region r, P: Pattern> RSplit<region r, P> implements FusedIterator {}
extend<region r> SplitN<region r> implements FusedIterator {}
extend<region r> RSplitN<region r> implements FusedIterator {}
extend<region r, P: Pattern> SplitTerminator<region r, P> implements FusedIterator {}
extend<region r, P: Pattern> RSplitTerminator<region r, P> implements FusedIterator {}
extend<region r> SplitInclusive<region r> implements FusedIterator {}
extend<region r, P: Pattern> Matches<region r, P> implements FusedIterator {}
extend<region r, P: Pattern> RMatches<region r, P> implements FusedIterator {}
extend<region r, P: Pattern> MatchIndices<region r, P> implements FusedIterator {}
extend<region r, P: Pattern> RMatchIndices<region r, P> implements FusedIterator {}
extend<region r> SplitWhitespace<region r> implements FusedIterator {}
extend<region r> Lines<region r> implements FusedIterator {}
extend<region r> Bytes<region r> implements FusedIterator {}
extend<region r> TextUtf16<region r> implements FusedIterator {}

extend Text {
    pub const fn len(): usize { self.bytes.len() }
    pub const fn is_empty(): bool { self.bytes.len() == 0usize }
    pub fn is_ascii(): bool {
        var i = 0usize
        while i < self.bytes.len() {
            if self.bytes[i] > 0x7fu8 { return false }
            i += 1usize
        }
        true
    }
    pub const fn as_bytes(): read [u8] from self { read self.bytes }
    pub const fn as_ptr(): ptr<read u8> { self.bytes.as_ptr() }
    pub mut const fn as_mut_ptr(): ptr<mut u8> { self.bytes.as_mut_ptr() }
    pub const fn is_char_boundary(index: usize): bool {
        if index == 0usize || index == self.bytes.len() { return true }
        if index > self.bytes.len() { return false }
        (self.bytes[index] & 0xc0u8) != 0x80u8
    }
    pub fn floor_char_boundary(index: usize): usize {
        var boundary = if index > self.len() { self.len() } else { index }
        while !self.is_char_boundary(boundary) { boundary -= 1usize }
        boundary
    }
    pub fn ceil_char_boundary(index: usize): usize {
        var boundary = if index > self.len() { self.len() } else { index }
        while !self.is_char_boundary(boundary) { boundary += 1usize }
        boundary
    }
    pub const fn get(start: usize, end: usize): (read Text from self)? {
        if start > end || !self.is_char_boundary(start) || !self.is_char_boundary(end) {
            return none
        }
        match super.slice.subslice(read self.bytes, start, end) {
            present(part) => present(unsafe { from_utf8_unchecked(part) }),
            none => none
        }
    }
    pub mut fn get_mut(start: usize, end: usize): (mut Text from self)? {
        if start > end || end > self.len() ||
            !self.is_char_boundary(start) || !self.is_char_boundary(end) {
            return none
        }
        let (_, tail) = match take self.bytes.split_at_mut_checked(start) {
            present(parts) => parts,
            none => { return none }
        }
        let (middle, _) = match take tail.split_at_mut_checked(end - start) {
            present(parts) => parts,
            none => { return none }
        }
        match take from_utf8_mut(mut *middle) {
            success(value) => present(value),
            failure(_) => none
        }
    }
    // Safety: the range is in bounds and both endpoints are UTF-8 boundaries.
    pub unsafe fn get_unchecked(
        start: usize,
        end: usize
    ): read Text from self {
        unsafe {
            from_utf8_unchecked(
                super.slice.subslice_unchecked(read self.bytes, start, end)
            )
        }
    }
    // Safety: the range is in bounds and both endpoints are UTF-8 boundaries.
    pub mut unsafe fn get_unchecked_mut(
        start: usize,
        end: usize
    ): mut Text from self {
        match take self.get_mut(start, end) {
            present(value) => value,
            none => { super.panic.panic("unchecked text range precondition failed") }
        }
    }
    pub fn starts_with<P: Pattern>(take pattern: P): bool {
        var matcher = pattern
        match matcher.match_front(read self) { present(_) => true, none => false }
    }
    pub fn strip_prefix<P: Pattern>(take pattern: P): (read Text from self)? {
        var matcher = pattern
        match matcher.match_front(read self) {
            present(length) => self.get(length, self.len()),
            none => none
        }
    }
    pub fn strip_circumfix<P: Pattern, S: Pattern>(
        take prefix: P,
        take suffix: S
    ): (read Text from self)? {
        var front = prefix
        var back = suffix
        let start = match front.match_front(read self) {
            present(length) => length,
            none => { return none }
        }
        let end = match back.match_back(read self) {
            present(length) => length,
            none => { return none }
        }
        if start > self.len() || end > self.len() - start ||
            !self.is_char_boundary(start) || !self.is_char_boundary(self.len() - end) {
            return none
        }
        self.get(start, self.len() - end)
    }
    pub fn trim_start_matches<P: Pattern>(take pattern: P): read Text from self {
        var matcher = pattern
        matcher.trim_front(read self)
    }
    pub fn find_byte(byte: u8): usize? {
        var i = 0usize
        while i < self.bytes.len() {
            if self.bytes[i] == byte { return present(i) }
            i += 1usize
        }
        none
    }
    // Byte offset of the first occurrence of `pattern`; the empty pattern is at 0.
    pub fn find<P: Pattern>(take pattern: P): usize? {
        match find_pattern(read self, take pattern, false) {
            present(found) => present(found.0),
            none => none
        }
    }
    // Byte offset of the last occurrence of `pattern`; the empty pattern is at the end.
    pub fn rfind<P: Pattern>(take pattern: P): usize? {
        match find_pattern(read self, take pattern, true) {
            present(found) => present(found.0),
            none => none
        }
    }
    pub fn contains<P: Pattern>(take pattern: P): bool {
        match self.find(take pattern) { present(_) => true, none => false }
    }
    pub fn matches<P: Pattern>(take pattern: P): Matches<region self, P> {
        Matches(read self, pattern, 0usize, self.len(), false)
    }
    pub fn rmatches<P: Pattern>(take pattern: P): RMatches<region self, P> {
        RMatches(self.matches(take pattern))
    }
    pub fn match_indices<P: Pattern>(take pattern: P): MatchIndices<region self, P> {
        MatchIndices(self.matches(take pattern))
    }
    pub fn rmatch_indices<P: Pattern>(take pattern: P): RMatchIndices<region self, P> {
        RMatchIndices(self.matches(take pattern))
    }
    pub const fn eq_ignore_ascii_case(read other: Text): bool {
        if self.len() != other.len() { return false }
        var i = 0usize
        while i < self.len() {
            let left = self.bytes[i]
            let right = other.bytes[i]
            let lower_left = if left >= 0x41u8 && left <= 0x5au8 { left + 0x20u8 } else { left }
            let lower_right = if right >= 0x41u8 && right <= 0x5au8 { right + 0x20u8 } else { right }
            if lower_left != lower_right { return false }
            i += 1usize
        }
        true
    }
    pub fn ends_with<P: Pattern>(take pattern: P): bool {
        var matcher = pattern
        match matcher.match_back(read self) { present(_) => true, none => false }
    }
    pub fn strip_suffix<P: Pattern>(take pattern: P): (read Text from self)? {
        var matcher = pattern
        match matcher.match_back(read self) {
            present(length) => {
                if length > self.len() { return none }
                self.get(0usize, self.len() - length)
            },
            none => none
        }
    }
    pub fn trim_end_matches<P: Pattern>(take pattern: P): read Text from self {
        var matcher = pattern
        matcher.trim_back(read self, 0usize)
    }
    pub fn trim_matches<P: DoubleEndedPattern>(take pattern: P): read Text from self {
        var matcher = pattern
        let remaining = matcher.trim_front(read self)
        // The first rejected scalar has already been tested by this matcher.
        let keep = if remaining.is_empty() { 0usize } else { scalar_width(remaining.bytes, 0usize) }
        matcher.trim_back(remaining, keep)
    }
    pub fn trim_start(): read Text from self {
        var i = 0usize
        while i < self.bytes.len() {
            let width = scalar_width(self.bytes, i)
            if !scalar_at(self.bytes, i, width).is_whitespace() { break }
            i += width
        }
        match self.get(i, self.bytes.len()) { present(part) => part, none => read self }
    }
    pub fn trim_end(): read Text from self {
        var end = self.bytes.len()
        while end > 0usize {
            var start = end - 1usize
            while start > 0usize && !self.is_char_boundary(start) {
                start -= 1usize
            }
            let width = end - start
            if !scalar_at(self.bytes, start, width).is_whitespace() { break }
            end = start
        }
        match self.get(0usize, end) { present(part) => part, none => read self }
    }
    pub fn trim(): read Text from self {
        var i = 0usize
        while i < self.bytes.len() {
            let width = scalar_width(self.bytes, i)
            if !scalar_at(self.bytes, i, width).is_whitespace() { break }
            i += width
        }
        var end = self.bytes.len()
        while end > i {
            var start = end - 1usize
            while start > i && !self.is_char_boundary(start) {
                start -= 1usize
            }
            let width = end - start
            if !scalar_at(self.bytes, start, width).is_whitespace() { break }
            end = start
        }
        match self.get(i, end) { present(part) => part, none => read self }
    }
    pub mut fn make_ascii_lowercase(): Unit { self.bytes.make_ascii_lowercase() }
    pub mut fn make_ascii_uppercase(): Unit { self.bytes.make_ascii_uppercase() }
    pub const fn trim_ascii_start(): read Text from self {
        var start = 0usize
        while start < self.bytes.len() && is_ascii_whitespace(self.bytes[start]) {
            start += 1usize
        }
        match self.get(start, self.bytes.len()) { present(part) => part, none => read self }
    }
    pub const fn trim_ascii_end(): read Text from self {
        var end = self.bytes.len()
        while end > 0usize && is_ascii_whitespace(self.bytes[end - 1usize]) {
            end -= 1usize
        }
        match self.get(0usize, end) { present(part) => part, none => read self }
    }
    pub const fn trim_ascii(): read Text from self {
        var start = 0usize
        while start < self.bytes.len() && is_ascii_whitespace(self.bytes[start]) {
            start += 1usize
        }
        var end = self.bytes.len()
        while end > start && is_ascii_whitespace(self.bytes[end - 1usize]) {
            end -= 1usize
        }
        match self.get(start, end) { present(part) => part, none => read self }
    }
    // Splits at the first `separator` into the text before and after it.
    pub fn split_once(read separator: Text): (read Text from self, read Text from self)? {
        match self.find(read separator) {
            present(at) => {
                let end = at + separator.bytes.len()
                match self.get(0usize, at) {
                    present(head) => match self.get(end, self.bytes.len()) {
                        present(tail) => present((head, tail)),
                        none => none
                    },
                    none => none
                }
            },
            none => none
        }
    }
    // Splits at byte `mid`; panics unless `mid` is a scalar boundary within the text.
    pub fn split_at(mid: usize): (read Text from self, read Text from self) {
        match self.split_at_checked(mid) {
            present(parts) => parts,
            none => { super.panic.panic("failed to slice string") }
        }
    }
    pub const fn split_at_checked(mid: usize): (read Text from self, read Text from self)? {
        match self.get(0usize, mid) {
            present(head) => match self.get(mid, self.len()) {
                present(tail) => present((head, tail)),
                none => none
            },
            none => none
        }
    }
    pub mut const fn split_at_mut(mid: usize): (mut Text from self, mut Text from self) {
        match take self.split_at_mut_checked(mid) {
            present(parts) => parts,
            none => { super.panic.panic("failed to slice string") }
        }
    }
    pub mut const fn split_at_mut_checked(
        mid: usize
    ): (mut Text from self, mut Text from self)? {
        if mid > self.len() || !self.is_char_boundary(mid) { return none }
        let parts = match take self.bytes.split_at_mut_checked(mid) {
            present(value) => value,
            none => { return none }
        }
        let first = match take from_utf8_mut(mut *parts.0) {
            success(value) => value,
            failure(_) => { return none }
        }
        let second = match take from_utf8_mut(mut *parts.1) {
            success(value) => value,
            failure(_) => { return none }
        }
        present((first, second))
    }
    pub fn substr_range(read substring: Text): super.iter.Range<usize>? {
        let base = super.slice.data(self.as_bytes()).addr()
        let address = super.slice.data(substring.as_bytes()).addr()
        if address < base { return none }
        let start = address - base
        if start > self.len() || substring.len() > self.len() - start { return none }
        present(super.iter.Range(start, start + substring.len()))
    }
    pub fn rsplit_once(read separator: Text): (read Text from self, read Text from self)? {
        match self.rfind(read separator) {
            present(at) => {
                let end = at + separator.len()
                match self.get(0usize, at) {
                    present(head) => match self.get(end, self.len()) {
                        present(tail) => present((head, tail)),
                        none => none
                    },
                    none => none
                }
            },
            none => none
        }
    }
    pub fn split<P: Pattern>(take separator: P): Split<region self, P> {
        Split(read self, separator, false, true, true)
    }
    pub fn rsplit<P: Pattern>(take separator: P): RSplit<region self, P> {
        RSplit(self.split(take separator))
    }
    pub fn splitn(count: usize, read separator: Text from self): SplitN<region self> {
        SplitN(self.split(read separator), count)
    }
    pub fn rsplitn(count: usize, read separator: Text from self): RSplitN<region self> {
        RSplitN(self.split(read separator), count)
    }
    pub fn split_terminator<P: Pattern>(take pattern: P): SplitTerminator<region self, P> {
        SplitTerminator(TerminatorSplit(self.split(take pattern), true))
    }
    pub fn rsplit_terminator<P: Pattern>(take pattern: P): RSplitTerminator<region self, P> {
        RSplitTerminator(TerminatorSplit(self.split(take pattern), true))
    }
    pub fn split_inclusive(read separator: Text from self): SplitInclusive<region self> {
        SplitInclusive(read self, read separator, false, true)
    }
    pub fn split_whitespace(): SplitWhitespace<region self> {
        SplitWhitespace(read self, false)
    }
    pub fn split_ascii_whitespace(): SplitWhitespace<region self> {
        SplitWhitespace(read self, true)
    }
    pub fn lines(): Lines<region self> { Lines(read self, 0usize, self.len(), "\n") }
    pub fn chars(): Chars<region self> {
        Chars(read self.bytes, 0usize, self.bytes.len())
    }
    pub fn char_indices(): CharIndices<region self> {
        CharIndices(read self.bytes, 0usize, self.bytes.len())
    }
    pub fn encode_utf16(): TextUtf16<region self> {
        TextUtf16(self.chars(), 0u16, false, 0u16, false)
    }
    pub fn escape_debug(): TextEscape<region self> {
        TextEscape(self.chars(), '\0'.escape_debug(), false, false, true, true)
    }
    pub fn escape_default(): TextEscape<region self> {
        TextEscape(self.chars(), '\0'.escape_default(), false, false, false, true)
    }
    pub fn escape_unicode(): TextEscape<region self> {
        TextEscape(self.chars(), '\0'.escape_unicode(), false, true, false, true)
    }
    pub fn lowercase_chars(): LowercaseChars<region self> {
        LowercaseChars(read self, self.char_indices(), '\0'.to_lowercase(), false, false)
    }
    pub fn uppercase_chars(): UppercaseChars<region self> {
        UppercaseChars(self.char_indices(), '\0'.to_uppercase(), false)
    }
    pub fn bytes(): Bytes<region self> { Bytes(read self.bytes, 0usize, self.bytes.len()) }
}

extend Text implements PartialEq {
    fn eq(read other: Text): bool {
        if self.bytes.len() != other.bytes.len() { return false }
        var i = 0usize
        while i < self.bytes.len() {
            if self.bytes[i] != other.bytes[i] { return false }
            i += 1usize
        }
        true
    }
}

// Safety: safe projections validate UTF-8 boundaries; unchecked calls require them from the caller.
unsafe extend<R: super.slice.SliceRange> R implements super.slice.SliceIndex<Text> {
    type Output = Text
    fn get(read slice: Text): (read Text from slice)? {
        match take self.slice_bounds(slice.len()) {
            present((start, end)) => slice.get(start, end),
            none => none
        }
    }
    fn get_mut(mut slice: Text): (mut Text from slice)? {
        match take self.slice_bounds(slice.len()) {
            present((start, end)) => slice.get_mut(start, end),
            none => none
        }
    }
    unsafe fn get_unchecked(slice: ptr<read Text>): ptr<read Text> {
        let bytes = unsafe { core.mem.transmute<ptr<read [u8]>>(slice) }
        let part = unsafe { R.(super.slice.SliceIndex<[u8]>).get_unchecked(read self, bytes) }
        unsafe { core.mem.transmute<ptr<read Text>>(part) }
    }
    unsafe fn get_unchecked_mut(slice: ptr<mut Text>): ptr<mut Text> {
        let bytes = unsafe { core.mem.transmute<ptr<mut [u8]>>(slice) }
        let part = unsafe { R.(super.slice.SliceIndex<[u8]>).get_unchecked_mut(read self, bytes) }
        unsafe { core.mem.transmute<ptr<mut Text>>(part) }
    }
}

extend<R: super.slice.SliceRange> Text implements super.ops.Index<R> {
    type Output = Text
    fn index(read index: R): read Text from self {
        R.(super.slice.SliceIndex<Text>).index(read index, read self)
    }
}
extend<R: super.slice.SliceRange> Text implements super.ops.IndexMut<R> {
    type Output = Text
    mut fn index_mut(read index: R): mut Text from self {
        R.(super.slice.SliceIndex<Text>).index_mut(read index, mut self)
    }
}

extend Text implements super.ops.IndexRange {
    type Output = Text
    fn index_range(start: usize, end: RangeEnd): read Text from self {
        let stop = match end {
            RangeEnd.Unbounded => self.bytes.len(),
            RangeEnd.Exclusive(value) => value,
            RangeEnd.Inclusive(value) => {
                if value >= self.bytes.len() {
                    super.panic.panic("text slice is out of bounds or not on a character boundary")
                }
                value + 1usize
            }
        }
        match self.get(start, stop) {
            present(part) => part,
            none => super.panic.panic("text slice is out of bounds or not on a character boundary")
        }
    }
}

extend Text implements super.ops.IndexRangeMut {
    type Output = Text
    mut fn index_range_mut(start: usize, end: RangeEnd): mut Text from self {
        let length = Text.(super.ops.IndexRange).index_range(read self, start, end).len()
        self.get_mut(start, start + length).or_panic()
    }
}

extend Text implements Eq {}
extend Text implements PartialOrd {
    fn partial_cmp(read other: Text): Ordering? { present(self.cmp(other)) }
}
// UTF-8 byte order equals scalar value order.
extend Text implements Ord {
    fn cmp(read other: Text): Ordering {
        var i = 0usize
        while i < self.bytes.len() && i < other.bytes.len() {
            if self.bytes[i] != other.bytes[i] {
                return if self.bytes[i] < other.bytes[i] { Ordering.Less } else { Ordering.Greater }
            }
            i += 1usize
        }
        self.bytes.len().cmp(other.bytes.len())
    }
}

extend Text implements AsRef<[u8]> {
    fn as_ref(): read [u8] from self { self.as_bytes() }
}
extend Text implements AsRef<Text> {
    fn as_ref(): read Text from self { read self }
}
extend Text implements AsMut<Text> {
    mut fn as_mut(): mut Text from self { mut self }
}

extend<region r> Lines<region r> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("Lines")
        try debug.field("rest", self.text.get(self.front, self.back).or_panic())
        try debug.field("newline", self.newline)
        try debug.finish()
    }
}

extend<region r> TextUtf16<region r> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("TextUtf16")
        try debug.field("chars", self.chars)
        try debug.field("front_pending", self.front_pending)
        try debug.field("front_pending_ready", self.front_pending_ready)
        try debug.field("back_pending", self.back_pending)
        try debug.field("back_pending_ready", self.back_pending_ready)
        try debug.finish()
    }
}

extend<region r> LowercaseChars<region r> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("LowercaseChars")
        try debug.field("text", self.text)
        try debug.field("source", self.source)
        try debug.field("pending", self.pending)
        try debug.field("pending_ready", self.pending_ready)
        try debug.field("preceding_cased", self.preceding_cased)
        try debug.finish()
    }
}

extend<region r> UppercaseChars<region r> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("UppercaseChars")
        try debug.field("source", self.source)
        try debug.field("pending", self.pending)
        try debug.field("pending_ready", self.pending_ready)
        try debug.finish()
    }
}

extend<region r> LowercaseChars<region r> implements Display {
    fn fmt(mut f: Formatter): Unit throws Error {
        if self.pending_ready {
            try super.char.CaseMapping.(Display).fmt(self.pending, mut f)
        }
        var source = self.source.clone()
        var preceding_cased = self.preceding_cased
        while true {
            match source.next() {
                present(item) => {
                    let c = item.1
                    var mapping = c.to_lowercase()
                    if c == '\u{03a3}' && preceding_cased &&
                        !has_cased_after(self.text, item.0) {
                        mapping = '\u{03c2}'.to_lowercase()
                    }
                    try super.char.CaseMapping.(Display).fmt(mapping, mut f)
                    if !c.is_case_ignorable() { preceding_cased = c.is_cased() }
                },
                none => { break }
            }
        }
    }
}

extend<region r> UppercaseChars<region r> implements Display {
    fn fmt(mut f: Formatter): Unit throws Error {
        if self.pending_ready {
            try super.char.CaseMapping.(Display).fmt(self.pending, mut f)
        }
        var source = self.source.clone()
        while true {
            match source.next() {
                present(item) => {
                    try super.char.CaseMapping.(Display).fmt(item.1.to_uppercase(), mut f)
                },
                none => { break }
            }
        }
    }
}
