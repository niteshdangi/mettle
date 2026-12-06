// Iteration. The compiler recognizes `Iterator`, `OwnedIterable`, `Iterable`
// and `MutableIterable` by canonical path for `for` loops. Adapters are lazy: they
// pull from the wrapped iterator only when `next` is called, and consuming
// methods stop at the first decisive item.
import super.cmp.Ord
import super.cmp.PartialEq
import super.cmp.PartialOrd
import super.option
import super.cmp.Ordering
import super.clone.Clone
import super.default.Default
import super.fmt.{Debug, Error, Formatter}

module adapters
module ranges

fn debug_one<T: Debug + unsized>(
    mut f: Formatter,
    read name: core.text.Text,
    read field_name: core.text.Text,
    read value: T
): Unit throws Error {
    var debug = try f.debug_struct(name)
    try debug.field(field_name, value)
    try debug.finish()
}
fn debug_two<A: Debug + unsized, B: Debug + unsized>(
    mut f: Formatter,
    read name: core.text.Text,
    read first_name: core.text.Text,
    read first: A,
    read second_name: core.text.Text,
    read second: B
): Unit throws Error {
    var debug = try f.debug_struct(name)
    try debug.field(first_name, first)
    try debug.field(second_name, second)
    try debug.finish()
}
fn debug_three<A: Debug + unsized, B: Debug + unsized, C: Debug + unsized>(
    mut f: Formatter,
    read name: core.text.Text,
    read first_name: core.text.Text,
    read first: A,
    read second_name: core.text.Text,
    read second: B,
    read third_name: core.text.Text,
    read third: C
): Unit throws Error {
    var debug = try f.debug_struct(name)
    try debug.field(first_name, first)
    try debug.field(second_name, second)
    try debug.field(third_name, third)
    try debug.finish()
}
fn debug_four<A: Debug + unsized, B: Debug + unsized, C: Debug + unsized, D: Debug + unsized>(
    mut f: Formatter,
    read name: core.text.Text,
    read first_name: core.text.Text,
    read first: A,
    read second_name: core.text.Text,
    read second: B,
    read third_name: core.text.Text,
    read third: C,
    read fourth_name: core.text.Text,
    read fourth: D
): Unit throws Error {
    var debug = try f.debug_struct(name)
    try debug.field(first_name, first)
    try debug.field(second_name, second)
    try debug.field(third_name, third)
    try debug.field(fourth_name, fourth)
    try debug.finish()
}

pub interface Iterator: Sized {
    type Item;
    mut fn next(): Self.Item?;

    // Bounds on the remaining length: `(lower, upper)`; `upper` is none when unknown.
    fn size_hint(): (usize, usize?) { (0usize, none) }
    fn by_ref<region r>(receiver mut self: Self from r): mut Self from r { mut self }

    take fn count(): usize {
        var source = self
        var total = 0usize
        while true {
            match take source.next() { present(item) => { total += 1usize }, none => { break } }
        }
        total
    }
    take fn last(): Self.Item? {
        var remaining = self
        var result: Self.Item? = none
        while true {
            match take remaining.next() { present(item) => { result = present(item) }, none => { break } }
        }
        result
    }
    // Consumes `n` items first; the item after them is returned.
    mut fn nth(n: usize): Self.Item? {
        var skipped = 0usize
        while skipped < n {
            match take self.next() { present(item) => { skipped += 1usize }, none => { return none } }
        }
        self.next()
    }
    take fn fold<B, F: mut fn(take B, take Self.Item): B>(take start: B, take f: F): B {
        var source = self
        var callable = f
        var accumulator = start
        while true {
            match take source.next() {
                present(item) => { accumulator = callable(take accumulator, take item) },
                none => { break }
            }
        }
        accumulator
    }
    take fn sum<S: Sum<Self.Item>>(): S {
        var source = self
        var total = S.(Sum<Self.Item>).zero()
        while true {
            match take source.next() {
                present(item) => { total = total.plus(take item) },
                none => { break }
            }
        }
        total
    }
    take fn product<P: Product<Self.Item>>(): P {
        var source = self
        var total = P.(Product<Self.Item>).one()
        while true {
            match take source.next() {
                present(item) => { total = total.times(take item) },
                none => { break }
            }
        }
        total
    }
    take fn for_each<F: mut fn(take Self.Item): Unit>(take f: F): Unit {
        var source = self
        var callable = f
        while true {
            match take source.next() { present(item) => { callable(take item) }, none => { break } }
        }
    }
    mut fn try_fold<B, E, F: mut fn(take B, take Self.Item): B throws E>(
        take start: B,
        mut f: F
    ): (Outcome<B, E>) {
        var accumulator = start
        while true {
            match take self.next() {
                present(item) => match take capture f(take accumulator, take item) {
                    success(value) => { accumulator = value },
                    failure(error) => { return failure(error) }
                },
                none => { break }
            }
        }
        success(accumulator)
    }
    mut fn try_for_each<E, F: mut fn(take Self.Item): Unit throws E>(mut f: F): (Outcome<Unit, E>) {
        while true {
            match take self.next() {
                present(item) => match take capture f(take item) {
                    success(_) => {},
                    failure(error) => { return failure(error) }
                },
                none => { break }
            }
        }
        success(())
    }
    // Stops at the first item for which `test` holds.
    mut fn any<F: mut fn(take Self.Item): bool>(take test: F): bool {
        var predicate = test
        while true {
            match take self.next() {
                present(item) => { if predicate(take item) { return true } },
                none => { break }
            }
        }
        false
    }
    // Stops at the first item for which `test` fails.
    mut fn all<F: mut fn(take Self.Item): bool>(take test: F): bool {
        var predicate = test
        while true {
            match take self.next() {
                present(item) => { if !predicate(take item) { return false } },
                none => { break }
            }
        }
        true
    }
    mut fn find<F: mut fn(read Self.Item): bool>(take test: F): Self.Item? {
        var predicate = test
        while true {
            match take self.next() {
                present(item) => { if predicate(read item) { return present(item) } },
                none => { break }
            }
        }
        none
    }
    mut fn position<F: mut fn(take Self.Item): bool>(take test: F): usize? {
        var predicate = test
        var index = 0usize
        while true {
            match take self.next() {
                present(item) => {
                    if predicate(take item) { return present(index) }
                    index += 1usize
                },
                none => { break }
            }
        }
        none
    }
    mut fn find_map<B, F: mut fn(take Self.Item): B?>(take f: F): B? {
        var callable = f
        while true {
            match take self.next() {
                present(item) => { match take callable(take item) { present(found) => { return present(found) }, none => {} } },
                none => { break }
            }
        }
        none
    }
    take fn min_by<F: mut fn(read Self.Item, read Self.Item): Ordering>(take compare: F): Self.Item? {
        var source = self
        var comparator = compare
        var best = source.next()
        if best.is_none() { return none }
        while true {
            match take source.next() {
                present(item) => match take best {
                    present(current) => {
                        if comparator(read item, read current).is_lt() {
                            best = present(item)
                        } else {
                            best = present(current)
                        }
                    },
                    none => { best = present(item) }
                },
                none => { break }
            }
        }
        best
    }
    take fn max_by<F: mut fn(read Self.Item, read Self.Item): Ordering>(take compare: F): Self.Item? {
        var source = self
        var comparator = compare
        var best = source.next()
        if best.is_none() { return none }
        while true {
            match take source.next() {
                present(item) => match take best {
                    present(current) => {
                        if !comparator(read item, read current).is_lt() {
                            best = present(item)
                        } else {
                            best = present(current)
                        }
                    },
                    none => { best = present(item) }
                },
                none => { break }
            }
        }
        best
    }
    take fn min_by_key<K: Ord, F: mut fn(read Self.Item): K>(take key: F): Self.Item? {
        var source = self
        var key_of = key
        var best: (Self.Item, K)? = match take source.next() {
            present(item) => {
                let item_key = key_of(read item)
                present((item, item_key))
            },
            none => { return none }
        }
        while true {
            match take source.next() {
                present(item) => {
                    let item_key = key_of(read item)
                    match take best {
                        present((current, current_key)) => {
                            if item_key.cmp(read current_key).is_lt() {
                                best = present((item, item_key))
                            } else {
                                best = present((current, current_key))
                            }
                        },
                        none => { best = present((item, item_key)) }
                    }
                },
                none => { break }
            }
        }
        match take best { present((item, _)) => present(item), none => none }
    }
    take fn max_by_key<K: Ord, F: mut fn(read Self.Item): K>(take key: F): Self.Item? {
        var source = self
        var key_of = key
        var best: (Self.Item, K)? = match take source.next() {
            present(item) => {
                let item_key = key_of(read item)
                present((item, item_key))
            },
            none => { return none }
        }
        while true {
            match take source.next() {
                present(item) => {
                    let item_key = key_of(read item)
                    match take best {
                        present((current, current_key)) => {
                            if !item_key.cmp(read current_key).is_lt() {
                                best = present((item, item_key))
                            } else {
                                best = present((current, current_key))
                            }
                        },
                        none => { best = present((item, item_key)) }
                    }
                },
                none => { break }
            }
        }
        match take best { present((item, _)) => present(item), none => none }
    }
    take fn reduce<F: mut fn(take Self.Item, take Self.Item): Self.Item>(take f: F): Self.Item? {
        var source = self
        var callable = f
        var accumulator = source.next()
        if accumulator.is_none() { return none }
        while true {
            match take source.next() {
                present(item) => {
                    match take accumulator {
                        present(value) => { accumulator = present(callable(take value, take item)) },
                        none => { accumulator = present(item) }
                    }
                },
                none => { break }
            }
        }
        accumulator
    }

    take fn map<B, F: mut fn(take Self.Item): B>(take f: F): Mapped<B, Self, F> { Mapped(self, f, Phantom<B>()) }
    take fn filter<F: mut fn(read Self.Item): bool>(take test: F): Filtered<Self, F> { Filtered(self, test) }
    take fn filter_map<B, F: mut fn(take Self.Item): B?>(take f: F): FilterMapped<B, Self, F> {
        FilterMapped(self, f, Phantom<B>())
    }
    take fn map_while<B, F: mut fn(take Self.Item): B?>(take f: F): MappedWhile<B, Self, F> {
        MappedWhile(self, f, Phantom<B>())
    }
    take fn flat_map<U: OwnedIterable, F: mut fn(take Self.Item): U>(take f: F): FlatMapped<Self, U, F> {
        FlatMapped(self, none, none, false, f)
    }
    take fn flatten(): Flatten<Self.Item, Self> where Self.Item: OwnedIterable {
        Flatten(self, none, none, false)
    }
    take fn cloned<region r, T: Clone>(): Cloned<region r, T, Self> where Self.Item = read T from r {
        Cloned(self, Phantom<T>())
    }
    take fn copied<region r, T: Copy>(): Copied<region r, T, Self> where Self.Item = read T from r {
        Copied(self, Phantom<T>())
    }
    take fn scan<B, S, F: mut fn(mut S, take Self.Item): B?>(
        take state: S,
        take f: F
    ): Scanned<B, Self, S, F> {
        Scanned(self, state, f, Phantom<B>())
    }
    take fn enumerate(): Enumerated<Self> { Enumerated(self, 0usize) }
    take fn zip<U: Iterator>(take other: U): Zipped<Self, U> { Zipped(self, other) }
    take fn chain<U: Iterator>(take other: U): Chained<Self, U> { Chained(self, present(other), true) }
    take fn take_n(n: usize): Limited<Self> { Limited(self, n) }
    take fn skip(n: usize): Skipped<Self> { Skipped(self, n) }
    take fn take_while<F: mut fn(read Self.Item): bool>(take test: F): TakenWhile<Self, F> { TakenWhile(self, test, false) }
    take fn skip_while<F: mut fn(read Self.Item): bool>(take test: F): SkippedWhile<Self, F> { SkippedWhile(self, test, false) }
    // The first item is produced before every subsequent `step`th item.
    take fn step_by(step: usize): Stepped<Self> {
        if step == 0usize { super.panic.panic("step_by step must be nonzero") }
        Stepped(self, step, true)
    }
    take fn peekable(): Peekable<Self> { Peekable(self, none, false) }
    take fn inspect<F: mut fn(read Self.Item): Unit>(take f: F): Inspected<Self, F> { Inspected(self, f) }
    take fn fuse(): Fused<Self> { Fused(self, false) }
    take fn cycle(): Cycled<Self> where Self: Clone {
        let original = self.clone()
        Cycled(original, self, false, false)
    }
    take fn max(): Self.Item? where Self.Item: Ord {
        var source = self
        var best = source.next()
        if best.is_none() { return none }
        while true {
            match take source.next() {
                present(item) => match take best {
                    present(current) => { best = present(super.cmp.max(take current, take item)) },
                    none => { best = present(item) }
                },
                none => { break }
            }
        }
        best
    }
    take fn min(): Self.Item? where Self.Item: Ord {
        var source = self
        var best = source.next()
        if best.is_none() { return none }
        while true {
            match take source.next() {
                present(item) => match take best {
                    present(current) => { best = present(super.cmp.min(take current, take item)) },
                    none => { best = present(item) }
                },
                none => { break }
            }
        }
        best
    }
    // Lexicographic comparison of two sequences; the shorter one orders first.
    take fn cmp<O: OwnedIterable<Item = Self.Item>>(take other: O): Ordering where Self.Item: Ord {
        var left = self
        var right = O.(OwnedIterable).into_iter(take other)
        while true {
            match take left.next() {
                present(a) => match take right.next() {
                    present(b) => {
                        let order = a.cmp(read b)
                        if !order.is_eq() { return order }
                    },
                    none => { return Ordering.Greater }
                },
                none => {
                    if right.next().is_present() { return Ordering.Less }
                    return Ordering.Equal
                }
            }
        }
        Ordering.Equal
    }
    // Returns none as soon as an incomparable pair is met.
    take fn partial_cmp<O: OwnedIterable<Item = Self.Item>>(take other: O): Ordering? where Self.Item: PartialOrd {
        var left = self
        var right = O.(OwnedIterable).into_iter(take other)
        while true {
            match take left.next() {
                present(a) => match take right.next() {
                    present(b) => match a.partial_cmp(read b) {
                        present(order) => { if !order.is_eq() { return present(order) } },
                        none => { return none }
                    },
                    none => { return present(Ordering.Greater) }
                },
                none => {
                    if right.next().is_present() { return present(Ordering.Less) }
                    return present(Ordering.Equal)
                }
            }
        }
        present(Ordering.Equal)
    }
    take fn eq<O: OwnedIterable<Item = Self.Item>>(take other: O): bool where Self.Item: PartialEq {
        var left = self
        var right = O.(OwnedIterable).into_iter(take other)
        while true {
            match take left.next() {
                present(a) => match take right.next() {
                    present(b) => { if !a.eq(read b) { return false } },
                    none => { return false }
                },
                none => { return !right.next().is_present() }
            }
        }
        true
    }
    take fn ne<O: OwnedIterable<Item = Self.Item>>(take other: O): bool where Self.Item: PartialEq {
        !self.eq(take other)
    }
    take fn lt<O: OwnedIterable<Item = Self.Item>>(take other: O): bool where Self.Item: PartialOrd {
        match self.partial_cmp(take other) { present(order) => order.is_lt(), none => false }
    }
    take fn le<O: OwnedIterable<Item = Self.Item>>(take other: O): bool where Self.Item: PartialOrd {
        match self.partial_cmp(take other) { present(order) => order.is_le(), none => false }
    }
    take fn gt<O: OwnedIterable<Item = Self.Item>>(take other: O): bool where Self.Item: PartialOrd {
        match self.partial_cmp(take other) { present(order) => order.is_gt(), none => false }
    }
    take fn ge<O: OwnedIterable<Item = Self.Item>>(take other: O): bool where Self.Item: PartialOrd {
        match self.partial_cmp(take other) { present(order) => order.is_ge(), none => false }
    }
    take fn is_sorted(): bool where Self.Item: PartialOrd {
        var source = self
        var previous = source.next()
        if previous.is_none() { return true }
        while true {
            match take source.next() {
                present(item) => {
                    match take previous {
                        present(last) => { if !last.le(read item) { return false } },
                        none => {}
                    }
                    previous = present(item)
                },
                none => { break }
            }
        }
        true
    }
    take fn is_sorted_by<F: mut fn(read Self.Item, read Self.Item): bool>(take compare: F): bool {
        var comparator = compare
        var source = self
        var previous = source.next()
        if previous.is_none() { return true }
        while true {
            match take source.next() {
                present(item) => {
                    match take previous {
                        present(last) => { if !comparator(read last, read item) { return false } },
                        none => {}
                    }
                    previous = present(item)
                },
                none => { break }
            }
        }
        true
    }
    take fn is_sorted_by_key<K: PartialOrd, F: mut fn(read Self.Item): K>(take key: F): bool {
        var key_of = key
        var source = self
        var previous: K? = none
        while true {
            match take source.next() {
                present(item) => {
                    let item_key = key_of(read item)
                    match take previous {
                        present(last) => { if !last.le(read item_key) { return false } },
                        none => {}
                    }
                    previous = present(item_key)
                },
                none => { break }
            }
        }
        true
    }
    // Splits the items into two collections by `test`, keeping their order.
    take fn partition<B: Default + ExtendItems<Self.Item>, F: mut fn(read Self.Item): bool>(take test: F): (B, B) {
        var predicate = test
        var source = self
        var yes = B.(Default).default()
        var no = B.(Default).default()
        while true {
            match take source.next() {
                present(item) => {
                    if predicate(read item) { yes.extend(once(take item)) } else { no.extend(once(take item)) }
                },
                none => { break }
            }
        }
        (yes, no)
    }
    take fn unzip<A, B, Left: Default + ExtendItems<A>, Right: Default + ExtendItems<B>>(): (Left, Right)
    where Self: Iterator<Item = (A, B)> {
        var source = self
        var left = Left.(Default).default()
        var right = Right.(Default).default()
        while true {
            match take Self.(Iterator).next(mut source) {
                present(item) => {
                    let (a, b): (A, B) = item
                    left.extend(once(take a))
                    right.extend(once(take b))
                },
                none => { break }
            }
        }
        (left, right)
    }
    take fn collect<C: FromItems<Self.Item>>(): C { C.(FromItems<Self.Item>).from_iter(take self) }
}

extend<region r, I: Iterator> mut I from r implements Iterator {
    type Item = I.Item
    fn size_hint(): (usize, usize?) {
        I.(Iterator).size_hint(read *self)
    }
    mut fn next(): I.Item? {
        I.(Iterator).next(mut *self)
    }
}

// Collections that can be built from, or grown by, a sequence of owned items.
pub interface FromItems<T>: Sized {
    static fn from_iter<I: OwnedIterable<Item = T>>(take items: I): Self;
}
pub interface ExtendItems<T> {
    mut fn extend<I: OwnedIterable<Item = T>>(take items: I): Unit;
}

type OptionalItems<T, I: Iterator<Item = T?>> {
    iter: I
    valid: bool
}

extend<T, C: FromItems<T>> C? implements FromItems<T?> {
    static fn from_iter<I: OwnedIterable<Item = T?>>(take items: I): C? {
        let iter: I.(OwnedIterable).IntoIter = I.(OwnedIterable).into_iter(take items)
        var optional: OptionalItems<T, I.(OwnedIterable).IntoIter> = OptionalItems(iter, true)
        let value = C.(FromItems<T>).from_iter(mut optional)
        if optional.valid { present(value) } else { none }
    }
}

type OutcomeItems<T, E, I: Iterator<Item = (Outcome<T, E>)>> {
    iter: I
    error: E?
}

extend<T, E, C: FromItems<T>> (Outcome<C, E>) implements FromItems<(Outcome<T, E>)> {
    static fn from_iter<I: OwnedIterable<Item = (Outcome<T, E>)>>(take items: I): (Outcome<C, E>) {
        let iter: I.(OwnedIterable).IntoIter = I.(OwnedIterable).into_iter(take items)
        var outcomes: OutcomeItems<T, E, I.(OwnedIterable).IntoIter> = OutcomeItems(iter, none)
        let value = C.(FromItems<T>).from_iter(mut outcomes)
        match take outcomes.error {
            present(found) => failure(found),
            none => success(value)
        }
    }
}

extend Unit implements FromItems<Unit> {
    static fn from_iter<I: OwnedIterable<Item = Unit>>(take items: I): Unit {
        var source: I.(OwnedIterable).IntoIter = I.(OwnedIterable).into_iter(take items)
        while source.next().is_present() {}
    }
}
extend Unit implements ExtendItems<Unit> {
    mut fn extend<I: OwnedIterable<Item = Unit>>(take items: I): Unit {
        Unit.(FromItems<Unit>).from_iter(take items)
    }
}

type UnwrappedSingles<T, I: Iterator<Item = (T,)>> { iter: I }

fn extend_singles<T, E: ExtendItems<T>, I: OwnedIterable<Item = (T,)>>(mut target: E, take items: I): Unit {
    let iter: I.(OwnedIterable).IntoIter = I.(OwnedIterable).into_iter(take items)
    var singles: UnwrappedSingles<T, I.(OwnedIterable).IntoIter> = UnwrappedSingles(iter)
    target.extend(mut singles)
}
extend<T, E: ExtendItems<T>> (E,) implements ExtendItems<(T,)> {
    mut fn extend<I: OwnedIterable<Item = (T,)>>(take items: I): Unit {
        extend_singles<T, E, I>(mut self.0, take items)
    }
}
extend<T, E: Default + ExtendItems<T>> (E,) implements FromItems<(T,)> {
    static fn from_iter<I: OwnedIterable<Item = (T,)>>(take items: I): (E,) {
        var inner = E.(Default).default()
        extend_singles<T, E, I>(mut inner, take items)
        (inner,)
    }
}

// `let v: List<i32> = collect(items)`.
pub fn collect<T, I: OwnedIterable<Item = T>, C: FromItems<T>>(take items: I): C {
    C.(FromItems<T>).from_iter(take items)
}

pub fn chain<T, A: Iterator<Item = T>, B: Iterator<Item = T>>(take first: A, take second: B): Chained<A, B> {
    Chained(first, present(second), true)
}
pub fn zip<A: Iterator, B: Iterator>(take first: A, take second: B): Zipped<A, B> {
    Zipped(first, second)
}

// The iterator of an owned `for` source; async loops keep it in their state.
pub fn into_iterator<T: OwnedIterable>(take items: T): T.IntoIter {
    T.(OwnedIterable).into_iter(take items)
}

// Iterators that can also yield from the back.
pub interface BidirectionalIterator: Iterator {
    mut fn next_back(): Self.(Iterator).Item?;
    mut fn nth_back(n: usize): Self.(Iterator).Item? {
        var skipped = 0usize
        while skipped < n {
            match take self.next_back() {
                present(item) => { skipped += 1usize },
                none => { return none }
            }
        }
        self.next_back()
    }
    mut fn rfind<F: mut fn(read Self.(Iterator).Item): bool>(take test: F): Self.(Iterator).Item? {
        var predicate = test
        while true {
            match take self.next_back() {
                present(item) => { if predicate(read item) { return present(item) } },
                none => { break }
            }
        }
        none
    }
    mut fn rposition<F: mut fn(take Self.(Iterator).Item): bool>(take test: F): usize? where Self: ExactSizeIterator {
        var predicate = test
        var index = self.len()
        while true {
            match take self.next_back() {
                present(item) => {
                    index -= 1usize
                    if predicate(take item) { return present(index) }
                },
                none => { return none }
            }
        }
        none
    }
    take fn rfold<B, F: mut fn(take B, take Self.(Iterator).Item): B>(take start: B, take f: F): B {
        var source = self
        var callable = f
        var accumulator = start
        while true {
            match take source.next_back() {
                present(item) => { accumulator = callable(take accumulator, take item) },
                none => { break }
            }
        }
        accumulator
    }
    mut fn try_rfold<B, E, F: mut fn(take B, take Self.(Iterator).Item): B throws E>(
        take start: B,
        mut f: F
    ): (Outcome<B, E>) {
        var accumulator = start
        while true {
            match take self.next_back() {
                present(item) => match take capture f(take accumulator, take item) {
                    success(value) => { accumulator = value },
                    failure(error) => { return failure(error) }
                },
                none => { break }
            }
        }
        success(accumulator)
    }
    take fn rev(): Reversed<Self> { Reversed(self) }
}

pub interface ExactSizeIterator: Iterator {
    fn len(): usize {
        let bounds = self.size_hint()
        match bounds.1 {
            present(upper) => {
                if upper != bounds.0 {
                    super.panic.panic("exact iterator length bounds disagree")
                }
                upper
            },
            none => { super.panic.panic("exact iterator has no upper length bound") }
        }
    }
    fn is_empty(): bool { self.len() == 0usize }
}

pub interface FusedIterator: Iterator {}

extend<region r, I: ExactSizeIterator> mut I from r implements ExactSizeIterator {
    fn len(): usize { I.(ExactSizeIterator).len(read *self) }
}
extend<region r, I: FusedIterator> mut I from r implements FusedIterator {}

extend<region r, I: BidirectionalIterator> mut I from r implements BidirectionalIterator {
    mut fn next_back(): I.(Iterator).Item? {
        I.(BidirectionalIterator).next_back(mut *self)
    }
}

pub interface OwnedIterable: Sized {
    type Item;
    type IntoIter: Iterator<Item = Self.Item>;
    fn into_iter(receiver take self: Self): Self.IntoIter;
}

// Only [front, back) is initialized and owned; pointers never survive an iterator move.
pub type ArrayIntoIter<T, const N: usize> {
    storage: core.mem.MaybeUninit<[T; N]>
    front: usize
    back: usize
    drop {
        if self.front < self.back {
            let first = self.front
            let remaining = self.back - first
            self.front = self.back
            unsafe {
                super.slice.drop_values(
                    self.storage.as_mut_ptr().cast<T>().add(first), remaining
                )
            }
        }
    }
}






extend<T, const N: usize> [T; N] implements OwnedIterable {
    type Item = T
    type IntoIter = ArrayIntoIter<T, N>
    fn into_iter(receiver take self: Self): ArrayIntoIter<T, N> {
        ArrayIntoIter(core.mem.MaybeUninit<[T; N]>.new(self), 0usize, N)
    }
}

// Borrowing iteration; the iterator is tied to the borrow of the receiver
// through the family region `r`, so `for x in read c` yields `read Item from c`,
// `for x in mut c` yields `mut Item from c`, and generic code can call `next`
// on `c.iter()`.
pub interface Iterable {
    type Item;
    type Iter<region r>: Iterator<Item = read Self.Item from r>;
    fn iter<region r>(receiver read self: Self from r): Self.Iter<region r>;
}

pub interface MutableIterable {
    type Item;
    type IterMut<region r>: Iterator<Item = mut Self.Item from r>;
    fn iter_mut<region r>(receiver mut self: Self from r): Self.IterMut<region r>;
}

extend<T> T? implements Iterable {
    type Item = T
    type Iter<region r> = super.slice.SliceIter<region r, T>
    fn iter<region r>(receiver read self: T? from r): super.slice.SliceIter<region r, T> { self.iter() }
}
extend<T> T? implements MutableIterable {
    type Item = T
    type IterMut<region r> = super.slice.SliceIterMut<region r, T>
    fn iter_mut<region r>(receiver mut self: T? from r): super.slice.SliceIterMut<region r, T> { self.iter_mut() }
}
extend<T, E> (Outcome<T, E>) implements Iterable {
    type Item = T
    type Iter<region r> = super.slice.SliceIter<region r, T>
    fn iter<region r>(receiver read self: (Outcome<T, E>) from r): super.slice.SliceIter<region r, T> { self.iter() }
}
extend<T, E> (Outcome<T, E>) implements MutableIterable {
    type Item = T
    type IterMut<region r> = super.slice.SliceIterMut<region r, T>
    fn iter_mut<region r>(receiver mut self: (Outcome<T, E>) from r): super.slice.SliceIterMut<region r, T> { self.iter_mut() }
}

// Every iterator is trivially its own OwnedIterable.
extend<I: Iterator> I implements OwnedIterable {
    type Item = I.Item
    type IntoIter = I
    fn into_iter(receiver take self: Self): I { self }
}

pub import super.marker.{PhantomData as Phantom}

pub type Mapped<B, I, F> { iter: I; f: F; result: Phantom<B> }



pub type Filtered<I, F> { iter: I; test: F }



pub type FilterMapped<B, I, F> { iter: I; f: F; result: Phantom<B> }



pub type MappedWhile<B, I, F> { iter: I; f: F; result: Phantom<B> }


pub type FlatMapped<O, U: OwnedIterable, F> {
    outer: O
    front: U.IntoIter?
    back: U.IntoIter?
    outer_done: bool
    f: F
}



pub type Flatten<U: OwnedIterable, O: Iterator<Item = U>> {
    outer: O
    front: U.IntoIter?
    back: U.IntoIter?
    outer_done: bool
}

pub type Cloned<region r, T, I> { iter: I; result: Phantom<T> }


pub type Copied<region r, T, I> { iter: I; result: Phantom<T> }


pub type Scanned<B, I, S, F> { iter: I; state: S; f: F; result: Phantom<B> }




pub type Enumerated<I> { iter: I; index: usize }


pub type Zipped<A, B> { first: A; second: B }


// `second` is dropped (set to none) once exhausted; `first_live` marks the front half.
pub type Chained<A, B> { first: A; second: B?; first_live: bool }



pub type Limited<I> { iter: I; remaining: usize }




pub type Skipped<I> { iter: I; pending: usize }



pub type TakenWhile<I, F> { iter: I; test: F; done: bool }


pub type SkippedWhile<I, F> { iter: I; test: F; started: bool }


pub type Stepped<I> { iter: I; step: usize; first: bool }



pub type Inspected<I, F> { iter: I; f: F }



// Once `next` returned none it keeps returning none without polling again.
pub type Fused<I> { iter: I; done: bool }



pub type Cycled<I> { original: I; iter: I; yielded: bool; done: bool }


pub type Reversed<I> { iter: I }



// `slot` holds the lookahead once `peek` ran: present(none) means the end was seen.
pub type Peekable<I: Iterator> { iter: I; slot: (I.(Iterator).Item?)?; filled: bool }




// Sources.
pub type Once<T> { value: T? }




extend<T> T? implements OwnedIterable {
    type Item = T
    type IntoIter = Once<T>
    fn into_iter(receiver take self: T?): Once<T> { Once(self) }
}
extend<T, E> (Outcome<T, E>) implements OwnedIterable {
    type Item = T
    type IntoIter = Once<T>
    fn into_iter(receiver take self: (Outcome<T, E>)): Once<T> {
        match take self { success(value) => Once(present(value)), failure(error) => Once(none) }
    }
}
pub fn once<T>(take value: T): Once<T> { Once(present(value)) }

pub type OnceWith<T, F> { f: F?; item: Phantom<T> }




pub fn once_with<T, F: mut fn(): T>(take make: F): OnceWith<T, F> {
    OnceWith(present(make), Phantom<T>())
}

pub copy type Empty<T> { marker: Phantom<T> }






pub fn empty<T>(): Empty<T> { Empty(Phantom<T>()) }

// Calls `f` for every item; `f` returning none ends the iteration.
pub type FromFn<T, F> { f: F; item: Phantom<T> }

pub fn from_fn<T, F: mut fn(): T?>(take f: F): FromFn<T, F> { FromFn(f, Phantom<T>()) }

// Endless iterator calling `f` for every item.
pub copy type RepeatWith<T, F> { f: F; item: Phantom<T> }

pub fn repeat_with<T, F: mut fn(): T>(take f: F): RepeatWith<T, F> { RepeatWith(f, Phantom<T>()) }

pub type Repeated<T> { value: T }


pub fn repeat<T: Clone>(take value: T): Repeated<T> { Repeated(value) }

pub type RepeatN<T> { value: T?; remaining: usize }





pub fn repeat_n<T: Clone>(take value: T, count: usize): RepeatN<T> {
    if count == 0usize {
        let _ = value
        RepeatN(none, 0usize)
    } else {
        RepeatN(present(value), count)
    }
}

pub type Successors<T, F> { current: T?; step: F }

pub fn successors<T, F: mut fn(read T): T?>(take first: T?, take step: F): Successors<T, F> {
    Successors(first, step)
}

// Stepping between neighbouring scalar values used by the range iterators.
// Absence marks a scalar type's endpoint.
pub copy enum Bound<T> { Included(T), Excluded(T), Unbounded }






pub interface RangeBounds<T: unsized> {
    fn start_bound(): Bound<read T from self>;
    fn end_bound(): Bound<read T from self>;
    fn contains<U: unsized>(read value: U): bool where T: PartialOrd<U>, U: PartialOrd<T> {
        let after_start = match take self.start_bound() {
            Bound.Included(start) => start.le(read value),
            Bound.Excluded(start) => start.lt(read value),
            Bound.Unbounded => true
        }
        if !after_start { return false }
        match take self.end_bound() {
            Bound.Included(end) => end.ge(read value),
            Bound.Excluded(end) => end.gt(read value),
            Bound.Unbounded => true
        }
    }
}







extend<region r, T: unsized, R: RangeBounds<T> + unsized> read R from r implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { R.(RangeBounds<T>).start_bound(read *self) }
    fn end_bound(): Bound<read T from self> { R.(RangeBounds<T>).end_bound(read *self) }
}
extend<region r, T: unsized, R: RangeBounds<T> + unsized> mut R from r implements RangeBounds<T> {
    fn start_bound(): Bound<read T from self> { R.(RangeBounds<T>).start_bound(read *self) }
    fn end_bound(): Bound<read T from self> { R.(RangeBounds<T>).end_bound(read *self) }
}























// Unbounded integer stepping follows the ordinary arithmetic profile.
pub type RangeFrom<T> { start: T; done: bool }




pub fn range_from<T: Copy>(start: T): RangeFrom<T> { RangeFrom(start, false) }

// The half-open range `[start, end)`.
pub type Range<T> { pub start: T; pub end: T }







pub fn range<T: Copy>(start: T, end: T): Range<T> { Range(start, end) }

pub copy type RangeTo<T> { end: T }



pub fn range_to<T>(take end: T): RangeTo<T> { RangeTo(end) }

pub copy type RangeFull {}



pub fn range_full(): RangeFull { RangeFull() }


pub copy type RangeToInclusive<T> { end: T }



pub fn range_to_inclusive<T>(take end: T): RangeToInclusive<T> {
    RangeToInclusive(end)
}

// The closed range `[start, end]`; `done` avoids stepping past the type's bounds.
pub type RangeInclusive<T> { pub start: T; pub end: T; done: bool }







pub fn range_inclusive<T: Copy>(start: T, end: T): RangeInclusive<T> { RangeInclusive(start, end, false) }










// Folding capabilities: `zero`/`one` are the identities of `plus`/`times`.
pub interface Sum<Input = Self>: Sized {
    static fn zero(): Self;
    fn plus(take other: Input): Self;
}
pub interface Product<Input = Self>: Sized {
    static fn one(): Self;
    fn times(take other: Input): Self;
}
pub fn sum<I: Iterator>(take items: I): I.Item where I.Item: Sum {
    items.sum<I.Item>()
}
pub fn product<I: Iterator>(take items: I): I.Item where I.Item: Product {
    items.product<I.Item>()
}
















pub fn max<I: Iterator>(take items: I): I.Item? where I.Item: Ord {
    var source = items
    var best = source.next()
    if best.is_none() { return none }
    while true {
        match take source.next() {
            present(item) => {
                match take best {
                    present(current) => { best = present(super.cmp.max(take current, take item)) },
                    none => { best = present(item) }
                }
            },
            none => { break }
        }
    }
    best
}
pub fn min<I: Iterator>(take items: I): I.Item? where I.Item: Ord {
    var source = items
    var best = source.next()
    if best.is_none() { return none }
    while true {
        match take source.next() {
            present(item) => {
                match take best {
                    present(current) => { best = present(super.cmp.min(take current, take item)) },
                    none => { best = present(item) }
                }
            },
            none => { break }
        }
    }
    best
}

extend i8 implements Sum {
    static fn zero(): i8 { 0i8 }
    fn plus(take other: i8): i8 { self + other }
}
extend i8 implements Product {
    static fn one(): i8 { 1i8 }
    fn times(take other: i8): i8 { self * other }
}

extend i16 implements Sum {
    static fn zero(): i16 { 0i16 }
    fn plus(take other: i16): i16 { self + other }
}
extend i16 implements Product {
    static fn one(): i16 { 1i16 }
    fn times(take other: i16): i16 { self * other }
}

extend i32 implements Sum {
    static fn zero(): i32 { 0i32 }
    fn plus(take other: i32): i32 { self + other }
}
extend i32 implements Product {
    static fn one(): i32 { 1i32 }
    fn times(take other: i32): i32 { self * other }
}

extend i64 implements Sum {
    static fn zero(): i64 { 0i64 }
    fn plus(take other: i64): i64 { self + other }
}
extend i64 implements Product {
    static fn one(): i64 { 1i64 }
    fn times(take other: i64): i64 { self * other }
}


extend isize implements Sum {
    static fn zero(): isize { 0isize }
    fn plus(take other: isize): isize { self + other }
}
extend isize implements Product {
    static fn one(): isize { 1isize }
    fn times(take other: isize): isize { self * other }
}

extend u8 implements Sum {
    static fn zero(): u8 { 0u8 }
    fn plus(take other: u8): u8 { self + other }
}
extend u8 implements Product {
    static fn one(): u8 { 1u8 }
    fn times(take other: u8): u8 { self * other }
}

extend u16 implements Sum {
    static fn zero(): u16 { 0u16 }
    fn plus(take other: u16): u16 { self + other }
}
extend u16 implements Product {
    static fn one(): u16 { 1u16 }
    fn times(take other: u16): u16 { self * other }
}

extend u32 implements Sum {
    static fn zero(): u32 { 0u32 }
    fn plus(take other: u32): u32 { self + other }
}
extend u32 implements Product {
    static fn one(): u32 { 1u32 }
    fn times(take other: u32): u32 { self * other }
}

extend u64 implements Sum {
    static fn zero(): u64 { 0u64 }
    fn plus(take other: u64): u64 { self + other }
}
extend u64 implements Product {
    static fn one(): u64 { 1u64 }
    fn times(take other: u64): u64 { self * other }
}

extend i128 implements Sum {
    static fn zero(): i128 { 0i128 }
    fn plus(take other: i128): i128 { self + other }
}
extend i128 implements Product {
    static fn one(): i128 { 1i128 }
    fn times(take other: i128): i128 { self * other }
}
extend u128 implements Sum {
    static fn zero(): u128 { 0u128 }
    fn plus(take other: u128): u128 { self + other }
}
extend u128 implements Product {
    static fn one(): u128 { 1u128 }
    fn times(take other: u128): u128 { self * other }
}


extend usize implements Sum {
    static fn zero(): usize { 0usize }
    fn plus(take other: usize): usize { self + other }
}
extend usize implements Product {
    static fn one(): usize { 1usize }
    fn times(take other: usize): usize { self * other }
}
extend<region r> i8 implements Sum<read i8 from r> {
    static fn zero(): i8 { 0i8 }
    fn plus(take other: read i8 from r): i8 { self + *other }
}
extend<region r> i8 implements Product<read i8 from r> {
    static fn one(): i8 { 1i8 }
    fn times(take other: read i8 from r): i8 { self * *other }
}
extend<region r> i16 implements Sum<read i16 from r> {
    static fn zero(): i16 { 0i16 }
    fn plus(take other: read i16 from r): i16 { self + *other }
}
extend<region r> i16 implements Product<read i16 from r> {
    static fn one(): i16 { 1i16 }
    fn times(take other: read i16 from r): i16 { self * *other }
}
extend<region r> i32 implements Sum<read i32 from r> {
    static fn zero(): i32 { 0i32 }
    fn plus(take other: read i32 from r): i32 { self + *other }
}
extend<region r> i32 implements Product<read i32 from r> {
    static fn one(): i32 { 1i32 }
    fn times(take other: read i32 from r): i32 { self * *other }
}
extend<region r> i64 implements Sum<read i64 from r> {
    static fn zero(): i64 { 0i64 }
    fn plus(take other: read i64 from r): i64 { self + *other }
}
extend<region r> i64 implements Product<read i64 from r> {
    static fn one(): i64 { 1i64 }
    fn times(take other: read i64 from r): i64 { self * *other }
}
extend<region r> i128 implements Sum<read i128 from r> {
    static fn zero(): i128 { 0i128 }
    fn plus(take other: read i128 from r): i128 { self + *other }
}
extend<region r> i128 implements Product<read i128 from r> {
    static fn one(): i128 { 1i128 }
    fn times(take other: read i128 from r): i128 { self * *other }
}
extend<region r> isize implements Sum<read isize from r> {
    static fn zero(): isize { 0isize }
    fn plus(take other: read isize from r): isize { self + *other }
}
extend<region r> isize implements Product<read isize from r> {
    static fn one(): isize { 1isize }
    fn times(take other: read isize from r): isize { self * *other }
}
extend<region r> u8 implements Sum<read u8 from r> {
    static fn zero(): u8 { 0u8 }
    fn plus(take other: read u8 from r): u8 { self + *other }
}
extend<region r> u8 implements Product<read u8 from r> {
    static fn one(): u8 { 1u8 }
    fn times(take other: read u8 from r): u8 { self * *other }
}
extend<region r> u16 implements Sum<read u16 from r> {
    static fn zero(): u16 { 0u16 }
    fn plus(take other: read u16 from r): u16 { self + *other }
}
extend<region r> u16 implements Product<read u16 from r> {
    static fn one(): u16 { 1u16 }
    fn times(take other: read u16 from r): u16 { self * *other }
}
extend<region r> u32 implements Sum<read u32 from r> {
    static fn zero(): u32 { 0u32 }
    fn plus(take other: read u32 from r): u32 { self + *other }
}
extend<region r> u32 implements Product<read u32 from r> {
    static fn one(): u32 { 1u32 }
    fn times(take other: read u32 from r): u32 { self * *other }
}
extend<region r> u64 implements Sum<read u64 from r> {
    static fn zero(): u64 { 0u64 }
    fn plus(take other: read u64 from r): u64 { self + *other }
}
extend<region r> u64 implements Product<read u64 from r> {
    static fn one(): u64 { 1u64 }
    fn times(take other: read u64 from r): u64 { self * *other }
}
extend<region r> u128 implements Sum<read u128 from r> {
    static fn zero(): u128 { 0u128 }
    fn plus(take other: read u128 from r): u128 { self + *other }
}
extend<region r> u128 implements Product<read u128 from r> {
    static fn one(): u128 { 1u128 }
    fn times(take other: read u128 from r): u128 { self * *other }
}
extend<region r> usize implements Sum<read usize from r> {
    static fn zero(): usize { 0usize }
    fn plus(take other: read usize from r): usize { self + *other }
}
extend<region r> usize implements Product<read usize from r> {
    static fn one(): usize { 1usize }
    fn times(take other: read usize from r): usize { self * *other }
}
extend f32 implements Sum {
    static fn zero(): f32 { 0.0f32 }
    fn plus(take other: f32): f32 { self + other }
}
extend<region r> f32 implements Sum<read f32 from r> {
    static fn zero(): f32 { 0.0f32 }
    fn plus(take other: read f32 from r): f32 { self + *other }
}
extend f32 implements Product {
    static fn one(): f32 { 1.0f32 }
    fn times(take other: f32): f32 { self * other }
}
extend<region r> f32 implements Product<read f32 from r> {
    static fn one(): f32 { 1.0f32 }
    fn times(take other: read f32 from r): f32 { self * *other }
}
extend f64 implements Sum {
    static fn zero(): f64 { 0.0f64 }
    fn plus(take other: f64): f64 { self + other }
}
extend<region r> f64 implements Sum<read f64 from r> {
    static fn zero(): f64 { 0.0f64 }
    fn plus(take other: read f64 from r): f64 { self + *other }
}
extend f64 implements Product {
    static fn one(): f64 { 1.0f64 }
    fn times(take other: f64): f64 { self * other }
}
extend<region r> f64 implements Product<read f64 from r> {
    static fn one(): f64 { 1.0f64 }
    fn times(take other: read f64 from r): f64 { self * *other }
}
