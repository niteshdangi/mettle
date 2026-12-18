// expect: 42
import std.io

pub module shapes {
    pub copy type Point { pub x: i32; pub y: i32 }
    pub const ORIGIN: Point = Point(y: 2, x: 1)
}
pub module facade { pub import super.shapes.Point as PublicPoint }

import shapes.Point
import shapes.{ Point as RenamedPoint, ORIGIN as RENAMED_ORIGIN }
import facade.PublicPoint
copy type Box { point: shapes.Point; tag: i32 }
const FORWARD: Box = Box(point: LATER, tag: 7)
const LATER: shapes.Point = shapes.Point(x: 20, y: 22)
const FROM_MODULE: shapes.Point = shapes.ORIGIN
const FROM_IMPORT: Point = Point(y: 6, x: 3)
const FROM_ALIAS: RenamedPoint = RenamedPoint(x: 4, y: 5)
const FROM_ALIAS_CONSTANT: shapes.Point = RENAMED_ORIGIN
const FROM_REEXPORT: PublicPoint = PublicPoint(x: 8, y: 9)
const fn point(): shapes.Point { shapes.Point(x: 30, y: 12) }
const fn imported(): i32 { let p = RenamedPoint(y: 6, x: 3); p.y - p.x + RENAMED_ORIGIN.x - 1 }
const FROM_FUNCTION: shapes.Point = point()
const PROJECTED: i32 = FORWARD.point.y + FROM_MODULE.x + FROM_MODULE.y +
    FROM_FUNCTION.x + FROM_FUNCTION.y - FORWARD.tag - FORWARD.point.x + 2 +
    FROM_IMPORT.y - FROM_IMPORT.x - 3 + imported() + FROM_ALIAS_CONSTANT.y - FROM_ALIAS.y

fn main(): i32 {
    let array: [u8; FORWARD.point.x as usize] = [1u8; 20usize]
    if PROJECTED != 42 || FORWARD.point.x != 20 || FORWARD.point.y != 22 { return 1 }
    if FROM_MODULE.x != 1 || FROM_MODULE.y != 2 || FROM_FUNCTION.x != 30 { return 2 }
    if FROM_IMPORT.x != 3 || FROM_IMPORT.y != 6 { return 3 }
    if FROM_ALIAS.x != 4 || FROM_ALIAS.y != 5 || FROM_ALIAS_CONSTANT.x != 1 || array[19] != 1u8 { return 4 }
    if FROM_REEXPORT.x != 8 || FROM_REEXPORT.y != 9 { return 5 }
    io.print(f"{PROJECTED}\n")
    0
}
