// expect: ok
import std.io

copy type Counter { value: i32 }
type Item { value: i32; drop {} }
type Holder { item: Item?; value: i32 }
type Boxed { item: Item }

fn copy_field(input: Counter?): i32? { input?.value }
fn owned_copy_field(read input: Holder?): i32? { input?.value }
fn owned_field(take input: Boxed?): Item? { input?.item }
fn nested_field(take input: Holder?): Item?? { input?.item }
fn owned_or(take input: Item?): Item { input ?? Item(3) }
fn owned_or_value(take input: Item?): i32 {
    let item = owned_or(take input)
    item.value
}
fn nested_or(take input: Item??): Item? { input ?? present(Item(4)) }
fn nested_copy(input: Counter??): i32? { input?.value }
fn nested_base(input: Holder??): i32? { input?.value }
fn nested_owned_base(take input: Boxed??): Item? { input?.item }
fn fallback(): Item { io.print("bad\n"); Item(0) }
fn short_circuit(take input: Item?): Item { input ?? fallback() }

fn main(): i32 {
    let counter: Counter? = present(Counter(42))
    let holder: Holder? = present(Holder(present(Item(8)), 9))
    let boxed: Boxed? = present(Boxed(Item(10)))
    let outer: Item?? = present(present(Item(11)))
    let inner_none: Item?? = present(none)
    if (copy_field(counter) ?? 0) != 42 || (owned_copy_field(holder) ?? 0) != 9 ||
        (owned_copy_field(holder) ?? 0) != 9 { return 1 }
    if (nested_copy(present(present(Counter(12)))) ?? 0) != 12 ||
        nested_copy(present(none)).is_present() || nested_copy(none).is_present() { return 13 }
    if (nested_base(present(present(Holder(none, 14)))) ?? 0) != 14 ||
        nested_base(present(none)).is_present() || nested_base(none).is_present() { return 14 }
    if let present(item) = nested_owned_base(present(present(Boxed(Item(15))))) {
        if item.value != 15 { return 15 }
    } else { return 16 }
    if nested_owned_base(present(none)).is_present() || nested_owned_base(none).is_present() { return 17 }
    if let present(item) = owned_field(take boxed) {
        if item.value != 10 { return 2 }
    } else { return 3 }
    if let present(inner) = nested_field(take holder) {
        if let present(item) = inner { if item.value != 8 { return 4 } } else { return 5 }
    } else { return 6 }
    if owned_or_value(none) != 3 || owned_or_value(present(Item(7))) != 7 { return 7 }
    let held: Item? = present(Item(16))
    if (held ?? Item(0)).value != 16 { return 18 }
    if short_circuit(present(Item(19))).value != 19 { return 19 }
    if let present(item) = nested_or(take outer) { if item.value != 11 { return 8 } } else { return 9 }
    if let present(_) = nested_or(take inner_none) { return 10 }
    if let present(item) = nested_or(none) { if item.value != 4 { return 11 } } else { return 12 }
    io.print("ok\n")
    0
}
