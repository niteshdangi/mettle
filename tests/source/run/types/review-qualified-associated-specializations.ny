interface Choice<T = i32> { type Item; }

copy type Token {}
type IntCarrier<T: Choice<i32>> { value: T.(Choice<i32>).Item }
type BoolCarrier<T: Choice<bool>> { value: T.(Choice<bool>).Item }
type DefaultCarrier<T: Choice> { value: T.(Choice).Item }

extend Token implements Choice<i32> { type Item = i32 }
extend Token implements Choice<bool> { type Item = bool }

fn main(): i32 {
    let integer = IntCarrier<Token>(42)
    let boolean = BoolCarrier<Token>(true)
    let defaulted = DefaultCarrier<Token>(7)
    if integer.value != 42 || !boolean.value || defaulted.value != 7 { return 1 }
    0
}
