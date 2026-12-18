// expect: 42
import std.io

type Holder<F: fn(i32): i32> { operation: F }
type Unbounded<F> { operation: F }
type Pair<T, F: fn(i32): T> { value: T; operation: F }
type Item { value: i32 }

fn invoke<F: fn(i32): i32>(read operation: F, value: i32): i32 { operation(value) }
fn make<F: fn(i32): i32>(take operation: F): Holder<F> { Holder(operation) }
fn ordinary() { let base = 40; take fn(value: i32): i32 { base + value } }
fn nested() { let base = 40; let inner = take fn(value: i32): i32 { base + value }; take fn(value: i32): i32 { inner(value) } }
fn owned() { let item = Item(42); take fn(): i32 { let value = take item; value.value } }
fn generic<T>(take value: T) { take fn(): T { take value } }
fn local_capture<T>(take value: T) { let captured = take value; take fn(): T { take captured } }
fn local_item<T>(read value: T) { let item = Item(42); take fn(): i32 { let owned = take item; owned.value } }

fn main(): i32 {
    let base = 40
    let holder = Holder(fn(value: i32): i32 { base + value })
    let unbounded = Unbounded(fn(value: i32) { base + value })
    let pair = Pair(42, fn(value: i32) { base + value })
    let forwarded = make(holder.operation)
    let escaping = ordinary()
    let nested_closure = nested()
    let owned_closure = owned()
    let returned = generic(42)
    let local_returned = local_capture(42)
    let generic_owned = generic(Item(42))
    let generic_item = local_item(42)
    if unbounded.operation(2) == 42 && pair.operation(2) == 42 && escaping(2) == 42 &&
        nested_closure(2) == 42 && owned_closure() == 42 && returned() == 42 &&
        local_returned() == 42 && generic_owned().value == 42 && generic_item() == 42 {
        io.print(f"{invoke(forwarded.operation, 2)}\n")
    } else { io.print("wrong\n") }
    0
}
