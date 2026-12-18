import core.future.{ Context, Future, Poll, noop_waker }

type Guard {
    log: ptr<mut i32>
    value: i32
    drop { unsafe { *self.log = *self.log + 1 } }
}

type Cursor<region r> { values: read [i32] from r; offset: usize }

type Yield { ready: bool; value: i32 }
extend Yield implements Future {
    type Output = i32
    fn poll(receiver take self: pinned mut Self, mut cx: Context): Poll<i32> {
        let me = unsafe { self.get_unchecked_mut() }
        if me.ready { Poll.Ready(me.value) } else {
            me.ready = true
            cx.waker().wake_by_ref()
            Poll.Pending
        }
    }
}

async fn optional_parameter(take value: Guard?): i32 {
    let result = await Yield(false, 10)
    match take value {
        present(guard) => guard.value + result,
        none => result
    }
}

async fn outcome_parameter(take value: Outcome<Guard, i32>): i32 {
    let result = await Yield(false, 10)
    match take value {
        success(guard) => guard.value + result,
        failure(error) => error + result
    }
}

async fn regional_parameter<region r>(take value: Cursor<region r>): i32 {
    let result = await Yield(false, 10)
    value.values[value.offset] + result
}

fn add_guard(take guard: Guard, value: i32): i32 { guard.value + value }
fn borrow_guard(read guard: Guard, value: i32): i32 { guard.value + value }

async fn owned_argument(log: ptr<mut i32>): i32 {
    add_guard(Guard(log, 11), await Yield(false, 10))
}

async fn borrowed_argument(log: ptr<mut i32>): i32 {
    let guard = Guard(log, 13)
    borrow_guard(read guard, await Yield(false, 10))
}

fn poll<F: Future<Output = i32>>(take future: F): i32 {
    let waker = noop_waker()
    var slot = core.pin.pin(future)
    var cx = Context.from_waker(read waker)
    let first = slot.as_mut().poll(mut cx)
    if let Poll.Ready(_) = first { return -1 }
    let second = slot.as_mut().poll(mut cx)
    match take second { Poll.Ready(value) => value, Poll.Pending => -2 }
}

fn main(): i32 {
    var dropped = 0
    {
        if poll(optional_parameter(present(Guard(core.ptr.from_mut(mut dropped), 5)))) != 15 { return 1 }
        if dropped != 1 { return 2 }
        if poll(optional_parameter(none)) != 10 { return 3 }
        if poll(outcome_parameter(success(Guard(core.ptr.from_mut(mut dropped), 7)))) != 17 { return 4 }
        if dropped != 2 { return 5 }
        if poll(outcome_parameter(failure(3))) != 13 { return 6 }
        let values = [9]
        if poll(regional_parameter(Cursor(read values, 0usize))) != 19 { return 8 }
        if poll(owned_argument(core.ptr.from_mut(mut dropped))) != 21 { return 9 }
        if dropped != 3 { return 10 }
        if poll(borrowed_argument(core.ptr.from_mut(mut dropped))) != 23 { return 11 }
        if dropped != 4 { return 12 }
    }
    if dropped != 4 { return 7 }
    0
}
