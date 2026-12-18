// expect-error: type 11:36 expected bool, found i32
interface Choice<T = i32> { type Item; }

copy type Token {}
type BoolCarrier<T: Choice<bool>> { value: T.(Choice<bool>).Item }

extend Token implements Choice<i32> { type Item = i32 }
extend Token implements Choice<bool> { type Item = bool }

fn main(): i32 {
    let value = BoolCarrier<Token>(42)
    let _ = value
    0
}
