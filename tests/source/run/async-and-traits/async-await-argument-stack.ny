import core.future.{ Context, Future, Poll, noop_waker }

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

fn combine(first: i32, second: i32, third: i32): i32 {
    first * 100 + second * 10 + third
}

async fn in_first(): i32 { combine(await Yield(false, 1), 2, 3) }
async fn in_second(): i32 { combine(1, await Yield(false, 2), 3) }
async fn in_third(): i32 { combine(1, 2, await Yield(false, 3)) }
async fn named(): i32 { combine(first: 1, second: await Yield(false, 2), third: 3) }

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
    if poll(in_first()) != 123 { return 1 }
    if poll(in_second()) != 123 { return 2 }
    if poll(in_third()) != 123 { return 3 }
    if poll(named()) != 123 { return 4 }
    0
}
