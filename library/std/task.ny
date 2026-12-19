// Optional hosted executor for the `core.future` protocol: `block_on` and a
// single-threaded `Executor`. Nothing in `core` or `alloc` depends on it; a
// program may use any other executor that supplies a `Waker`.
//
// Wake protocol (S030): every poll gets a fresh `Waker` for its task. A wake
// that arrives while the task is being polled (wake-before-pending) or any
// number of repeated wakes coalesce into one queued re-poll, because the
// task's `queued` flag is cleared before the poll and set by the first wake.
// A task whose future returned `Ready` is removed from its slot, so a later
// wake finds nothing to poll: the executor never polls a completed future.
import super.sync.mutex
import super.sys
import super.time.{Duration, Instant}
import super.thread.{Brand, Within}
import alloc.arc
import alloc.arc.Shared
import alloc.boxed
import alloc.alloc.Global
import alloc.vec.List
import alloc.vec_deque.Deque
import core.future.{Future, Poll, Context, Waker, RawWaker, RawWakerVTable}
import core.clone.Clone
import core.convert.From
import core.panic.panic

extern "C" {
    unsafe fn nylon_rt_catch(context: ptr<mut u8>, body: extern "C" fn(ptr<mut u8>): Unit): i32;
}

// A task handle that can be woken from any thread. `me` is the Shared the waker
// owns, so the implementation can re-queue itself.
pub interface Wake: Sized {
    fn wake(read me: Shared<Self>): Unit;
}

fn waker_table<W: Wake + Transferable + Shareable + Static>(): RawWakerVTable {
    RawWakerVTable(waker_clone<W>, waker_wake<W>, waker_wake_by_ref<W>, waker_release<W>)
}

unsafe fn waker_clone<W: Wake + Transferable + Shareable + Static>(data: ptr<mut u8>): RawWaker {
    unsafe {
        let handle = data.cast<Shared<W>>()
        let dup = boxed.new((*handle).retain())
        let parts = dup.into_raw()
        RawWaker(parts.0.cast<u8>(), waker_table<W>())
    }
}
unsafe fn waker_wake<W: Wake + Transferable + Shareable + Static>(data: ptr<mut u8>): Unit {
    unsafe {
        let owned = boxed.from_raw_in(data.cast<Shared<W>>(), Global())
        owned.get().get().wake(owned.get())
    }
}
unsafe fn waker_wake_by_ref<W: Wake + Transferable + Shareable + Static>(data: ptr<mut u8>): Unit {
    unsafe {
        let handle = data.cast<Shared<W>>()
        (*handle).get().wake(read *handle)
    }
}
unsafe fn waker_release<W: Wake + Transferable + Shareable + Static>(data: ptr<mut u8>): Unit {
    unsafe { let _owned = boxed.from_raw_in(data.cast<Shared<W>>(), Global()) }
}

// A waker owning one reference to `handle`'s payload.
fn raw_waker_from_shared<W: Wake + Transferable + Shareable + Static>(read handle: Shared<W>): RawWaker {
    let dup = boxed.new(handle.retain())
    let parts = dup.into_raw()
    RawWaker(parts.0.cast<u8>(), waker_table<W>())
}

pub fn waker_from_shared<W: Wake + Transferable + Shareable + Static>(read handle: Shared<W>): Waker {
    unsafe { core.future.waker_from_raw(raw_waker_from_shared(handle)) }
}

extend<W: Wake + Transferable + Shareable + Static> RawWaker implements From<Shared<W>> {
    static fn from(take handle: Shared<W>): RawWaker {
        raw_waker_from_shared(read handle)
    }
}

extend<W: Wake + Transferable + Shareable + Static> Waker implements From<Shared<W>> {
    static fn from(take handle: Shared<W>): Waker { waker_from_shared(read handle) }
}

type Reactor {
    handle: ptr<mut u8>
    drop { unsafe { sys.nylon_rt_reactor_close(self.handle) } }
}
// The shim serializes operations; owners keep the handle live through each call.
unsafe extend Reactor implements Transferable {}
unsafe extend Reactor implements Shareable {}

fn new_reactor(): Shared<Reactor> {
    let reactor = unsafe { sys.nylon_rt_reactor_new() }
    if reactor == core.ptr.null_mut<u8>() {
        core.panic.panic("async reactor creation failed")
    }
    arc.new(Reactor(reactor))
}

// A latch that a waker sets and a blocked thread consumes.
type Signal {
    reactor: Shared<Reactor>
    set: mutex.Mutex<bool>
}
fn new_signal(): Signal { Signal(new_reactor(), mutex.new(false)) }

extend Signal implements Wake {
    fn wake(read me: Shared<Signal>): Unit {
        let locked = capture self.set.lock()
        var guard = match take locked { success(g) => g, failure(e) => e.into_inner() }
        *guard.get_mut() = true
        unsafe { sys.nylon_rt_reactor_wake(self.reactor.get().handle) }
    }
}
extend Signal {
    fn wait(): Unit {
        var waiting = true
        while waiting {
            {
                let locked = capture self.set.lock()
                var guard = match take locked { success(g) => g, failure(e) => e.into_inner() }
                if *guard.get() {
                    *guard.get_mut() = false
                    waiting = false
                }
            }
            if waiting && unsafe { sys.nylon_rt_reactor_wait(self.reactor.get().handle) } < 0 {
                core.panic.panic("async reactor wait failed")
            }
        }
    }
}
// Every executor waker retains the Signal Shared, which owns this reactor handle.
unsafe extend Signal implements Transferable {}
unsafe extend Signal implements Shareable {}

// Polls `future` on the calling thread, parking between wake-ups, until it is
// ready. The future is pinned in this frame and dropped before returning.
pub fn block_on<F: Future>(take future: F): F.Output {
    let signal = arc.new(new_signal())
    let waker = executor_waker(WakeTarget.Signal(signal.retain()))
    var pin_ = core.pin.pin(future)
    var result: F.Output? = none
    while result.is_none() {
        // A fresh Context per poll: the interface call conservatively ties the
        // pinned receiver's loan to the Context it was given.
        var cx = Context.from_waker(read waker)
        match take pin_.as_mut().poll(mut cx) {
            Poll.Ready(value) => { result = present(value) },
            Poll.Pending => { signal.get().wait() }
        }
    }
    result.or_panic()
}

// Pending exactly once, waking itself first so a poll loop reschedules it.
pub type YieldNow { yielded: bool }
pub fn yield_now(): YieldNow { YieldNow(false) }
extend YieldNow implements Future {
    type Output = Unit
    fn poll(receiver take self: pinned mut Self, mut cx: Context): Poll<Unit> {
        let me = unsafe { self.get_unchecked_mut() }
        if me.yielded { Poll.Ready(()) } else {
            me.yielded = true
            cx.waker().wake_by_ref()
            Poll.Pending
        }
    }
}

type Registration {
    reactor: Shared<Reactor>
    token: u64
    // Delivery consumes the waker, but cancellation still needs a live reactor.
    drop { unsafe { sys.nylon_rt_reactor_cancel(self.reactor.get().handle, self.token) } }
}

// Readiness is one-shot. After any wake this future completes and its caller
// retries the nonblocking operation; a spurious wake is therefore harmless.
pub type IoWait {
    fd: i32
    write: bool
    registration: Registration?
}

extend IoWait implements Future {
    type Output = i32
    fn poll(receiver take self: pinned mut Self, mut cx: Context): Poll<i32> {
        // These fields are address-independent; the pinned value is only
        // mutated in place and is never moved by this projection.
        let me = unsafe { self.get_unchecked_mut() }
        if me.registration.is_present() {
            me.registration = none
            return Poll.Ready(0)
        }
        let reactor = match take reactor_from_waker(read cx.waker()) {
            present(value) => value,
            none => { return Poll.Ready(-1) }
        }
        let raw = Waker.(Clone).clone(cx.waker()).into_raw()
        // The sys shim stores and invokes this owned, pointer-only callback;
        // cancellation invokes release instead, never both.
        let wake = unsafe {
            core.mem.transmute<extern "C" fn(ptr<mut u8>): Unit>(raw.vtable.wake)
        }
        let release = unsafe {
            core.mem.transmute<extern "C" fn(ptr<mut u8>): Unit>(raw.vtable.release)
        }
        let token = unsafe {
            sys.nylon_rt_reactor_watch(
                reactor.get().handle, me.fd, if me.write { 1 } else { 0 }, raw.data,
                wake, release
            )
        }
        if token == 0u64 {
            let error = sys.errno()
            unsafe { (raw.vtable.release)(raw.data) }
            return Poll.Ready(error)
        }
        me.registration = present(Registration(reactor, token))
        Poll.Pending
    }
}

// Registration owns only the reactor, never the task; cancellation is serialized.
unsafe extend IoWait implements Transferable {}
unsafe extend Sleep implements Transferable {}

pub fn readable(fd: i32): IoWait {
    IoWait(fd, false, none)
}
pub fn writable(fd: i32): IoWait {
    IoWait(fd, true, none)
}

// Timers are registered in the same reactor as descriptor readiness. The
// absolute remainder is recomputed after every wake, so unrelated wakes never
// make sleep return early and very long durations can be chunked by the shim.
pub type Sleep {
    remaining: Duration
    last: Instant
    started: bool
    registration: Registration?
}

extend Sleep implements Future {
    type Output = Unit
    fn poll(receiver take self: pinned mut Self, mut cx: Context): Poll<Unit> {
        // Sleep has no self-references; its pinned state is only mutated.
        let me = unsafe { self.get_unchecked_mut() }
        let now = super.time.now()
        if me.started {
            me.remaining = me.remaining.saturating_sub(now.duration_since(me.last))
        } else {
            me.started = true
        }
        me.registration = none
        if me.remaining.is_zero() { return Poll.Ready(()) }
        let reactor = match take reactor_from_waker(read cx.waker()) {
            present(value) => value,
            none => core.panic.panic("sleep requires the std.task executor")
        }
        let raw = Waker.(Clone).clone(cx.waker()).into_raw()
        let wake = unsafe {
            core.mem.transmute<extern "C" fn(ptr<mut u8>): Unit>(raw.vtable.wake)
        }
        let release = unsafe {
            core.mem.transmute<extern "C" fn(ptr<mut u8>): Unit>(raw.vtable.release)
        }
        let token = unsafe {
            sys.nylon_rt_reactor_timer(
                reactor.get().handle, me.remaining.as_secs(), me.remaining.subsec_nanos(), raw.data,
                wake, release
            )
        }
        if token == 0u64 {
            unsafe { (raw.vtable.release)(raw.data) }
            core.panic.panic("async reactor timer registration failed")
        }
        me.last = now
        me.registration = present(Registration(reactor, token))
        Poll.Pending
    }
}

pub fn sleep(duration: Duration): Sleep {
    Sleep(duration, super.time.now(), false, none)
}

/// A completed operation keeps its original output, including any failure.
pub enum Timed<T> { Completed(T), Expired }

pub type Timeout<F> {
    operation: F
    timer: Sleep
}

extend<F: Future> Timeout<F> implements Future {
    type Output = Timed<F.Output>
    fn poll(receiver take self: pinned mut Self, mut cx: Context): Poll<Timed<F.Output>> {
        // Both fields remain pinned until destruction. Never move the loser.
        let me = unsafe { self.get_unchecked_mut() }
        let operation = unsafe {
            core.pin.Pin.new_unchecked(mut me.operation).poll(mut cx)
        }
        match take operation {
            Poll.Ready(value) => { return Poll.Ready(Timed.Completed(value)) },
            Poll.Pending => {}
        }
        let timer = unsafe {
            core.pin.Pin.new_unchecked(mut me.timer).poll(mut cx)
        }
        match take timer {
            Poll.Ready(_) => Poll.Ready(Timed.Expired),
            Poll.Pending => Poll.Pending
        }
    }
}

/// Race an operation against a duration starting on the first pending poll.
/// The operation wins ties, even for a zero duration. Polling is cooperative.
/// Dropping the wrapper after completion or cancellation drops both futures
/// in place. Pending socket and timer registrations unregister on drop.
pub fn timeout<F: Future>(take operation: F, duration: Duration): Timeout<F> {
    Timeout(operation, sleep(duration))
}

// The result is independent of task/waker lifetime. Status is protected by
// the mutex: 0 running, 1 ready, 2 cancelled, 3 panicked.
type ResultState<T> { value: T?; status: u8; code: i32 }
type ResultSlot<T> { state: mutex.Mutex<ResultState<T>> }
unsafe extend<T: Transferable> ResultSlot<T> implements Transferable {}
unsafe extend<T: Transferable> ResultSlot<T> implements Shareable {}

pub enum JoinError { Cancelled; Panicked(i32) }

type Packet<F, T> { future: F; result: Shared<ResultSlot<T>> }

type ErasedReport {
    data: ptr<mut u8>
    fail: fn(ptr<mut u8>, i32): Unit
    release: fn(ptr<mut u8>): Unit
    drop { (self.release)(self.data) }
}

// The packet stays at one address until release, including through unwind.
type ErasedFuture {
    data: ptr<mut u8>
    poll: fn(ptr<mut u8>, ptr<mut u8>): bool
    release: fn(ptr<mut u8>): Unit
    report: ErasedReport?
    drop { (self.release)(self.data) }
}

fn poll_erased<T, F: Future<Output = T>>(data: ptr<mut u8>, waker_slot: ptr<mut u8>): bool {
    // The caller owns the Waker for the whole call.
    unsafe { poll_packet<T, F>(data, read *waker_slot.cast<Waker>()) }
}
fn poll_packet<T, F: Future<Output = T>>(data: ptr<mut u8>, read waker: Waker): bool {
    var cx = Context.from_waker(waker)
    let packet = data.cast<Packet<F, T>>()
    let polled = unsafe { core.pin.Pin.new_unchecked(mut (*packet).future).poll(mut cx) }
    match take polled {
        Poll.Ready(value) => {
            let locked = capture unsafe { (*packet).result.get().state.lock() }
            var guard = match take locked { success(g) => g, failure(e) => e.into_inner() }
            guard.get_mut().value = present(value)
            guard.get_mut().status = 1u8
            true
        },
        Poll.Pending => false
    }
}
fn fail_erased<T>(data: ptr<mut u8>, code: i32): Unit {
    let result = data.cast<Shared<ResultSlot<T>>>()
    let locked = capture unsafe { (*result).get().state.lock() }
    var guard = match take locked { success(g) => g, failure(e) => e.into_inner() }
    guard.get_mut().status = if code == 0 { 2u8 } else { 3u8 }
    guard.get_mut().code = code
}
fn release_report<T>(data: ptr<mut u8>): Unit {
    unsafe { let _owner = boxed.from_raw_in(data.cast<Shared<ResultSlot<T>>>(), Global()) }
}
fn release_erased<T, F>(data: ptr<mut u8>): Unit {
    unsafe { let _owned = boxed.from_raw_in(data.cast<Packet<F, T>>(), Global()) }
}

type PollCall { future: ptr<mut ErasedFuture>; waker: ptr<mut Waker>; ready: bool }
fn poll_call(raw: ptr<mut u8>): Unit {
    unsafe {
        let call = raw.cast<PollCall>()
        let future = (*call).future
        (*call).ready = ((*future).poll)((*future).data, (*call).waker.cast<u8>())
    }
}

type DisposeCall { future: ErasedFuture? }
fn dispose_call(raw: ptr<mut u8>): Unit {
    unsafe {
        let call = raw.cast<DisposeCall>()
        let _future = (*call).future.take_value()
    }
}

// Task poll and destruction panics are isolated at the same runtime boundary
// as thread bodies. A second panic while handling the first is fatal.
fn dispose(take future: ErasedFuture, code: i32, cancelled: bool): Unit {
    var owner = future
    let report = owner.report.take_value().or_panic()
    var call = DisposeCall(present(owner))
    let action: fn(ptr<mut u8>): Unit = dispose_call
    let body = unsafe { core.mem.transmute<extern "C" fn(ptr<mut u8>): Unit>(action) }
    let drop_code = unsafe { nylon_rt_catch(core.ptr.from_mut(call).cast<u8>(), body) }
    if code != 0 && drop_code != 0 { core.intrinsics.abort() }
    if drop_code != 0 { (report.fail)(report.data, drop_code) }
    else if code != 0 { (report.fail)(report.data, code) }
    else if cancelled { (report.fail)(report.data, 0) }
}

// The queue holds raw Heap<Shared<Task>> pointers: the Task -> ExecutorShared -> queue ->
// Task type cycle is otherwise beyond region inference.
fn leak_task(take task: Shared<Task>): ptr<mut u8> { boxed.new(take task).into_raw().0.cast<u8>() }
fn reclaim_task(raw: ptr<mut u8>): Shared<Task> {
    unsafe { boxed.from_raw_in(raw.cast<Shared<Task>>(), Global()).into_inner() }
}

type ExecutorShared {
    queue: mutex.Mutex<Queue>
    reactor: Shared<Reactor>
    live: core.sync.atomic.AtomicUsize
    polling: core.sync.atomic.AtomicBool
}
type Queue { items: Deque<ptr<mut u8>>; closed: bool }
type Task {
    future: mutex.Mutex<ErasedFuture?>
    queued: core.sync.atomic.AtomicBool
    active: core.sync.atomic.AtomicBool
    finished: core.sync.atomic.AtomicBool
    finalizing: core.sync.atomic.AtomicBool
    polling: core.sync.atomic.AtomicBool
    cancel_requested: core.sync.atomic.AtomicBool
    hub: Shared<ExecutorShared>
}

enum WakeTarget { Task(Shared<Task>); Signal(Shared<Signal>) }
type ExecutorWake {
    target: WakeTarget
}

// Wakers and registrations independently retain the reactor, not each other.
unsafe extend WakeTarget implements Transferable {}
unsafe extend WakeTarget implements Shareable {}
unsafe extend ExecutorWake implements Transferable {}
unsafe extend ExecutorWake implements Shareable {}

extend ExecutorWake implements Wake {
    fn wake(read me: Shared<ExecutorWake>): Unit {
        match self.target {
            WakeTarget.Task(task) => task.get().wake(read task),
            WakeTarget.Signal(signal) => signal.get().wake(read signal)
        }
    }
}

fn executor_waker(take target: WakeTarget): Waker {
    let handle = arc.new(ExecutorWake(target))
    waker_from_shared(read handle)
}

fn reactor_from_waker(read waker: Waker): Shared<Reactor>? {
    if waker.uses_vtable(waker_table<ScopeWake>()) {
        let parent = unsafe {
            (*waker.data().cast<Shared<ScopeWake>>()).get().parent_waker()
        }
        return match take parent {
            present(waker) => reactor_from_waker(read waker),
            none => none
        }
    }
    if !waker.uses_vtable(waker_table<ExecutorWake>()) { return none }
    // The exact executor vtable identifies data as its heap ExecutorShared payload.
    unsafe {
        match (*waker.data().cast<Shared<ExecutorWake>>()).get().target {
            WakeTarget.Task(task) => present(task.get().hub.get().reactor.retain()),
            WakeTarget.Signal(signal) => present(signal.get().reactor.retain())
        }
    }
}

// The executor and handles cannot cross threads. Its registry owns every
// active task until the unique poll has returned and the future and erased
// result report have been removed. The scoped entry additionally proves that
// every input and output region outlives the scope. A foreign waker owns an
// Shared<Task> but only takes the queue lock: it never dereferences the erased
// payload. The queue lock orders close/finish against enqueue, and the atomic
// flags publish completion to handles. Thus a wake retained after scope exit
// can retain metadata but cannot touch borrowed storage.
// The retained ExecutorShared reference also keeps its C reactor handle alive until
// the last executor, task, and executor waker has been dropped.
unsafe extend ExecutorShared implements Transferable {}
unsafe extend ExecutorShared implements Shareable {}
unsafe extend Task implements Transferable {}
unsafe extend Task implements Shareable {}

extend Task implements Wake {
    fn wake(read me: Shared<Task>): Unit {
        let hub = self.hub.get()
        let locked = capture hub.queue.lock()
        var guard = match take locked { success(g) => g, failure(e) => e.into_inner() }
        if !guard.get().closed && self.active.load(core.sync.atomic.Ordering.Acquire) &&
           !self.queued.swap(true, core.sync.atomic.Ordering.AcqRel) {
            guard.get_mut().items.push_back(leak_task(me.retain()))
            unsafe { sys.nylon_rt_reactor_wake(hub.reactor.get().handle) }
        }
    }
}

// Registry ownership is independent of both a handle and queued wakes.
// Finished registrations are swept after driving the executor and amortized
// across spawns. Handles and foreign wakers retain their own metadata owners.
pub type Executor {
    hub: Shared<ExecutorShared>
    tasks: core.cell.UnsafeCell<List<ptr<mut u8>>>
    drop {
        let _cancel = CancelRest(self.tasks.get())
        let hub = self.hub.get()
        {
            let locked = capture hub.queue.lock()
            var guard = match take locked { success(g) => g, failure(e) => e.into_inner() }
            guard.get_mut().closed = true
        }
        unsafe { sys.nylon_rt_reactor_wake(hub.reactor.get().handle) }
        var more = true
        while more {
            match take next_task(hub, false) {
                present(task) => {},
                none => { more = false }
            }
        }
    }
}
extend Executor not Transferable
extend Executor not Shareable

// The nested guard continues cancelling the remaining registrations if a
// future destructor unwinds. A second panic during unwinding aborts.
type CancelRest {
    tasks: ptr<mut List<ptr<mut u8>>>
    drop {
        let remaining = CancelRest(self.tasks)
        var more = true
        while more {
            let next = unsafe { (*self.tasks).pop() }
            match take next {
                present(raw) => {
                    let task = reclaim_task(raw)
                    cancel(read task)
                },
                none => { more = false }
            }
        }
        core.mem.forget(take remaining)
    }
}

pub fn executor(): Executor {
    let queue = Queue(alloc.vec_deque.new<ptr<mut u8>>(), false)
    Executor(arc.new(ExecutorShared(mutex.new(take queue), new_reactor(),
                             core.sync.atomic.AtomicUsize.new(0usize),
                             core.sync.atomic.AtomicBool.new(false))),
             core.cell.UnsafeCell.new(alloc.vec.new<ptr<mut u8>>()))
}

fn erase<T, F: Future<Output = T>>(take future: F, take result: Shared<ResultSlot<T>>): ErasedFuture {
    let report = boxed.new(result.retain()).into_raw()
    let storage = boxed.new(Packet(future, result)).into_raw()
    ErasedFuture(storage.0.cast<u8>(), poll_erased<T, F>, release_erased<T, F>,
                 present(ErasedReport(report.0.cast<u8>(), fail_erased<T>, release_report<T>)))
}
fn new_task(take erased: ErasedFuture, take hub: Shared<ExecutorShared>): Shared<Task> {
    arc.new(Task(mutex.new(present(erased)), core.sync.atomic.AtomicBool.new(false),
                  core.sync.atomic.AtomicBool.new(true),
                  core.sync.atomic.AtomicBool.new(false),
                  core.sync.atomic.AtomicBool.new(false),
                  core.sync.atomic.AtomicBool.new(false),
                  core.sync.atomic.AtomicBool.new(false), hub))
}

extend Executor {
    fn reap_finished(): Unit {
        // Only the executor thread mutates this registry. A finished task has
        // disposed its erased payload; releasing this owner cannot run user code.
        unsafe {
            var i = 0usize
            while i < (*self.tasks.get()).len() {
                let raw = (*self.tasks.get())[i]
                if (*raw.cast<Shared<Task>>()).get().finished.load(core.sync.atomic.Ordering.Acquire) {
                    let removed = (*self.tasks.get()).swap_remove(i)
                    let _owner = reclaim_task(removed)
                } else { i += 1usize }
            }
        }
    }

    // Private callers must require either Transferable + Static or Within
    // bounds, and must retain the registration until destruction completes.
    fn spawn_inner<T, F: Future<Output = T>>(take future: F): JoinHandle<T> {
        let registrations = unsafe { (*self.tasks.get()).len() }
        if registrations > 64usize && registrations / 2usize >= self.pending() {
            self.reap_finished()
        }
        {
            let locked = capture self.hub.get().queue.lock()
            let guard = match take locked { success(g) => g, failure(e) => e.into_inner() }
            if guard.get().closed { panic("cannot spawn on a closed executor") }
        }
        let result = arc.new(ResultSlot(mutex.new(ResultState<T>(none, 0u8, 0))))
        let task = new_task(erase(take future, result.retain()), self.hub.retain())
        unsafe { (*self.tasks.get()).push(leak_task(task.retain())) }
        let old = self.hub.get().live.fetch_add(1usize, core.sync.atomic.Ordering.AcqRel)
        if old == 0xffffffffffffffffusize { core.intrinsics.abort() }
        task.get().wake(read task)
        JoinHandle(task, result)
    }

    // Owned tasks and their results must be safe to retain independently.
    pub fn spawn<T: Transferable + Static, F: Future<Output = T> + Transferable + Static>(take future: F): JoinHandle<T> {
        self.spawn_inner(take future)
    }

    // Number of spawned futures that have not completed.
    pub fn pending(): usize { self.hub.get().live.load(core.sync.atomic.Ordering.Acquire) }

    // Runs until every spawned future has completed, blocking while tasks wait
    // for a wake. Re-entering this executor from one of its task polls panics.
    pub fn run(): Unit {
        if self.hub.get().polling.load(core.sync.atomic.Ordering.Acquire) {
            panic("cannot run an active executor from one of its tasks")
        }
        var finished = false
        while !finished {
            match take next_task(self.hub.get(), true) {
                present(task) => { let _polled = poll_task(take task) },
                none => { finished = true }
            }
        }
        self.reap_finished()
    }

    // Polls every task that is currently ready, including tasks woken while
    // running, without blocking. Returns the number of polls performed.
    // Re-entering this executor from one of its task polls panics.
    pub fn run_until_stalled(): usize {
        if self.hub.get().polling.load(core.sync.atomic.Ordering.Acquire) {
            panic("cannot run an active executor from one of its tasks")
        }
        var polls = 0usize
        var finished = false
        while !finished {
            match take next_task(self.hub.get(), false) {
                present(task) => { if poll_task(take task) { polls += 1usize } },
                none => { finished = true }
            }
        }
        self.reap_finished()
        polls
    }
}

fn next_task(read hub: ExecutorShared, block: bool): Shared<Task>? {
    loop {
        var next: ptr<mut u8>? = none
        var closed = false
        {
            let locked = capture hub.queue.lock()
            var guard = match take locked { success(g) => g, failure(e) => e.into_inner() }
            next = guard.get_mut().items.pop_front()
            closed = guard.get().closed
        }
        match take next {
            present(raw) => { return present(reclaim_task(raw)) },
            none => {}
        }
        if !block || closed ||
           hub.live.load(core.sync.atomic.Ordering.Acquire) == 0usize {
            return none
        }
        if unsafe { sys.nylon_rt_reactor_wait(hub.reactor.get().handle) } < 0 {
            core.panic.panic("async reactor wait failed")
        }
    }
}

// Lock order is future then queue. Wake takes only queue; the queue lock
// serializes close/completion against enqueue. Drop payloads after unlocking.
fn finish_task(read task: Shared<Task>): Unit {
    let hub = task.get().hub.get()
    let locked = capture hub.queue.lock()
    var guard = match take locked { success(g) => g, failure(e) => e.into_inner() }
    task.get().finalizing.store(true, core.sync.atomic.Ordering.Release)
    task.get().active.store(false, core.sync.atomic.Ordering.Release)
    let _old = hub.live.fetch_sub(1usize, core.sync.atomic.Ordering.AcqRel)
    unsafe { sys.nylon_rt_reactor_wake(hub.reactor.get().handle) }
}

fn cancel(read task: Shared<Task>): Unit {
    // A task can drop its own local handle during poll. Its payload cannot be
    // destroyed until that exclusive poll has returned.
    if task.get().polling.load(core.sync.atomic.Ordering.Acquire) {
        task.get().cancel_requested.store(true, core.sync.atomic.Ordering.Release)
        return ()
    }
    var removed: ErasedFuture? = none
    {
        let locked = capture task.get().future.lock()
        var guard = match take locked { success(g) => g, failure(e) => e.into_inner() }
        var active = false
        match mut guard.get_mut() {
            present(slot) => { active = true },
            none => {}
        }
        if active {
            removed = guard.get_mut().take_value()
            finish_task(task)
        }
    }
    match take removed {
        present(future) => {
            dispose(take future, 0, true)
            task.get().finished.store(true, core.sync.atomic.Ordering.Release)
            task.get().finalizing.store(false, core.sync.atomic.Ordering.Release)
        },
        none => {}
    }
}

fn poll_task(take task: Shared<Task>): bool {
    task.get().queued.store(false, core.sync.atomic.Ordering.Release)
    var waker = executor_waker(WakeTarget.Task(task.retain()))
    var removed: ErasedFuture? = none
    var panic_code = 0
    var cancelled = false
    var polled = false
    {
        let locked = capture task.get().future.lock()
        var guard = match take locked { success(g) => g, failure(e) => e.into_inner() }
        var finished = false
        match mut guard.get_mut() {
            present(slot) => {
                polled = true
                var call = PollCall(core.ptr.from_mut(slot), core.ptr.from_mut(waker), false)
                task.get().polling.store(true, core.sync.atomic.Ordering.Release)
                task.get().hub.get().polling.store(true, core.sync.atomic.Ordering.Release)
                let action: fn(ptr<mut u8>): Unit = poll_call
                let body = unsafe { core.mem.transmute<extern "C" fn(ptr<mut u8>): Unit>(action) }
                let code = unsafe { nylon_rt_catch(core.ptr.from_mut(call).cast<u8>(), body) }
                task.get().hub.get().polling.store(false, core.sync.atomic.Ordering.Release)
                task.get().polling.store(false, core.sync.atomic.Ordering.Release)
                cancelled = task.get().cancel_requested.load(core.sync.atomic.Ordering.Acquire)
                if code != 0 { panic_code = code; finished = true } else { finished = call.ready || cancelled }
            },
            none => {}
        }
        if finished {
            removed = guard.get_mut().take_value()
            finish_task(read task)
        }
    }
    match take removed {
        present(future) => {
            dispose(take future, panic_code, cancelled)
            task.get().finished.store(true, core.sync.atomic.Ordering.Release)
            task.get().finalizing.store(false, core.sync.atomic.Ordering.Release)
        },
        none => {}
    }
    polled
}

// Handles are local to the executor thread. Forgetting one leaks its reference,
// but does not remove the executor's registration or permit a scoped escape.
pub type JoinHandle<T> {
    task: Shared<Task>
    result: Shared<ResultSlot<T>>
    drop { cancel(read self.task) }
}
extend<T> JoinHandle<T> not Transferable
extend<T> JoinHandle<T> not Shareable

extend<T> JoinHandle<T> {
    pub fn abort(): Unit { cancel(read self.task) }
    pub fn is_finished(): bool { self.task.get().finished.load(core.sync.atomic.Ordering.Acquire) }

    // Drives this executor until the task completes or has been cancelled.
    pub take fn join(): T throws JoinError {
        if !self.is_finished() &&
           (self.task.get().finalizing.load(core.sync.atomic.Ordering.Acquire) ||
            self.task.get().hub.get().polling.load(core.sync.atomic.Ordering.Acquire)) {
            panic("cannot join an active executor from one of its tasks")
        }
        while !self.is_finished() {
            match take next_task(self.task.get().hub.get(), true) {
                present(task) => { let _polled = poll_task(take task) },
                none => { break }
            }
        }
        let locked = capture self.result.get().state.lock()
        var guard = match take locked { success(g) => g, failure(e) => e.into_inner() }
        let status = guard.get().status
        if status == 1u8 { return guard.get_mut().value.take_value().or_panic() }
        if status == 3u8 { throw JoinError.Panicked(guard.get().code) }
        throw JoinError.Cancelled
    }
}

// A synchronous, local scope executes ready child polls before returning and
// cancels suspended children. No poll can remain active after scope returns.
pub type Scope<region s> {
    executor: Executor
    brand: core.cell.Cell<Brand<region s>>
}
extend<region s> Scope<region s> not Transferable
extend<region s> Scope<region s> not Shareable

extend<region s> Scope<region s> {
    pub fn spawn<T: Within<region s>, F: Future<Output = T> + Within<region s>>(receiver read self: Scope<region s> from s, take future: F): JoinHandle<T> {
        self.executor.spawn_inner(take future)
    }
}

pub fn scope<R, F: for<region s> take fn(read Scope<region s> from s): R>(take f: F): R {
    let state = Scope(executor(), core.cell.Cell.new(Brand(0u8)))
    let result = f(read state)
    let _polls = state.executor.run_until_stalled()
    result
}

// Scope wakeups retain only this independent metadata and the caller's waker.
// In particular they never own a pointer to a scope or to a child allocation.
type ScopeWake {
    ready: core.sync.atomic.AtomicBool
    parent: mutex.Mutex<Waker?>
}
unsafe extend ScopeWake implements Transferable {}
unsafe extend ScopeWake implements Shareable {}

extend ScopeWake {
    fn parent_waker(): Waker? {
        let locked = capture self.parent.lock()
        let guard = match take locked { success(g) => g, failure(e) => e.into_inner() }
        match guard.get() {
            present(waker) => present(waker.clone()),
            none => none
        }
    }

    fn set_parent(read waker: Waker): Unit {
        let locked = capture self.parent.lock()
        var guard = match take locked { success(g) => g, failure(e) => e.into_inner() }
        *guard.get_mut() = present(waker.clone())
    }

    fn close(): Unit {
        let locked = capture self.parent.lock()
        var guard = match take locked { success(g) => g, failure(e) => e.into_inner() }
        *guard.get_mut() = none
    }
}

extend ScopeWake implements Wake {
    fn wake(read me: Shared<ScopeWake>): Unit {
        self.ready.store(true, core.sync.atomic.Ordering.Release)
        // Never invoke an arbitrary parent waker while holding the mutex: it
        // can wake recursively or arrange a poll on another thread.
        match take self.parent_waker() {
            present(parent) => parent.wake(),
            none => {}
        }
    }
}

type ScopedPacket<T, F> { future: F; result: Shared<ResultSlot<T>> }

// Every allocation is pinned separately. The invariant brand and the Within
// bounds on registration keep the erased future and its output within s.
type ScopedFuture<region s> {
    data: ptr<mut u8>
    poll: fn(ptr<mut u8>, ptr<mut u8>): bool
    release: fn(ptr<mut u8>): Unit
    brand: core.cell.Cell<Brand<region s>>
    drop { (self.release)(self.data) }
}

fn poll_scoped<T, F: Future<Output = T>>(data: ptr<mut u8>, context: ptr<mut u8>): bool {
    let packet = data.cast<ScopedPacket<T, F>>()
    // The parent poll exclusively owns the packet until this call returns.
    // The Context is live for this call and a child may retain only its
    // owned waker, not the Context pointer.
    let cx = unsafe { mut *context.cast<Context>() }
    let polled = unsafe {
        core.pin.Pin.new_unchecked(mut (*packet).future).poll(mut *cx)
    }
    match take polled {
        Poll.Ready(value) => {
            let locked = capture unsafe { (*packet).result.get().state.lock() }
            var guard = match take locked { success(g) => g, failure(e) => e.into_inner() }
            guard.get_mut().value = present(value)
            guard.get_mut().status = 1u8
            true
        },
        Poll.Pending => false
    }
}

fn release_scoped<T, F>(data: ptr<mut u8>): Unit {
    let packet = data.cast<ScopedPacket<T, F>>()
    {
        let locked = capture unsafe { (*packet).result.get().state.lock() }
        var guard = match take locked { success(g) => g, failure(e) => e.into_inner() }
        if guard.get().status == 0u8 { guard.get_mut().status = 2u8 }
    }
    // No poll can overlap this release: all polls are synchronous calls in the
    // unique parent poll. This is the original Global allocation and type.
    unsafe { let _owner = boxed.from_raw_in(packet, Global()) }
}

fn erase_scoped<region s, T: Within<region s>, F: Future<Output = T> + Within<region s>>(
    take future: F, take result: Shared<ResultSlot<T>>
): ScopedFuture<region s> {
    let storage = boxed.new(ScopedPacket(future, result)).into_raw()
    ScopedFuture(storage.0.cast<u8>(), poll_scoped<T, F>, release_scoped<T, F>,
                 core.cell.Cell.new(Brand(0u8)))
}

// A handle owns only the result. Dropping or forgetting it never removes the
// scope's child registration; forced scope destruction marks pending results
// cancelled. Results and the handle remain bounded by the scope region.
pub type AsyncJoinHandle<region s, T> {
    result: Shared<ResultSlot<T>>
    brand: core.cell.Cell<Brand<region s>>
}
extend<region s, T> AsyncJoinHandle<region s, T> not Transferable
extend<region s, T> AsyncJoinHandle<region s, T> not Shareable

extend<region s, T: Within<region s>> AsyncJoinHandle<region s, T> {
    pub fn is_finished(): bool {
        let locked = capture self.result.get().state.lock()
        let guard = match take locked { success(g) => g, failure(e) => e.into_inner() }
        guard.get().status != 0u8
    }

    pub mut fn take_result(): T? {
        let locked = capture self.result.get().state.lock()
        var guard = match take locked { success(g) => g, failure(e) => e.into_inner() }
        if guard.get().status == 1u8 { guard.get_mut().value.take_value() }
        else { none }
    }
}

// Drains all remaining children even if one destructor unwinds. If a second
// destructor panics during that unwind the language's double-panic rule aborts.
type DrainScoped<region s> {
    children: ptr<mut Deque<ScopedFuture<region s>>>
    drop {
        let remaining = DrainScoped(self.children)
        var more = true
        while more {
            match take unsafe { (*self.children).pop_front() } {
                present(child) => {},
                none => { more = false }
            }
        }
        core.mem.forget(take remaining)
    }
}

// On panic during a poll, close registration and drain all children before the
// panic leaves the epoch, even if a caller catches it and retains the parent.
type ScopedPollGuard<region s> {
    children: ptr<mut Deque<ScopedFuture<region s>>>
    completed: ptr<mut bool>
    wake: Shared<ScopeWake>
    armed: bool
    drop {
        if self.armed {
            unsafe { *self.completed = true }
            self.wake.get().close()
            let _drain = DrainScoped(self.children)
        }
    }
}

// The anchor supplies the region for all registrations. It is not dereferenced
// by the runtime. The invariant brand prevents shortening s after construction.
// An owned parent future retains that region for its entire lifetime.
pub type AsyncScope<region s, T> {
    anchor: read T from s
    children: Deque<ScopedFuture<region s>>
    wake: Shared<ScopeWake>
    completed: bool
    brand: core.cell.Cell<Brand<region s>>
    drop {
        let _drain = DrainScoped(core.ptr.from_mut(mut self.children))
        self.wake.get().close()
    }
}
extend<region s, T> AsyncScope<region s, T> not Transferable
extend<region s, T> AsyncScope<region s, T> not Shareable

pub fn async_scope<region s, T>(read anchor: T from s): AsyncScope<region s, T> {
    let brand: core.cell.Cell<Brand<region s>> = core.cell.Cell.new(Brand(0u8))
    AsyncScope(read anchor, alloc.vec_deque.new<ScopedFuture<region s>>(),
               arc.new(ScopeWake(core.sync.atomic.AtomicBool.new(true), mutex.new(none))),
               false, brand)
}

extend<region s, T> AsyncScope<region s, T> {
    pub mut fn spawn<
        Output: Within<region s>,
        F: Future<Output = Output> + Within<region s>
    >(
        take future: F
    ): AsyncJoinHandle<region s, Output> {
        if self.completed { panic("cannot spawn on a closed async scope") }
        let result = arc.new(ResultSlot(mutex.new(ResultState<Output>(none, 0u8, 0))))
        self.children.push_back(erase_scoped(take future, result.retain()))
        AsyncJoinHandle(result, core.cell.Cell.new(Brand(0u8)))
    }
}

extend<region s, T> AsyncScope<region s, T> implements Future {
    type Output = Unit
    fn poll(receiver take self: pinned mut Self, mut cx: Context): Poll<Unit> {
        // No child is ever scheduled independently. Each child allocation is
        // pinned until destruction and polled serially in this parent call.
        // Thus return or unwind joins every poll; an uncooperative child may
        // prevent return, but cannot leave an access running after the epoch.
        let me = unsafe { self.get_unchecked_mut() }
        if me.completed { panic("async scope polled after completion") }
        me.wake.get().set_parent(read cx.waker())
        let _old = me.wake.get().ready.swap(false, core.sync.atomic.Ordering.AcqRel)
        let child_waker = waker_from_shared(read me.wake)
        var child_cx = Context.from_waker(read child_waker)
        var guard = ScopedPollGuard(core.ptr.from_mut(mut me.children),
                                    core.ptr.from_mut(mut me.completed),
                                    me.wake.retain(), true)
        var count = me.children.len()
        while count != 0usize {
            let child = match take me.children.pop_front() {
                present(child) => child,
                none => { core.intrinsics.abort() }
            }
            if !(child.poll)(child.data, core.ptr.from_mut(mut child_cx).cast<u8>()) {
                me.children.push_back(take child)
            }
            count -= 1usize
        }
        if me.children.is_empty() {
            me.completed = true
            me.wake.get().close()
            guard.armed = false
            Poll.Ready(())
        } else {
            // A wake concurrent with this epoch is not lost when the parent
            // waker was replaced. Spurious or repeated wakes are harmless.
            if me.wake.get().ready.load(core.sync.atomic.Ordering.Acquire) {
                cx.waker().wake_by_ref()
            }
            guard.armed = false
            Poll.Pending
        }
    }
}
