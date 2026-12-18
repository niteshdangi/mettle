// expect-error: constant 3:1 cycle in required static initialization
copy type Point { x: i32; y: i32 }
const FIRST: Point = SECOND
const SECOND: Point = FIRST
fn main(): i32 { 0 }
