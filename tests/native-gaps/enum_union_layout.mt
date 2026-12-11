// expect: size=32 a=1+2+3 b=7 a=4+5+6
import std.io
import alloc.vec.List

copy enum Shape { Wide(u64, u64, u64), Narrow(u8) }

fn describe(shape: Shape): Unit {
    match shape {
        Shape.Wide(x, y, z) => io.print(f" a={x}+{y}+{z}"),
        Shape.Narrow(n) => io.print(f" b={n}")
    }
}

fn main(): i32 {
    // Payload enums share one storage area: the widest variant decides the size.
    io.print(f"size={core.mem.size_of<Shape>()}")
    var shapes = List<Shape>()
    shapes.push(Shape.Wide(1u64, 2u64, 3u64))
    shapes.push(Shape.Narrow(7u8))
    shapes.push(Shape.Wide(4u64, 5u64, 6u64))
    for shape in shapes.as_slice() { describe(*shape) }
    io.print("\n")
    0
}
