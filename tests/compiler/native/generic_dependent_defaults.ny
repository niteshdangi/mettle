// expect: 42 42 8 8 9 9 12 12 13 13 14 15 16
import std.io

static NUMBER: i32 = 16i32

copy type Pair<T: Copy, U: Copy = T> {
    first: T
    second: U
}

copy type Box<T: Copy> {
    value: T
}

copy type Nested<T: Copy, U: Copy = Box<T>> {
    first: T
    second: U
}

copy type Optional<T: Copy, U: Copy = T?> {
    first: T
    second: U
}

copy type NestedOptional<T: Copy, U: Copy = T??> {
    first: T
    second: U
}

fn pair<T: Copy>(value: T): Pair<T> {
    Pair(value, value)
}

fn nested<T: Copy>(value: T): Nested<T> {
    Nested(value, Box(value))
}

fn optional<T: Copy>(value: T): Optional<T> {
    Optional(value, present(value))
}

fn nested_optional<T: Copy>(value: T): NestedOptional<T> {
    NestedOptional(value, present(present(value)))
}

fn identity<T: Copy>(value: T): T {
    value
}

fn regional<region r, T: Copy>(read value: T from r): T {
    value
}

fn regional_call<region r>(read value: i32 from r): i32 {
    regional<region r, i32>(value)
}

fn main(): i32 {
    let a = pair(42i32)
    let b = nested(8i32)
    let c = Nested<i32, Box<i32>>(9i32, Box(9i32))
    let d = optional(12i32)
    let e = Optional<i32>(13i32, present(13i32))
    let nested = nested_optional(14i32)
    let explicit_nested = NestedOptional<i32, i32??>(14i32, present(present(14i32)))
    let direct: i32?? = nested.second
    let n = direct.or_panic().or_panic()
    if n != explicit_nested.second.or_panic().or_panic() { return 1 }
    if n != identity<i32??>(present(present(n))).or_panic().or_panic() { return 1 }
    let f = 15i32
    if regional_call(f) != regional(f) { return 1 }
    io.print(f"{a.first} {a.second} {b.first} {b.second.value} {c.first} {c.second.value} {d.first} {d.second.or_panic()} {e.first} {e.second.or_panic()} {n} {regional(f)} {regional<region static, i32>(read NUMBER)}\n")
    0
}
