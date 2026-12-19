// expect-error: type 8:1 unsatisfied interface obligation: type does not implement this interface

interface Parent<T> { fn value(): T; }
interface Child: Parent<i32> {}

type Number {}
extend Number implements Parent<bool> { fn value(): bool { true } }
extend Number implements Child {}

fn main(): i32 { 0 }
