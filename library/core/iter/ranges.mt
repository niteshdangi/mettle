import super.{BidirectionalIterator, Bound, ExactSizeIterator, FusedIterator, Iterator}
import super.{OwnedIterable, Range, RangeBounds, RangeFrom, RangeFull, RangeInclusive}
import super.{RangeTo, RangeToInclusive, range, range_from, range_full, range_inclusive}
import super.{debug_four, debug_one, debug_three, debug_two}
import core.cmp.{Eq, Ord, PartialEq, PartialOrd}
import core.clone.Clone
import core.default.Default
import core.fmt.{Debug, Error, Formatter}
import core.hash.{Hash, Hasher}

extend<T> Bound<T> {
    pub fn as_ref(): Bound<read T from self> {
        match self {
            Bound.Included(value) => Bound.Included(read value),
            Bound.Excluded(value) => Bound.Excluded(read value),
            Bound.Unbounded => Bound.Unbounded
        }
    }
    pub take fn map<U, F: take fn(take T): U>(take f: F): Bound<U> {
        match take self {
            Bound.Included(value) => Bound.Included(f(take value)),
            Bound.Excluded(value) => Bound.Excluded(f(take value)),
            Bound.Unbounded => Bound.Unbounded
        }
    }
}
extend<region r, T: Clone> Bound<read T from r> {
    pub take fn cloned(): Bound<T> {
        match take self {
            Bound.Included(value) => Bound.Included(T.(Clone).clone(value)),
            Bound.Excluded(value) => Bound.Excluded(T.(Clone).clone(value)),
            Bound.Unbounded => Bound.Unbounded
        }
    }
}
extend<T: Clone> Bound<T> implements Clone {
    fn clone(): Bound<T> {
        match self {
            Bound.Included(value) => Bound.Included(value.clone()),
            Bound.Excluded(value) => Bound.Excluded(value.clone()),
            Bound.Unbounded => Bound.Unbounded
        }
    }
}
extend<T: PartialEq> Bound<T> implements PartialEq {
    fn eq(read other: Bound<T>): bool {
        match self {
            Bound.Included(value) => match other {
                Bound.Included(other_value) => value == other_value,
                _ => false
            },
            Bound.Excluded(value) => match other {
                Bound.Excluded(other_value) => value == other_value,
                _ => false
            },
            Bound.Unbounded => match other {
                Bound.Unbounded => true,
                _ => false
            }
        }
    }
}
extend<T: Eq> Bound<T> implements Eq {}

extend<T> Range<T> implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { Bound.Included(read self.start) }
    fn end_bound(): Bound<read T from self> { Bound.Excluded(read self.end) }
}
extend<T> RangeInclusive<T> implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> {
        if self.done { Bound.Excluded(read self.end) } else { Bound.Included(read self.start) }
    }
    fn end_bound(): Bound<read T from self> {
        if self.done { Bound.Excluded(read self.end) } else { Bound.Included(read self.end) }
    }
}
extend<T> RangeFrom<T> implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { Bound.Included(read self.start) }
    fn end_bound(): Bound<read T from self> { Bound.Unbounded }
}
extend<T> RangeTo<T> implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { Bound.Unbounded }
    fn end_bound(): Bound<read T from self> { Bound.Excluded(read self.end) }
}
extend<T> RangeToInclusive<T> implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { Bound.Unbounded }
    fn end_bound(): Bound<read T from self> { Bound.Included(read self.end) }
}
extend<T: unsized> RangeFull implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { Bound.Unbounded }
    fn end_bound(): Bound<read T from self> { Bound.Unbounded }
}
extend<T> (Bound<T>, Bound<T>) implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { self.0.as_ref() }
    fn end_bound(): Bound<read T from self> { self.1.as_ref() }
}

extend<region r, T: unsized> Range<read T from r> implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { Bound.Included(self.start) }
    fn end_bound(): Bound<read T from self> { Bound.Excluded(self.end) }
}
extend<region r, T: unsized> RangeInclusive<read T from r> implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> {
        if self.done { Bound.Excluded(self.end) } else { Bound.Included(self.start) }
    }
    fn end_bound(): Bound<read T from self> {
        if self.done { Bound.Excluded(self.end) } else { Bound.Included(self.end) }
    }
}
extend<region r, T: unsized> RangeFrom<read T from r> implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { Bound.Included(self.start) }
    fn end_bound(): Bound<read T from self> { Bound.Unbounded }
}
extend<region r, T: unsized> RangeTo<read T from r> implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { Bound.Unbounded }
    fn end_bound(): Bound<read T from self> { Bound.Excluded(self.end) }
}
extend<region r, T: unsized> RangeToInclusive<read T from r> implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { Bound.Unbounded }
    fn end_bound(): Bound<read T from self> { Bound.Included(self.end) }
}

extend<T> core.range.Range<T> implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { Bound.Included(read self.start) }
    fn end_bound(): Bound<read T from self> { Bound.Excluded(read self.end) }
}
extend<T> core.range.RangeFrom<T> implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { Bound.Included(read self.start) }
    fn end_bound(): Bound<read T from self> { Bound.Unbounded }
}
extend<T> core.range.RangeInclusive<T> implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { Bound.Included(read self.start) }
    fn end_bound(): Bound<read T from self> { Bound.Included(read self.last) }
}
extend<T> core.range.RangeTo<T> implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { Bound.Unbounded }
    fn end_bound(): Bound<read T from self> { Bound.Excluded(read self.end) }
}
extend<T> core.range.RangeToInclusive<T> implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { Bound.Unbounded }
    fn end_bound(): Bound<read T from self> { Bound.Included(read self.last) }
}
extend<T: unsized> core.range.RangeFull implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { Bound.Unbounded }
    fn end_bound(): Bound<read T from self> { Bound.Unbounded }
}

extend<region r, T: unsized> core.range.Range<read T from r> implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { Bound.Included(self.start) }
    fn end_bound(): Bound<read T from self> { Bound.Excluded(self.end) }
}
extend<region r, T: unsized> core.range.RangeFrom<read T from r> implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { Bound.Included(self.start) }
    fn end_bound(): Bound<read T from self> { Bound.Unbounded }
}
extend<region r, T: unsized> core.range.RangeInclusive<read T from r> implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { Bound.Included(self.start) }
    fn end_bound(): Bound<read T from self> { Bound.Included(self.last) }
}
extend<region r, T: unsized> core.range.RangeTo<read T from r> implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { Bound.Unbounded }
    fn end_bound(): Bound<read T from self> { Bound.Excluded(self.end) }
}
extend<region r, T: unsized> core.range.RangeToInclusive<read T from r> implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { Bound.Unbounded }
    fn end_bound(): Bound<read T from self> { Bound.Included(self.last) }
}

extend<T> core.range.Range<T> implements core.convert.From<Range<T>> {
    static fn from(take value: Range<T>): core.range.Range<T> {
        core.range.Range(value.start, value.end)
    }
}
extend<T> core.range.RangeFrom<T> implements core.convert.From<RangeFrom<T>> {
    static fn from(take value: RangeFrom<T>): core.range.RangeFrom<T> {
        core.range.RangeFrom(value.start)
    }
}
extend<T> core.range.RangeInclusive<T> implements core.convert.From<RangeInclusive<T>> {
    static fn from(take value: RangeInclusive<T>): core.range.RangeInclusive<T> {
        core.range.RangeInclusive(value.start, value.end)
    }
}
extend<T> core.range.RangeToInclusive<T> implements core.convert.From<RangeToInclusive<T>> {
    static fn from(take value: RangeToInclusive<T>): core.range.RangeToInclusive<T> {
        core.range.RangeToInclusive(value.end)
    }
}

extend<region r, T: unsized> (Bound<read T from r>, Bound<read T from r>) implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> {
        match self.0 {
            Bound.Included(value) => Bound.Included(value),
            Bound.Excluded(value) => Bound.Excluded(value),
            Bound.Unbounded => Bound.Unbounded
        }
    }
    fn end_bound(): Bound<read T from self> {
        match self.1 {
            Bound.Included(value) => Bound.Included(value),
            Bound.Excluded(value) => Bound.Excluded(value),
            Bound.Unbounded => Bound.Unbounded
        }
    }
}

interface Step: Sized + Copy + Ord {
    fn successor(): Self?;
    fn predecessor(): Self?;
    fn steps_between(read other: Self): (usize, usize?) { (0usize, none) }
    fn unbounded_successor(): Self {
        match self.successor() {
            present(value) => value,
            none => core.panic.panic("unbounded scalar range overflow")
        }
    }
}
extend<T: Clone> RangeFrom<T> implements Clone {
    fn clone(): RangeFrom<T> { RangeFrom(self.start.clone(), self.done) }
}
extend<T: PartialEq> RangeFrom<T> implements PartialEq {
    fn eq(read other: RangeFrom<T>): bool { self.start == other.start }
}
extend<T: Eq> RangeFrom<T> implements Eq {}
extend<T: Step> RangeFrom<T> implements Iterator {
    type Item = T
    mut fn next(): T? {
        if self.done { return none }
        let value = self.start
        self.start = value.unbounded_successor()
        present(value)
    }
}
extend<T: Clone> Range<T> implements Clone {
    fn clone(): Range<T> { Range(self.start.clone(), self.end.clone()) }
}
extend<T: PartialEq> Range<T> implements PartialEq {
    fn eq(read other: Range<T>): bool { self.start == other.start && self.end == other.end }
}
extend<T: Eq> Range<T> implements Eq {}
extend<T: Default> Range<T> implements Default {
    static fn default(): Range<T> { Range(T.(Default).default(), T.(Default).default()) }
}
extend<T: PartialOrd> Range<T> {
    pub fn is_empty(): bool { !(self.start < self.end) }
}
extend<T: Step> Range<T> implements Iterator {
    type Item = T
    fn size_hint(): (usize, usize?) {
        if self.start >= self.end { return (0usize, present(0usize)) }
        self.start.steps_between(read self.end)
    }
    mut fn next(): T? {
        if self.start < self.end {
            let value = self.start
            match value.successor() {
                present(next) => { self.start = next },
                none => { self.start = self.end }
            }
            return present(value)
        }
        none
    }
}
extend<T: Step> Range<T> implements BidirectionalIterator {
    mut fn next_back(): T? {
        if self.start < self.end {
            match self.end.predecessor() {
                present(previous) => { self.end = previous },
                none => { self.start = self.end }
            }
            return present(self.end)
        }
        none
    }
}
extend<T: Clone> RangeTo<T> implements Clone {
    fn clone(): RangeTo<T> { RangeTo(self.end.clone()) }
}
extend<T: PartialEq> RangeTo<T> implements PartialEq {
    fn eq(read other: RangeTo<T>): bool { self.end == other.end }
}
extend<T: Eq> RangeTo<T> implements Eq {}
extend RangeFull implements Clone { fn clone(): RangeFull { self } }
extend RangeFull implements PartialEq { fn eq(read other: RangeFull): bool { true } }
extend RangeFull implements Eq {}
extend RangeFull implements Default {
    static fn default(): RangeFull { range_full() }
}
extend<T: Clone> RangeToInclusive<T> implements Clone {
    fn clone(): RangeToInclusive<T> { RangeToInclusive(self.end.clone()) }
}
extend<T: PartialEq> RangeToInclusive<T> implements PartialEq {
    fn eq(read other: RangeToInclusive<T>): bool { self.end == other.end }
}
extend<T: Eq> RangeToInclusive<T> implements Eq {}
// Safety: both ordinary and exhausted intervals check successor overflow and slice extent.
unsafe extend RangeInclusive<usize> implements core.slice.SliceRange {
    fn slice_bounds(len: usize): (usize, usize)? {
        if !self.done { return core.slice.index_bounds(read self, len) }
        match self.end.checked_add(1usize) {
            present(end) => if end <= len { present((end, end)) } else { none },
            none => none
        }
    }
}
extend<T: Clone> RangeInclusive<T> implements Clone {
    fn clone(): RangeInclusive<T> { RangeInclusive(self.start.clone(), self.end.clone(), self.done) }
}
extend<T: PartialEq> RangeInclusive<T> implements PartialEq {
    fn eq(read other: RangeInclusive<T>): bool {
        self.start == other.start && self.end == other.end && self.done == other.done
    }
}
extend<T: Eq> RangeInclusive<T> implements Eq {}
extend<T: PartialOrd> RangeInclusive<T> {
    pub static fn new(take start: T, take end: T): RangeInclusive<T> { RangeInclusive(start, end, false) }
    pub fn is_empty(): bool { self.done || !(self.start <= self.end) }
    pub take fn into_inner(): (T, T) { (self.start, self.end) }
}
extend<T: Step> RangeInclusive<T> implements Iterator {
    type Item = T
    fn size_hint(): (usize, usize?) {
        if self.done || self.start > self.end { return (0usize, present(0usize)) }
        let bounds = self.start.steps_between(read self.end)
        let upper = match bounds.1 {
            present(count) => count.checked_add(1usize),
            none => none
        }
        (bounds.0.saturating_add(1usize), upper)
    }
    mut fn next(): T? {
        if self.done || self.start > self.end { return none }
        let value = self.start
        if value == self.end {
            self.done = true
        } else {
            match value.successor() {
                present(next) => { self.start = next },
                none => { self.done = true }
            }
        }
        present(value)
    }
}
extend<T: Step> RangeInclusive<T> implements BidirectionalIterator {
    mut fn next_back(): T? {
        if self.done || self.start > self.end { return none }
        let value = self.end
        if value == self.start {
            self.done = true
        } else {
            match value.predecessor() {
                present(previous) => { self.end = previous },
                none => { self.done = true }
            }
        }
        present(value)
    }
}

extend<T: Step> core.range.Range<T> {
    pub fn iter(): Range<T> { range(self.start, self.end) }
}
extend<T: Step> core.range.RangeFrom<T> {
    pub fn iter(): RangeFrom<T> { range_from(self.start) }
}
extend<T: Step> core.range.RangeInclusive<T> {
    pub fn iter(): RangeInclusive<T> { range_inclusive(self.start, self.last) }
}
extend<T: Step> core.range.Range<T> implements OwnedIterable {
    type Item = T
    type IntoIter = Range<T>
    fn into_iter(receiver take self: Self): Range<T> { range(self.start, self.end) }
}
extend<T: Step> core.range.RangeFrom<T> implements OwnedIterable {
    type Item = T
    type IntoIter = RangeFrom<T>
    fn into_iter(receiver take self: Self): RangeFrom<T> { range_from(self.start) }
}
extend<T: Step> core.range.RangeInclusive<T> implements OwnedIterable {
    type Item = T
    type IntoIter = RangeInclusive<T>
    fn into_iter(receiver take self: Self): RangeInclusive<T> { range_inclusive(self.start, self.last) }
}
extend<T: PartialOrd> core.range.Range<T> {
    pub fn is_empty(): bool { !(self.start < self.end) }
}
extend<T: PartialOrd> core.range.RangeInclusive<T> {
    pub fn is_empty(): bool { !(self.start <= self.last) }
}
extend<T: Default> core.range.Range<T> implements Default {
    static fn default(): core.range.Range<T> {
        core.range.Range(T.(Default).default(), T.(Default).default())
    }
}



































extend Range<i8> implements ExactSizeIterator {}
extend Range<i16> implements ExactSizeIterator {}
extend Range<i32> implements ExactSizeIterator {}
extend Range<isize> implements ExactSizeIterator {}
extend Range<u8> implements ExactSizeIterator {}
extend Range<u16> implements ExactSizeIterator {}
extend Range<u32> implements ExactSizeIterator {}
extend Range<usize> implements ExactSizeIterator {}
extend<T: Step> Range<T> implements FusedIterator {}
extend RangeInclusive<i8> implements ExactSizeIterator {}
extend RangeInclusive<i16> implements ExactSizeIterator {}
extend RangeInclusive<u8> implements ExactSizeIterator {}
extend RangeInclusive<u16> implements ExactSizeIterator {}
extend<T: Step> RangeInclusive<T> implements FusedIterator {}
extend<T: Step> RangeFrom<T> implements FusedIterator {}

fn integer_steps_between(start: u128, end: u128, reversed: bool): (usize, usize?) {
    if reversed { return (0usize, present(0usize)) }
    let distance = end.wrapping_sub(start)
    if distance > (usize.MAX as u128) { return (usize.MAX, none) }
    let exact = distance as usize
    (exact, present(exact))
}

extend i8 implements Step {
    fn unbounded_successor(): i8 { self + 1i8 }
    fn successor(): i8? { self.checked_add(1i8) }
    fn predecessor(): i8? { self.checked_sub(1i8) }
    fn steps_between(read other: i8): (usize, usize?) {
        integer_steps_between(self as u128, other as u128, self > other)
    }
}

extend i16 implements Step {
    fn unbounded_successor(): i16 { self + 1i16 }
    fn successor(): i16? { self.checked_add(1i16) }
    fn predecessor(): i16? { self.checked_sub(1i16) }
    fn steps_between(read other: i16): (usize, usize?) {
        integer_steps_between(self as u128, other as u128, self > other)
    }
}

extend i32 implements Step {
    fn unbounded_successor(): i32 { self + 1i32 }
    fn successor(): i32? { self.checked_add(1i32) }
    fn predecessor(): i32? { self.checked_sub(1i32) }
    fn steps_between(read other: i32): (usize, usize?) {
        integer_steps_between(self as u128, other as u128, self > other)
    }
}

extend i64 implements Step {
    fn unbounded_successor(): i64 { self + 1i64 }
    fn successor(): i64? { self.checked_add(1i64) }
    fn predecessor(): i64? { self.checked_sub(1i64) }
    fn steps_between(read other: i64): (usize, usize?) {
        integer_steps_between(self as u128, other as u128, self > other)
    }
}

extend i128 implements Step {
    fn unbounded_successor(): i128 { self + 1i128 }
    fn successor(): i128? { self.checked_add(1i128) }
    fn predecessor(): i128? { self.checked_sub(1i128) }
    fn steps_between(read other: i128): (usize, usize?) {
        integer_steps_between(self as u128, other as u128, self > other)
    }
}

extend isize implements Step {
    fn unbounded_successor(): isize { self + 1isize }
    fn successor(): isize? { self.checked_add(1isize) }
    fn predecessor(): isize? { self.checked_sub(1isize) }
    fn steps_between(read other: isize): (usize, usize?) {
        integer_steps_between(self as u128, other as u128, self > other)
    }
}

extend u8 implements Step {
    fn unbounded_successor(): u8 { self + 1u8 }
    fn successor(): u8? { self.checked_add(1u8) }
    fn predecessor(): u8? { self.checked_sub(1u8) }
    fn steps_between(read other: u8): (usize, usize?) {
        integer_steps_between(self as u128, other as u128, self > other)
    }
}

extend u16 implements Step {
    fn unbounded_successor(): u16 { self + 1u16 }
    fn successor(): u16? { self.checked_add(1u16) }
    fn predecessor(): u16? { self.checked_sub(1u16) }
    fn steps_between(read other: u16): (usize, usize?) {
        integer_steps_between(self as u128, other as u128, self > other)
    }
}

extend u32 implements Step {
    fn unbounded_successor(): u32 { self + 1u32 }
    fn successor(): u32? { self.checked_add(1u32) }
    fn predecessor(): u32? { self.checked_sub(1u32) }
    fn steps_between(read other: u32): (usize, usize?) {
        integer_steps_between(self as u128, other as u128, self > other)
    }
}

extend u64 implements Step {
    fn unbounded_successor(): u64 { self + 1u64 }
    fn successor(): u64? { self.checked_add(1u64) }
    fn predecessor(): u64? { self.checked_sub(1u64) }
    fn steps_between(read other: u64): (usize, usize?) {
        integer_steps_between(self as u128, other as u128, self > other)
    }
}

extend u128 implements Step {
    fn unbounded_successor(): u128 { self + 1u128 }
    fn successor(): u128? { self.checked_add(1u128) }
    fn predecessor(): u128? { self.checked_sub(1u128) }
    fn steps_between(read other: u128): (usize, usize?) {
        integer_steps_between(self, other, self > other)
    }
}

extend usize implements Step {
    fn unbounded_successor(): usize { self + 1usize }
    fn successor(): usize? { self.checked_add(1usize) }
    fn predecessor(): usize? { self.checked_sub(1usize) }
    fn steps_between(read other: usize): (usize, usize?) {
        integer_steps_between(self as u128, other as u128, self > other)
    }
}

extend char implements Step {
    fn steps_between(read other: char): (usize, usize?) {
        if self > other { return (0usize, present(0usize)) }
        let start = self as u32
        let end = other as u32
        let gap = if start <= 0xd7ffu32 && end >= 0xe000u32 { 0x800u32 } else { 0u32 }
        let count = (end - start - gap) as usize
        (count, present(count))
    }
    fn successor(): char? {
        let value = self as u32
        let next = if value == 0xd7ffu32 { 0xe000u32 } else { value + 1u32 }
        core.char.from_u32(next)
    }
    fn predecessor(): char? {
        let value = self as u32
        if value == 0u32 { return none }
        let previous = if value == 0xe000u32 { 0xd7ffu32 } else { value - 1u32 }
        core.char.from_u32(previous)
    }
}



































































extend<T: Hash> Range<T> implements Hash {
    fn hash<H: Hasher>(mut state: H): Unit {
        self.start.hash(mut state)
        self.end.hash(mut state)
    }
}
extend<T: Hash> Bound<T> implements Hash {
    fn hash<H: Hasher>(mut state: H): Unit {
        match self {
            Bound.Included(value) => {
                state.write_u8(0u8)
                value.hash(mut state)
            },
            Bound.Excluded(value) => {
                state.write_u8(1u8)
                value.hash(mut state)
            },
            Bound.Unbounded => state.write_u8(2u8)
        }
    }
}
extend<T: Hash> RangeFrom<T> implements Hash {
    fn hash<H: Hasher>(mut state: H): Unit { self.start.hash(mut state) }
}
extend<T: Hash> RangeTo<T> implements Hash {
    fn hash<H: Hasher>(mut state: H): Unit { self.end.hash(mut state) }
}
extend RangeFull implements Hash {
    fn hash<H: Hasher>(mut state: H): Unit {}
}
extend<T: Debug> Range<T> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_two(mut f, "Range", "start", read self.start, "end", read self.end)
    }
}
extend<T: Hash> RangeInclusive<T> implements Hash {
    fn hash<H: Hasher>(mut state: H): Unit {
        self.start.hash(mut state)
        self.end.hash(mut state)
        self.done.hash(mut state)
    }
}
extend<T: Hash> RangeToInclusive<T> implements Hash {
    fn hash<H: Hasher>(mut state: H): Unit { self.end.hash(mut state) }
}
extend<T: Debug> RangeInclusive<T> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_three(mut f, "RangeInclusive", "start", read self.start, "end", read self.end, "done", read self.done)
    }
}
extend<T: Debug> Bound<T> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        match self {
            Bound.Included(value) => {
                var tuple = try f.debug_tuple("Included")
                try tuple.field(read value)
                try tuple.finish()
            },
            Bound.Excluded(value) => {
                var tuple = try f.debug_tuple("Excluded")
                try tuple.field(read value)
                try tuple.finish()
            },
            Bound.Unbounded => { try f.write_str("Unbounded") }
        }
    }
}
extend<T: Debug> RangeFrom<T> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_two(mut f, "RangeFrom", "start", read self.start, "done", read self.done)
    }
}
extend<T: Debug> RangeTo<T> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_one(mut f, "RangeTo", "end", read self.end)
    }
}
extend RangeFull implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error { try f.write_str("RangeFull") }
}
extend<T: Debug> RangeToInclusive<T> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_one(mut f, "RangeToInclusive", "end", read self.end)
    }
}
