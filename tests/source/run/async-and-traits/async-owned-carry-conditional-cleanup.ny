import core.future.{ Context, Future, Poll, noop_waker }

type Guard {
    log: ptr<mut i32>
    id: i32
    drop { unsafe { *self.log = *self.log * 10 + self.id } }
}

type Yield { ready: bool }
extend Yield implements Future {
    type Output = i32
    fn poll(receiver take self: pinned mut Self, mut cx: Context): Poll<i32> {
        let me = unsafe { self.get_unchecked_mut() }
        if me.ready { Poll.Ready(7) } else {
            me.ready = true
            cx.waker().wake_by_ref()
            Poll.Pending
        }
    }
}

async fn conditional(log: ptr<mut i32>, move: bool): i32 {
    let guard = Guard(log, 1)
    if move { let _ = take guard }
    await Yield(false)
}

async fn optional(log: ptr<mut i32>, move: bool): i32 {
    let guard = present(Guard(log, 2))
    if move { let _ = take guard }
    await Yield(false)
}

async fn parameter(take guard: Guard, move: bool): i32 {
    if move { let _ = take guard }
    await Yield(false)
}

async fn optional_parameter(take guard: Guard?, move: bool): i32 {
    if move { let _ = take guard }
    await Yield(false)
}

async fn repeated(log: ptr<mut i32>, move: bool): i32 {
    let guard = Guard(log, 3)
    if move { let _ = take guard }
    let first = await Yield(false)
    let second = await Yield(false)
    first + second
}

fn run<F: Future<Output = i32>>(take future: F, polls: i32): i32 {
    let waker = noop_waker()
    var slot = core.pin.pin(future)
    var cx = Context.from_waker(read waker)
    var left = polls
    while left > 0 {
        left = left - 1
        match take slot.as_mut().poll(mut cx) {
            Poll.Ready(value) => { return if left == polls - 1 { -1 } else { value } },
            Poll.Pending => {}
        }
    }
    0
}

fn main(): i32 {
    var log = 0
    if run(conditional(core.ptr.from_mut(mut log), false), 1) != 0 { return 1 }
    if log != 1 { return 2 }
    log = 0
    if run(conditional(core.ptr.from_mut(mut log), true), 1) != 0 { return 3 }
    if log != 1 { return 4 }
    log = 0
    if run(conditional(core.ptr.from_mut(mut log), false), 2) != 7 { return 5 }
    if log != 1 { return 6 }
    log = 0
    if run(conditional(core.ptr.from_mut(mut log), true), 2) != 7 { return 7 }
    if log != 1 { return 8 }
    log = 0
    if run(optional(core.ptr.from_mut(mut log), false), 1) != 0 { return 9 }
    if log != 2 { return 10 }
    log = 0
    if run(optional(core.ptr.from_mut(mut log), true), 1) != 0 { return 11 }
    if log != 2 { return 12 }
    log = 0
    if run(optional(core.ptr.from_mut(mut log), false), 2) != 7 { return 13 }
    if log != 2 { return 14 }
    log = 0
    if run(optional(core.ptr.from_mut(mut log), true), 2) != 7 { return 15 }
    if log != 2 { return 16 }
    log = 0
    if run(parameter(Guard(core.ptr.from_mut(mut log), 4), false), 0) != 0 { return 17 }
    if log != 4 { return 18 }
    log = 0
    if run(parameter(Guard(core.ptr.from_mut(mut log), 4), true), 1) != 0 { return 19 }
    if log != 4 { return 20 }
    log = 0
    if run(parameter(Guard(core.ptr.from_mut(mut log), 4), false), 2) != 7 { return 21 }
    if log != 4 { return 22 }
    log = 0
    if run(parameter(Guard(core.ptr.from_mut(mut log), 4), true), 2) != 7 { return 23 }
    if log != 4 { return 24 }
    log = 0
    if run(optional_parameter(present(Guard(core.ptr.from_mut(mut log), 5)), true), 1) != 0 { return 25 }
    if log != 5 { return 26 }
    log = 0
    if run(optional_parameter(present(Guard(core.ptr.from_mut(mut log), 5)), false), 2) != 7 { return 27 }
    if log != 5 { return 28 }
    log = 0
    if run(optional_parameter(none, true), 2) != 7 || log != 0 { return 29 }
    log = 0
    if run(repeated(core.ptr.from_mut(mut log), false), 2) != 0 { return 30 }
    if log != 3 { return 31 }
    log = 0
    if run(repeated(core.ptr.from_mut(mut log), true), 2) != 0 { return 32 }
    if log != 3 { return 33 }
    log = 0
    if run(repeated(core.ptr.from_mut(mut log), false), 4) != 14 { return 34 }
    if log != 3 { return 35 }
    log = 0
    if run(repeated(core.ptr.from_mut(mut log), true), 4) != 14 { return 36 }
    if log != 3 { return 37 }
    0
}
