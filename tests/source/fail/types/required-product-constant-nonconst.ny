// expect-error: constant 4:22 non-const function cannot be called in a constant expression
copy type Point { x: i32; y: i32 }
fn make(): Point { Point(1, 2) }
const VALUE: Point = make()
fn main(): i32 { 0 }
