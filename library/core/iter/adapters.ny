import super.{ArrayIntoIter, BidirectionalIterator, Chained, Cloned, Copied, Cycled}
import super.{Empty, Enumerated, ExactSizeIterator, Filtered, FilterMapped, FlatMapped, Flatten}
import super.{FromFn, Fused, FusedIterator, Inspected, Iterator, Limited, Mapped, MappedWhile}
import super.OwnedIterable
import super.{Once, OnceWith, OptionalItems, OutcomeItems, Peekable, Repeated, RepeatN}
import super.{RepeatWith, Reversed, Scanned, Skipped, SkippedWhile, Stepped, Successors}
import super.{TakenWhile, UnwrappedSingles, Zipped}
import super.{debug_four, debug_one, debug_three, debug_two}
import super.Phantom
import core.cmp.PartialEq
import core.clone.{ArrayInit, Clone}
import core.default.Default
import core.fmt.{Debug, Error, Formatter}

extend<T, I: Iterator<Item = T?>> OptionalItems<T, I> implements Iterator {
    type Item = T
    mut fn next(): T? {
        if !self.valid { return none }
        match take self.iter.next() {
            present(value) => match take value {
                present(item) => present(item),
                none => { self.valid = false; none }
            },
            none => none
        }
    }
}
extend<T, E, I: Iterator<Item = (Outcome<T, E>)>> OutcomeItems<T, E, I> implements Iterator {
    type Item = T
    mut fn next(): T? {
        if self.error.is_present() { return none }
        match take self.iter.next() {
            present(value) => match take value {
                success(item) => present(item),
                failure(error) => { self.error = present(error); none }
            },
            none => none
        }
    }
}
extend<T, I: Iterator<Item = (T,)>> UnwrappedSingles<T, I> implements Iterator {
    type Item = T
    mut fn next(): T? {
        match take self.iter.next() {
            present(single) => {
                let (item,): (T,) = single
                present(item)
            },
            none => none
        }
    }
}
extend<T: Clone, const N: usize> ArrayIntoIter<T, N> implements Clone {
    fn clone(): ArrayIntoIter<T, N> {
        var result = ArrayInit<T, N>.new()
        var index = self.front
        while index < self.back {
            // SAFETY: [front, back) is the initialized region owned by this iterator.
            let item = unsafe { read *self.storage.as_ptr().cast<T>().add(index) }
            result.push(T.(Clone).clone(item))
            index += 1usize
        }
        let (storage, back) = result.finish_prefix()
        ArrayIntoIter(storage, 0usize, back)
    }
}
extend<T, const N: usize> ArrayIntoIter<T, N> implements Iterator {
    type Item = T
    fn size_hint(): (usize, usize?) {
        let remaining = self.back - self.front
        (remaining, present(remaining))
    }
    mut fn next(): T? {
        if self.front == self.back { return none }
        let index = self.front
        self.front += 1usize
        unsafe { present(core.ptr.`read`(self.storage.as_mut_ptr().cast<T>().add(index))) }
    }
}
extend<T, const N: usize> ArrayIntoIter<T, N> implements BidirectionalIterator {
    mut fn next_back(): T? {
        if self.front == self.back { return none }
        self.back -= 1usize
        unsafe { present(core.ptr.`read`(self.storage.as_mut_ptr().cast<T>().add(self.back))) }
    }
}
extend<T, const N: usize> ArrayIntoIter<T, N> implements ExactSizeIterator {}
extend<T, const N: usize> ArrayIntoIter<T, N> implements FusedIterator {}
extend<T, const N: usize> ArrayIntoIter<T, N> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("ArrayIntoIter")
        try debug.field("remaining", self.back - self.front)
        try debug.finish_non_exhaustive()
    }
}
extend<B, I: Iterator, F: mut fn(take I.Item): B> Mapped<B, I, F> implements Iterator {
    type Item = B
    fn size_hint(): (usize, usize?) { self.iter.size_hint() }
    mut fn next(): B? {
        match take self.iter.next() { present(item) => present(self.f(take item)), none => none }
    }
}
extend<B, I: Iterator + BidirectionalIterator, F: mut fn(take I.(Iterator).Item): B> Mapped<B, I, F> implements BidirectionalIterator {
    mut fn next_back(): B? {
        match take self.iter.next_back() { present(item) => present(self.f(take item)), none => none }
    }
}
extend<I: Iterator, F: mut fn(read I.(Iterator).Item): bool> Filtered<I, F> implements Iterator {
    type Item = I.(Iterator).Item
    fn size_hint(): (usize, usize?) { (0usize, self.iter.size_hint().1) }
    mut fn next(): I.(Iterator).Item? {
        while true {
            match take self.iter.next() {
                present(item) => { if self.test(read item) { return present(item) } },
                none => { break }
            }
        }
        none
    }
}
extend<I: Iterator + BidirectionalIterator, F: mut fn(read I.(Iterator).Item): bool> Filtered<I, F> implements BidirectionalIterator {
    mut fn next_back(): I.(Iterator).Item? {
        while true {
            match take self.iter.next_back() {
                present(item) => { if self.test(read item) { return present(item) } },
                none => { break }
            }
        }
        none
    }
}
extend<B, I: Iterator, F: mut fn(take I.Item): B?> FilterMapped<B, I, F> implements Iterator {
    type Item = B
    fn size_hint(): (usize, usize?) { (0usize, self.iter.size_hint().1) }
    mut fn next(): B? {
        while true {
            match take self.iter.next() {
                present(item) => { match take self.f(take item) { present(found) => { return present(found) }, none => {} } },
                none => { break }
            }
        }
        none
    }
}
extend<B, I: Iterator + BidirectionalIterator, F: mut fn(take I.(Iterator).Item): B?> FilterMapped<B, I, F> implements BidirectionalIterator {
    mut fn next_back(): B? {
        while true {
            match take self.iter.next_back() {
                present(item) => {
                    match take self.f(take item) {
                        present(found) => { return present(found) },
                        none => {}
                    }
                },
                none => { break }
            }
        }
        none
    }
}
extend<B, I: Iterator, F: mut fn(take I.Item): B?> MappedWhile<B, I, F> implements Iterator {
    type Item = B
    fn size_hint(): (usize, usize?) { (0usize, self.iter.size_hint().1) }
    mut fn next(): B? {
        match take self.iter.next() {
            present(item) => self.f(take item),
            none => none
        }
    }
}
extend<O: Iterator, U: OwnedIterable, F: mut fn(take O.Item): U> FlatMapped<O, U, F> implements Iterator {
    type Item = U.(OwnedIterable).Item
    fn size_hint(): (usize, usize?) {
        let front = match read self.front {
            present(inner) => inner.size_hint(),
            none => (0usize, present(0usize))
        }
        let back = match read self.back {
            present(inner) => inner.size_hint(),
            none => (0usize, present(0usize))
        }
        let outer = if self.outer_done {
            (0usize, present(0usize))
        } else { self.outer.size_hint() }
        let upper = match outer.1 {
            present(0usize) => match front.1 {
                present(a) => match back.1 {
                    present(b) => a.checked_add(b),
                    none => none
                },
                none => none
            },
            _ => none
        }
        (front.0.saturating_add(back.0), upper)
    }
    mut fn next(): U.(OwnedIterable).Item? {
        while true {
            match mut self.front {
                present(inner) => match take inner.next() {
                    present(item) => { return present(item) },
                    none => { self.front = none }
                },
                none => {}
            }
            if self.outer_done {
                match mut self.back {
                    present(inner) => match take inner.next() {
                        present(item) => { return present(item) },
                        none => { self.back = none; return none }
                    },
                    none => { return none }
                }
            }
            match take self.outer.next() {
                present(item) => { self.front = present(U.(OwnedIterable).into_iter(self.f(take item))) },
                none => { self.outer_done = true }
            }
        }
        none
    }
}
extend<O: Iterator + BidirectionalIterator, U: OwnedIterable, F: mut fn(take O.Item): U> FlatMapped<O, U, F> implements BidirectionalIterator
where U.IntoIter: BidirectionalIterator {
    mut fn next_back(): U.(OwnedIterable).Item? {
        while true {
            match mut self.back {
                present(inner) => match take inner.next_back() {
                    present(item) => { return present(item) },
                    none => { self.back = none }
                },
                none => {}
            }
            if self.outer_done {
                match mut self.front {
                    present(inner) => match take inner.next_back() {
                        present(item) => { return present(item) },
                        none => { self.front = none; return none }
                    },
                    none => { return none }
                }
            }
            match take self.outer.next_back() {
                present(item) => { self.back = present(U.(OwnedIterable).into_iter(self.f(take item))) },
                none => { self.outer_done = true }
            }
        }
        none
    }
}

extend<region r, T: Clone, I: BidirectionalIterator + Iterator<Item = read T from r>> Cloned<region r, T, I> implements BidirectionalIterator {
    mut fn next_back(): T? {
        match take self.iter.next_back() {
            present(item) => present(T.(Clone).clone(item)),
            none => none
        }
    }
}
extend<region r, T: Clone, I: Iterator<Item = read T from r>> Cloned<region r, T, I> implements Iterator {
    type Item = T
    fn size_hint(): (usize, usize?) { self.iter.size_hint() }
    mut fn next(): T? {
        match take self.iter.next() {
            present(item) => present(T.(Clone).clone(item)),
            none => none
        }
    }
}

extend<region r, T: Copy, I: BidirectionalIterator + Iterator<Item = read T from r>> Copied<region r, T, I> implements BidirectionalIterator {
    mut fn next_back(): T? {
        match take self.iter.next_back() {
            present(item) => present(*item),
            none => none
        }
    }
}
extend<region r, T: Copy, I: Iterator<Item = read T from r>> Copied<region r, T, I> implements Iterator {
    type Item = T
    fn size_hint(): (usize, usize?) { self.iter.size_hint() }
    mut fn next(): T? {
        match take self.iter.next() {
            present(item) => present(*item),
            none => none
        }
    }
}
extend<B, I: Iterator, S, F: mut fn(mut S, take I.Item): B?> Scanned<B, I, S, F> implements Iterator {
    type Item = B
    fn size_hint(): (usize, usize?) { (0usize, self.iter.size_hint().1) }
    mut fn next(): B? {
        match take self.iter.next() {
            present(item) => self.f(mut self.state, take item),
            none => none
        }
    }
}
extend<U: OwnedIterable, O: Iterator<Item = U>> Flatten<U, O> implements Iterator {
    type Item = U.(OwnedIterable).Item
    fn size_hint(): (usize, usize?) {
        let front = match read self.front {
            present(inner) => inner.size_hint(),
            none => (0usize, present(0usize))
        }
        let back = match read self.back {
            present(inner) => inner.size_hint(),
            none => (0usize, present(0usize))
        }
        let outer = if self.outer_done {
            (0usize, present(0usize))
        } else { self.outer.size_hint() }
        let upper = match outer.1 {
            present(0usize) => match front.1 {
                present(a) => match back.1 {
                    present(b) => a.checked_add(b),
                    none => none
                },
                none => none
            },
            _ => none
        }
        (front.0.saturating_add(back.0), upper)
    }
    mut fn next(): U.(OwnedIterable).Item? {
        while true {
            match mut self.front {
                present(inner) => match take inner.next() {
                    present(item) => { return present(item) },
                    none => { self.front = none }
                },
                none => {}
            }
            if self.outer_done {
                match mut self.back {
                    present(inner) => match take inner.next() {
                        present(item) => { return present(item) },
                        none => { self.back = none; return none }
                    },
                    none => { return none }
                }
            }
            match take self.outer.next() {
                present(inner) => { self.front = present(U.(OwnedIterable).into_iter(take inner)) },
                none => { self.outer_done = true }
            }
        }
        none
    }
}
extend<U: OwnedIterable, O: Iterator<Item = U> + BidirectionalIterator> Flatten<U, O> implements BidirectionalIterator
where U.IntoIter: BidirectionalIterator {
    mut fn next_back(): U.(OwnedIterable).Item? {
        while true {
            match mut self.back {
                present(inner) => match take inner.next_back() {
                    present(item) => { return present(item) },
                    none => { self.back = none }
                },
                none => {}
            }
            if self.outer_done {
                match mut self.front {
                    present(inner) => match take inner.next_back() {
                        present(item) => { return present(item) },
                        none => { self.front = none; return none }
                    },
                    none => { return none }
                }
            }
            match take self.outer.next_back() {
                present(inner) => { self.back = present(U.(OwnedIterable).into_iter(take inner)) },
                none => { self.outer_done = true }
            }
        }
        none
    }
}

extend<I: ExactSizeIterator + BidirectionalIterator> Enumerated<I> implements BidirectionalIterator {
    mut fn next_back(): (usize, I.(Iterator).Item)? {
        match take self.iter.next_back() {
            present(item) => present((self.index + self.iter.len(), item)),
            none => none
        }
    }
}
extend<I: Iterator> Enumerated<I> implements Iterator {
    type Item = (usize, I.Item)
    fn size_hint(): (usize, usize?) { self.iter.size_hint() }
    mut fn next(): (usize, I.Item)? {
        match take self.iter.next() {
            present(item) => {
                let index = self.index
                self.index += 1usize
                present((index, item))
            },
            none => none
        }
    }
}

// Ends as soon as either side ends; the first side is polled first.
extend<A: ExactSizeIterator + BidirectionalIterator, B: ExactSizeIterator + BidirectionalIterator> Zipped<A, B> implements BidirectionalIterator {
    mut fn next_back(): (A.(Iterator).Item, B.(Iterator).Item)? {
        while self.first.len() > self.second.len() {
            match take self.first.next_back() {
                present(item) => {},
                none => { return none }
            }
        }
        while self.second.len() > self.first.len() {
            match take self.second.next_back() {
                present(item) => {},
                none => { return none }
            }
        }
        match take self.first.next_back() {
            present(left) => match take self.second.next_back() {
                present(right) => present((left, right)),
                none => none
            },
            none => none
        }
    }
}
extend<A: Iterator, B: Iterator> Zipped<A, B> implements Iterator {
    type Item = (A.Item, B.Item)
    fn size_hint(): (usize, usize?) {
        let first = self.first.size_hint()
        let second = self.second.size_hint()
        let lower = if first.0 < second.0 { first.0 } else { second.0 }
        let upper = match first.1 {
            present(a) => match second.1 {
                present(b) => present(if a < b { a } else { b }),
                none => present(a)
            },
            none => second.1
        }
        (lower, upper)
    }
    mut fn next(): (A.Item, B.Item)? {
        match take self.first.next() {
            present(left) => match take self.second.next() {
                present(right) => present((left, right)),
                none => none
            },
            none => none
        }
    }
}
extend<T, A: Iterator<Item = T>, B: Iterator<Item = T>> Chained<A, B> implements Iterator {
    type Item = T
    fn size_hint(): (usize, usize?) {
        let first = if self.first_live {
            self.first.size_hint()
        } else { (0usize, present(0usize)) }
        let second = match read self.second {
            present(rest) => rest.size_hint(),
            none => (0usize, present(0usize))
        }
        let upper = match first.1 {
            present(a) => match second.1 {
                present(b) => a.checked_add(b),
                none => none
            },
            none => none
        }
        (first.0.saturating_add(second.0), upper)
    }
    mut fn next(): T? {
        if self.first_live {
            match take self.first.next() {
                present(item) => { return present(item) },
                none => { self.first_live = false }
            }
        }
        match mut self.second {
            present(rest) => rest.next(),
            none => none
        }
    }
}
extend<T, A: Iterator<Item = T> + BidirectionalIterator, B: Iterator<Item = T> + BidirectionalIterator> Chained<A, B> implements BidirectionalIterator {
    mut fn next_back(): T? {
        match mut self.second {
            present(rest) => match take rest.next_back() {
                present(item) => { return present(item) },
                none => { self.second = none }
            },
            none => {}
        }
        if self.first_live {
            match take self.first.next_back() {
                present(item) => present(item),
                none => { self.first_live = false; none }
            }
        } else {
            none
        }
    }
}
extend<I: Iterator> Limited<I> implements Iterator {
    type Item = I.Item
    fn size_hint(): (usize, usize?) {
        let bounds = self.iter.size_hint()
        let lower = if bounds.0 < self.remaining { bounds.0 } else { self.remaining }
        let upper = match bounds.1 {
            present(count) => if count < self.remaining { count } else { self.remaining },
            none => self.remaining
        }
        (lower, present(upper))
    }
    mut fn next(): I.Item? {
        if self.remaining == 0usize { return none }
        self.remaining -= 1usize
        self.iter.next()
    }
}
extend<I: Iterator> Limited<I> {
    pub fn limit(): usize { self.remaining }
    pub mut fn set_limit(limit: usize): Unit { self.remaining = limit }
}
extend<I: ExactSizeIterator + BidirectionalIterator> Limited<I> implements BidirectionalIterator {
    mut fn next_back(): I.(Iterator).Item? {
        if self.remaining == 0usize { return none }
        while self.iter.len() > self.remaining { let _ = self.iter.next_back() }
        self.remaining -= 1usize
        self.iter.next_back()
    }
}
extend<I: ExactSizeIterator + BidirectionalIterator> Skipped<I> implements BidirectionalIterator {
    mut fn next_back(): I.(Iterator).Item? {
        if self.iter.len() > self.pending { self.iter.next_back() } else { none }
    }
}
extend<I: Iterator> Skipped<I> implements Iterator {
    type Item = I.Item
    fn size_hint(): (usize, usize?) {
        let bounds = self.iter.size_hint()
        let upper = match bounds.1 {
            present(count) => present(count.saturating_sub(self.pending)),
            none => none
        }
        (bounds.0.saturating_sub(self.pending), upper)
    }
    mut fn next(): I.Item? {
        if self.pending > 0usize {
            let count = self.pending
            self.pending = 0usize
            return self.iter.nth(count)
        }
        self.iter.next()
    }
}
extend<I: Iterator, F: mut fn(read I.Item): bool> TakenWhile<I, F> implements Iterator {
    type Item = I.Item
    fn size_hint(): (usize, usize?) {
        if self.done { (0usize, present(0usize)) }
        else { (0usize, self.iter.size_hint().1) }
    }
    mut fn next(): I.Item? {
        if self.done { return none }
        match take self.iter.next() {
            present(item) => {
                if self.test(read item) { return present(item) }
                self.done = true
                none
            },
            none => { self.done = true; none }
        }
    }
}
extend<I: Iterator, F: mut fn(read I.Item): bool> SkippedWhile<I, F> implements Iterator {
    type Item = I.Item
    fn size_hint(): (usize, usize?) {
        let bounds = self.iter.size_hint()
        (if self.started { bounds.0 } else { 0usize }, bounds.1)
    }
    mut fn next(): I.Item? {
        if self.started { return self.iter.next() }
        while true {
            match take self.iter.next() {
                present(item) => {
                    if !self.test(read item) {
                        self.started = true
                        return present(item)
                    }
                },
                none => { return none }
            }
        }
        none
    }
}

extend<I: ExactSizeIterator + BidirectionalIterator> Stepped<I> implements BidirectionalIterator {
    mut fn next_back(): I.(Iterator).Item? {
        let count = self.iter.len()
        if count == 0usize { return none }
        let trailing = if self.first {
            (count - 1usize) % self.step
        } else { count % self.step }
        self.iter.nth_back(trailing)
    }
}
fn stepped_count(count: usize, step: usize, first: bool): usize {
    count / step + if first && count % step != 0usize { 1usize } else { 0usize }
}
extend<I: Iterator> Stepped<I> implements Iterator {
    type Item = I.Item
    fn size_hint(): (usize, usize?) {
        let bounds = self.iter.size_hint()
        let upper = match bounds.1 {
            present(count) => present(stepped_count(count, self.step, self.first)),
            none => none
        }
        (stepped_count(bounds.0, self.step, self.first), upper)
    }
    mut fn next(): I.Item? {
        if self.first {
            self.first = false
            return self.iter.next()
        }
        self.iter.nth(self.step - 1usize)
    }
}
extend<I: Iterator, F: mut fn(read I.Item): Unit> Inspected<I, F> implements Iterator {
    type Item = I.Item
    fn size_hint(): (usize, usize?) { self.iter.size_hint() }
    mut fn next(): I.Item? {
        match take self.iter.next() {
            present(item) => { self.f(read item); present(item) },
            none => none
        }
    }
}
extend<I: Iterator + BidirectionalIterator, F: mut fn(read I.Item): Unit> Inspected<I, F> implements BidirectionalIterator {
    mut fn next_back(): I.Item? {
        match take self.iter.next_back() {
            present(item) => { self.f(read item); present(item) },
            none => none
        }
    }
}
extend<I: Iterator> Fused<I> implements Iterator {
    type Item = I.Item
    fn size_hint(): (usize, usize?) {
        if self.done { (0usize, present(0usize)) } else { self.iter.size_hint() }
    }
    mut fn next(): I.Item? {
        if self.done { return none }
        match take self.iter.next() {
            present(item) => present(item),
            none => { self.done = true; none }
        }
    }
}
extend<I: Iterator + BidirectionalIterator> Fused<I> implements BidirectionalIterator {
    mut fn next_back(): I.(Iterator).Item? {
        if self.done { return none }
        match take self.iter.next_back() {
            present(item) => present(item),
            none => { self.done = true; none }
        }
    }
}
extend<I: Iterator + Clone> Cycled<I> implements Iterator {
    type Item = I.Item
    fn size_hint(): (usize, usize?) {
        if self.done { return (0usize, present(0usize)) }
        let bounds = self.original.size_hint()
        if bounds.0 != 0usize { return (usize.MAX, none) }
        match bounds.1 {
            present(0usize) => (0usize, present(0usize)),
            _ => (0usize, none)
        }
    }
    mut fn next(): I.Item? {
        if self.done { return none }
        while true {
            match take self.iter.next() {
                present(item) => { self.yielded = true; return present(item) },
                none => {
                    if self.yielded {
                        self.iter = self.original.clone()
                        self.yielded = false
                    } else {
                        self.done = true
                        return none
                    }
                }
            }
        }
        none
    }
}
extend<I: Iterator + BidirectionalIterator> Reversed<I> implements Iterator {
    type Item = I.(Iterator).Item
    fn size_hint(): (usize, usize?) { self.iter.size_hint() }
    mut fn next(): I.(Iterator).Item? { self.iter.next_back() }
}
extend<I: Iterator + BidirectionalIterator> Reversed<I> implements BidirectionalIterator {
    mut fn next_back(): I.(Iterator).Item? { self.iter.next() }
}
extend<I: Iterator> Peekable<I> {
    pub mut fn peek(): (read I.Item from self)? {
        if !self.filled {
            self.slot = present(self.iter.next())
            self.filled = true
        }
        match self.slot {
            present(held) => match held { present(item) => present(read item), none => none },
            none => none
        }
    }
    pub mut fn peek_mut(): (mut I.Item from self)? {
        if !self.filled {
            self.slot = present(self.iter.next())
            self.filled = true
        }
        match mut self.slot {
            present(held) => match mut held {
                present(item) => present(mut item),
                none => none
            },
            none => none
        }
    }
    pub mut fn next_if<F: take fn(read I.Item): bool>(take test: F): I.Item? {
        match self.peek() {
            present(item) => if test(item) { self.next() } else { none },
            none => none
        }
    }
    pub mut fn next_if_eq(read expected: I.Item): I.Item? where I.Item: PartialEq {
        match self.peek() {
            present(item) => if item == expected { self.next() } else { none },
            none => none
        }
    }
    // Consumes the next item when `f` maps it to a value; on failure the
    // returned item is kept as the next item.
    pub mut fn next_if_map<R, F: take fn(take I.Item): R throws I.Item>(take f: F): R? {
        var callable = f
        let item = match take self.next() {
            present(item) => item,
            none => { return none }
        }
        match take capture callable(take item) {
            success(value) => present(value),
            failure(rest) => {
                self.slot = present(present(rest))
                self.filled = true
                none
            }
        }
    }
    // Consumes the next item when `f` yields a value for a mutable view of it.
    pub mut fn next_if_map_mut<R, F: take fn(mut I.Item): R?>(take f: F): R? {
        var callable = f
        if !self.filled {
            self.slot = present(self.iter.next())
            self.filled = true
        }
        let found = match mut self.slot {
            present(held) => match mut held {
                present(item) => callable(mut item),
                none => none
            },
            none => none
        }
        match take found {
            present(value) => { self.next(); present(value) },
            none => none
        }
    }
}
extend<I: Iterator> Peekable<I> implements Iterator {
    type Item = I.Item
    fn size_hint(): (usize, usize?) {
        let bounds = self.iter.size_hint()
        if !self.filled { return bounds }
        match read self.slot {
            present(held) => {
                if held.is_none() { return (0usize, present(0usize)) }
                let upper = match bounds.1 {
                    present(count) => count.checked_add(1usize),
                    none => none
                }
                (bounds.0.saturating_add(1usize), upper)
            },
            none => (0usize, present(0usize))
        }
    }
    mut fn next(): I.Item? {
        if self.filled {
            self.filled = false
            return match take self.slot.take_value() { present(held) => held, none => none }
        }
        self.iter.next()
    }
}
extend<I: Iterator + BidirectionalIterator> Peekable<I> implements BidirectionalIterator {
    mut fn next_back(): I.(Iterator).Item? {
        if self.filled {
            match read self.slot {
                present(held) => {
                    if held.is_none() {
                        self.filled = false
                        let _ = self.slot.take_value()
                        return none
                    }
                },
                none => { self.filled = false; return none }
            }
            match take self.iter.next_back() {
                present(item) => present(item),
                none => {
                    self.filled = false
                    match take self.slot.take_value() {
                        present(held) => held,
                        none => none
                    }
                }
            }
        } else {
            self.iter.next_back()
        }
    }
}
extend<T> Once<T> implements Iterator {
    type Item = T
    mut fn next(): T? { self.value.take_value() }
    fn size_hint(): (usize, usize?) {
        let count = if self.value.is_present() { 1usize } else { 0usize }
        (count, present(count))
    }
}
extend<T> Once<T> implements BidirectionalIterator {
    mut fn next_back(): T? { self.next() }
}
extend<T> Once<T> implements ExactSizeIterator {}
extend<T> Once<T> implements FusedIterator {}
extend<T, F: mut fn(): T> OnceWith<T, F> implements Iterator {
    type Item = T
    fn size_hint(): (usize, usize?) {
        let count = if self.f.is_present() { 1usize } else { 0usize }
        (count, present(count))
    }
    mut fn next(): T? {
        match take self.f.take_value() {
            present(make) => {
                var callable = make
                present(callable())
            },
            none => none
        }
    }
}
extend<T, F: mut fn(): T> OnceWith<T, F> implements BidirectionalIterator {
    mut fn next_back(): T? { self.next() }
}
extend<T, F: mut fn(): T> OnceWith<T, F> implements ExactSizeIterator {}
extend<T, F: mut fn(): T> OnceWith<T, F> implements FusedIterator {}
extend<T> Empty<T> implements Clone {
    fn clone(): Empty<T> { Empty(Phantom<T>()) }
}
extend<T> Empty<T> implements Iterator {
    type Item = T
    mut fn next(): T? { none }
    fn size_hint(): (usize, usize?) { (0usize, present(0usize)) }
}
extend<T> Empty<T> implements Default {
    static fn default(): Empty<T> { Empty(Phantom<T>()) }
}
extend<T> Empty<T> implements BidirectionalIterator {
    mut fn next_back(): T? { none }
}
extend<T> Empty<T> implements ExactSizeIterator {}
extend<T> Empty<T> implements FusedIterator {}
extend<T, F: mut fn(): T?> FromFn<T, F> implements Iterator {
    type Item = T
    mut fn next(): T? { self.f() }
}
extend<T, F: mut fn(): T> RepeatWith<T, F> implements Iterator {
    type Item = T
    fn size_hint(): (usize, usize?) { (usize.MAX, none) }
    mut fn next(): T? { present(self.f()) }
}
extend<T: Clone> Repeated<T> implements Iterator {
    type Item = T
    fn size_hint(): (usize, usize?) { (usize.MAX, none) }
    mut fn next(): T? { present(self.value.clone()) }
}
extend<T: Clone> Repeated<T> implements BidirectionalIterator {
    mut fn next_back(): T? { present(self.value.clone()) }
}
extend<T> RepeatN<T> implements Default {
    static fn default(): RepeatN<T> { RepeatN(none, 0usize) }
}
extend<T: Clone> RepeatN<T> implements Iterator {
    type Item = T
    fn size_hint(): (usize, usize?) {
        (self.remaining, present(self.remaining))
    }
    mut fn next(): T? {
        if self.remaining == 0usize { return none }
        let item = if self.remaining == 1usize {
            self.value.take_value()
        } else {
            match read self.value {
                present(value) => present(value.clone()),
                none => core.panic.panic("repeat_n iterator value invariant failed")
            }
        }
        self.remaining -= 1usize
        item
    }
}
extend<T: Clone> RepeatN<T> implements BidirectionalIterator {
    mut fn next_back(): T? { self.next() }
}
extend<T: Clone> RepeatN<T> implements ExactSizeIterator {}
extend<T: Clone> RepeatN<T> implements FusedIterator {}
extend<T, F: mut fn(read T): T?> Successors<T, F> implements Iterator {
    type Item = T
    fn size_hint(): (usize, usize?) {
        if self.current.is_present() { (1usize, none) } else { (0usize, present(0usize)) }
    }
    mut fn next(): T? {
        match take self.current.take_value() {
            present(value) => {
                self.current = self.step(read value)
                present(value)
            },
            none => none
        }
    }
}

extend<B, I: ExactSizeIterator, F: mut fn(take I.(Iterator).Item): B> Mapped<B, I, F> implements ExactSizeIterator {}
extend<B, I: FusedIterator, F: mut fn(take I.(Iterator).Item): B> Mapped<B, I, F> implements FusedIterator {}
extend<I: FusedIterator, F: mut fn(read I.(Iterator).Item): bool> Filtered<I, F> implements FusedIterator {}
extend<B, I: FusedIterator, F: mut fn(take I.(Iterator).Item): B?> FilterMapped<B, I, F> implements FusedIterator {}
extend<region r, T: Clone, I: ExactSizeIterator + Iterator<Item = read T from r>> Cloned<region r, T, I> implements ExactSizeIterator {}
extend<region r, T: Clone, I: FusedIterator + Iterator<Item = read T from r>> Cloned<region r, T, I> implements FusedIterator {}
extend<region r, T: Copy, I: ExactSizeIterator + Iterator<Item = read T from r>> Copied<region r, T, I> implements ExactSizeIterator {}
extend<region r, T: Copy, I: FusedIterator + Iterator<Item = read T from r>> Copied<region r, T, I> implements FusedIterator {}
extend<I: ExactSizeIterator> Enumerated<I> implements ExactSizeIterator {}
extend<I: FusedIterator> Enumerated<I> implements FusedIterator {}
extend<A: ExactSizeIterator, B: ExactSizeIterator> Zipped<A, B> implements ExactSizeIterator {}
extend<A: FusedIterator, B: FusedIterator> Zipped<A, B> implements FusedIterator {}
extend<T, A: FusedIterator + Iterator<Item = T>, B: FusedIterator + Iterator<Item = T>> Chained<A, B> implements FusedIterator {}
extend<I: ExactSizeIterator> Limited<I> implements ExactSizeIterator {}
extend<I: FusedIterator> Limited<I> implements FusedIterator {}
extend<I: ExactSizeIterator> Skipped<I> implements ExactSizeIterator {}
extend<I: FusedIterator> Skipped<I> implements FusedIterator {}
extend<I: FusedIterator, F: mut fn(read I.(Iterator).Item): bool> TakenWhile<I, F> implements FusedIterator {}
extend<I: FusedIterator, F: mut fn(read I.(Iterator).Item): bool> SkippedWhile<I, F> implements FusedIterator {}
extend<I: ExactSizeIterator> Stepped<I> implements ExactSizeIterator {}
extend<I: FusedIterator> Stepped<I> implements FusedIterator {}
extend<I: ExactSizeIterator, F: mut fn(read I.(Iterator).Item): Unit> Inspected<I, F> implements ExactSizeIterator {}
extend<I: FusedIterator, F: mut fn(read I.(Iterator).Item): Unit> Inspected<I, F> implements FusedIterator {}
extend<I: ExactSizeIterator> Fused<I> implements ExactSizeIterator {}
extend<I: Iterator> Fused<I> implements FusedIterator {}
extend<I: Iterator + Clone> Cycled<I> implements FusedIterator {}
extend<I: ExactSizeIterator + BidirectionalIterator> Reversed<I> implements ExactSizeIterator {}
extend<I: FusedIterator + BidirectionalIterator> Reversed<I> implements FusedIterator {}
extend<I: ExactSizeIterator> Peekable<I> implements ExactSizeIterator {}
extend<I: FusedIterator> Peekable<I> implements FusedIterator {}
extend<T, F: mut fn(): T> RepeatWith<T, F> implements FusedIterator {}
extend<T: Clone> Repeated<T> implements FusedIterator {}
extend<T, F: mut fn(read T): T?> Successors<T, F> implements FusedIterator {}
extend<U: OwnedIterable, O: FusedIterator + Iterator<Item = U>> Flatten<U, O> implements FusedIterator {}
extend<O: FusedIterator, U: OwnedIterable, F: mut fn(take O.(Iterator).Item): U> FlatMapped<O, U, F> implements FusedIterator {}

// Cloning preserves iterator position, buffered items and callable state.
extend<T: Clone> Once<T> implements Clone {
    fn clone(): Once<T> { Once(self.value.clone()) }
}
extend<T, F: Clone> OnceWith<T, F> implements Clone {
    fn clone(): OnceWith<T, F> { OnceWith(self.f.clone(), Phantom<T>()) }
}
extend<T, F: Clone> FromFn<T, F> implements Clone {
    fn clone(): FromFn<T, F> { FromFn(self.f.clone(), Phantom<T>()) }
}
extend<T, F: Clone> RepeatWith<T, F> implements Clone {
    fn clone(): RepeatWith<T, F> { RepeatWith(self.f.clone(), Phantom<T>()) }
}
extend<T: Clone> Repeated<T> implements Clone {
    fn clone(): Repeated<T> { Repeated(self.value.clone()) }
}
extend<T: Clone> RepeatN<T> implements Clone {
    fn clone(): RepeatN<T> { RepeatN(self.value.clone(), self.remaining) }
}
extend<T: Clone, F: Clone> Successors<T, F> implements Clone {
    fn clone(): Successors<T, F> { Successors(self.current.clone(), self.step.clone()) }
}
extend<B, I: Clone, S: Clone, F: Clone> Scanned<B, I, S, F> implements Clone {
    fn clone(): Scanned<B, I, S, F> {
        Scanned(self.iter.clone(), self.state.clone(), self.f.clone(), Phantom<B>())
    }
}
extend<B, I: Clone, F: Clone> Mapped<B, I, F> implements Clone {
    fn clone(): Mapped<B, I, F> { Mapped(self.iter.clone(), self.f.clone(), Phantom<B>()) }
}
extend<I: Clone, F: Clone> Filtered<I, F> implements Clone {
    fn clone(): Filtered<I, F> { Filtered(self.iter.clone(), self.test.clone()) }
}
extend<B, I: Clone, F: Clone> FilterMapped<B, I, F> implements Clone {
    fn clone(): FilterMapped<B, I, F> { FilterMapped(self.iter.clone(), self.f.clone(), Phantom<B>()) }
}
extend<B, I: Clone, F: Clone> MappedWhile<B, I, F> implements Clone {
    fn clone(): MappedWhile<B, I, F> { MappedWhile(self.iter.clone(), self.f.clone(), Phantom<B>()) }
}
extend<O: Clone, U: OwnedIterable, F: Clone> FlatMapped<O, U, F> implements Clone where U.IntoIter: Clone {
    fn clone(): FlatMapped<O, U, F> {
        FlatMapped(self.outer.clone(), self.front.clone(), self.back.clone(), self.outer_done, self.f.clone())
    }
}
extend<U: OwnedIterable, O: Iterator<Item = U> + Clone> Flatten<U, O> implements Clone where U.IntoIter: Clone {
    fn clone(): Flatten<U, O> {
        Flatten(self.outer.clone(), self.front.clone(), self.back.clone(), self.outer_done)
    }
}
extend<region r, T, I: Clone> Cloned<region r, T, I> implements Clone {
    fn clone(): Cloned<region r, T, I> { Cloned(self.iter.clone(), Phantom<T>()) }
}
extend<region r, T, I: Clone> Copied<region r, T, I> implements Clone {
    fn clone(): Copied<region r, T, I> { Copied(self.iter.clone(), Phantom<T>()) }
}
extend<I: Clone, F: Clone> TakenWhile<I, F> implements Clone {
    fn clone(): TakenWhile<I, F> { TakenWhile(self.iter.clone(), self.test.clone(), self.done) }
}
extend<I: Clone, F: Clone> SkippedWhile<I, F> implements Clone {
    fn clone(): SkippedWhile<I, F> { SkippedWhile(self.iter.clone(), self.test.clone(), self.started) }
}
extend<I: Clone, F: Clone> Inspected<I, F> implements Clone {
    fn clone(): Inspected<I, F> { Inspected(self.iter.clone(), self.f.clone()) }
}
extend<I: Clone> Cycled<I> implements Clone {
    fn clone(): Cycled<I> { Cycled(self.original.clone(), self.iter.clone(), self.yielded, self.done) }
}

extend<I: Iterator + Clone> Enumerated<I> implements Clone {
    fn clone(): Enumerated<I> { Enumerated(self.iter.clone(), self.index) }
}
extend<I: Iterator + Clone> Limited<I> implements Clone {
    fn clone(): Limited<I> { Limited(self.iter.clone(), self.remaining) }
}
extend<I: Iterator + Clone> Skipped<I> implements Clone {
    fn clone(): Skipped<I> { Skipped(self.iter.clone(), self.pending) }
}
extend<I: Iterator + Clone> Stepped<I> implements Clone {
    fn clone(): Stepped<I> { Stepped(self.iter.clone(), self.step, self.first) }
}
extend<I: Iterator + Clone> Fused<I> implements Clone {
    fn clone(): Fused<I> { Fused(self.iter.clone(), self.done) }
}
extend<I: Iterator + Clone> Reversed<I> implements Clone {
    fn clone(): Reversed<I> { Reversed(self.iter.clone()) }
}
extend<A: Iterator + Clone, B: Iterator + Clone> Zipped<A, B> implements Clone {
    fn clone(): Zipped<A, B> { Zipped(self.first.clone(), self.second.clone()) }
}
extend<A: Iterator + Clone, B: Iterator + Clone> Chained<A, B> implements Clone {
    fn clone(): Chained<A, B> {
        let second = match self.second {
            present(rest) => present(rest.clone()),
            none => none
        }
        Chained(self.first.clone(), second, self.first_live)
    }
}

extend<I: Iterator + Default> Enumerated<I> implements Default {
    static fn default(): Enumerated<I> { Enumerated(I.(Default).default(), 0usize) }
}
extend<I: Iterator + Default> Limited<I> implements Default {
    static fn default(): Limited<I> { Limited(I.(Default).default(), 0usize) }
}
extend<I: Iterator + Default> Skipped<I> implements Default {
    static fn default(): Skipped<I> { Skipped(I.(Default).default(), 0usize) }
}
extend<I: Iterator + Default> Fused<I> implements Default {
    static fn default(): Fused<I> { Fused(I.(Default).default(), false) }
}
extend<I: Iterator + Default> Reversed<I> implements Default {
    static fn default(): Reversed<I> { Reversed(I.(Default).default()) }
}
extend<region r, T, I: Iterator<Item = read T from r> + Default> Cloned<region r, T, I> implements Default {
    static fn default(): Cloned<region r, T, I> { Cloned(I.(Default).default(), Phantom<T>()) }
}
extend<region r, T: Copy, I: Iterator<Item = read T from r> + Default> Copied<region r, T, I> implements Default {
    static fn default(): Copied<region r, T, I> { Copied(I.(Default).default(), Phantom<T>()) }
}
extend<U: OwnedIterable, O: Iterator<Item = U> + Default> Flatten<U, O> implements Default {
    static fn default(): Flatten<U, O> { Flatten(O.(Default).default(), none, none, false) }
}
extend<I: Iterator + Default> Peekable<I> implements Default {
    static fn default(): Peekable<I> { Peekable(I.(Default).default(), none, false) }
}
extend<I: Iterator + Clone> Peekable<I> implements Clone where I.Item: Clone {
    fn clone(): Peekable<I> { Peekable(self.iter.clone(), self.slot.clone(), self.filled) }
}
extend<A: Iterator + Default, B: Iterator + Default> Zipped<A, B> implements Default {
    static fn default(): Zipped<A, B> { Zipped(A.(Default).default(), B.(Default).default()) }
}
extend<T, A: Iterator<Item = T> + Default, B: Iterator<Item = T> + Default> Chained<A, B> implements Default {
    static fn default(): Chained<A, B> { Chained(A.(Default).default(), present(B.(Default).default()), true) }
}

extend<A: Iterator + Debug, B: Iterator + Debug> Chained<A, B> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_three(mut f, "Chained", "first", read self.first, "second", read self.second, "first_live", read self.first_live)
    }
}
extend<region r, T, I: Iterator + Debug> Cloned<region r, T, I> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_one(mut f, "Cloned", "iter", read self.iter)
    }
}
extend<region r, T, I: Iterator + Debug> Copied<region r, T, I> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_one(mut f, "Copied", "iter", read self.iter)
    }
}
extend<I: Iterator + Debug> Enumerated<I> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_two(mut f, "Enumerated", "iter", read self.iter, "index", read self.index)
    }
}
extend<I: Iterator + Debug, F> Filtered<I, F> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_one(mut f, "Filtered", "iter", read self.iter)
    }
}
extend<B, I: Iterator + Debug, F> FilterMapped<B, I, F> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_one(mut f, "FilterMapped", "iter", read self.iter)
    }
}
extend<O: Iterator + Debug, U: OwnedIterable, F> FlatMapped<O, U, F> implements Debug where U.IntoIter: Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_four(mut f, "FlatMapped", "outer", read self.outer, "front", read self.front, "back", read self.back, "outer_done", read self.outer_done)
    }
}
extend<U: OwnedIterable, O: Iterator<Item = U> + Debug> Flatten<U, O> implements Debug where U.IntoIter: Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_four(mut f, "Flatten", "outer", read self.outer, "front", read self.front, "back", read self.back, "outer_done", read self.outer_done)
    }
}
extend<B, I: Iterator + Debug, F> Mapped<B, I, F> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_one(mut f, "Mapped", "iter", read self.iter)
    }
}
extend<I: Iterator + Debug> Peekable<I> implements Debug where I.Item: Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_three(mut f, "Peekable", "iter", read self.iter, "slot", read self.slot, "filled", read self.filled)
    }
}
extend<I: Iterator + BidirectionalIterator + Debug> Reversed<I> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_one(mut f, "Reversed", "iter", read self.iter)
    }
}
extend<I: Iterator + Debug> Skipped<I> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_two(mut f, "Skipped", "iter", read self.iter, "pending", read self.pending)
    }
}
extend<I: Iterator + Debug, F> SkippedWhile<I, F> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_two(mut f, "SkippedWhile", "iter", read self.iter, "started", read self.started)
    }
}
extend<I: Iterator + Debug> Fused<I> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_two(mut f, "Fused", "iter", read self.iter, "done", read self.done)
    }
}
extend<I: Debug> Cycled<I> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_four(mut f, "Cycled", "original", read self.original, "iter", read self.iter, "yielded", read self.yielded, "done", read self.done)
    }
}
extend<I: Iterator + Debug> Stepped<I> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_three(mut f, "Stepped", "iter", read self.iter, "step", read self.step, "first", read self.first)
    }
}
extend<I: Iterator + Debug> Limited<I> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_two(mut f, "Limited", "iter", read self.iter, "remaining", read self.remaining)
    }
}
extend<I: Iterator + Debug, F> TakenWhile<I, F> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_two(mut f, "TakenWhile", "iter", read self.iter, "done", read self.done)
    }
}
extend<I: Iterator + Debug, F> Inspected<I, F> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_one(mut f, "Inspected", "iter", read self.iter)
    }
}
extend<B, I: Iterator + Debug, F> MappedWhile<B, I, F> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_one(mut f, "MappedWhile", "iter", read self.iter)
    }
}
extend<B, I: Debug, S: Debug, F: Debug> Scanned<B, I, S, F> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        var debug = try f.debug_struct("Scanned")
        try debug.field("iter", self.iter)
        try debug.field("state", self.state)
        try debug.field("f", self.f)
        try debug.finish()
    }
}
extend<A: Iterator + Debug, B: Iterator + Debug> Zipped<A, B> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_two(mut f, "Zipped", "first", read self.first, "second", read self.second)
    }
}
extend<T: Debug> Once<T> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_one(mut f, "Once", "value", read self.value)
    }
}
extend<T, F: Debug> OnceWith<T, F> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_one(mut f, "OnceWith", "f", read self.f)
    }
}
extend<T: Debug> RepeatN<T> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_two(mut f, "RepeatN", "value", read self.value, "remaining", read self.remaining)
    }
}
extend<T> Empty<T> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error { try f.write_str("Empty") }
}
extend<T, F: Debug> FromFn<T, F> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_one(mut f, "FromFn", "f", read self.f)
    }
}
extend<T, F: Debug> RepeatWith<T, F> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_one(mut f, "RepeatWith", "f", read self.f)
    }
}
extend<T: Debug> Repeated<T> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_one(mut f, "Repeated", "value", read self.value)
    }
}
extend<T: Debug, F: Debug> Successors<T, F> implements Debug {
    fn fmt(mut f: Formatter): Unit throws Error {
        try debug_two(mut f, "Successors", "current", read self.current, "step", read self.step)
    }
}
