import core.cmp.{Eq, PartialEq}
extern "C" { unsafe fn putchar(value: i32): i32; }

type Token {
    tag: i32
    drop { let _ = unsafe { putchar(self.tag) } }
}

enum Choice { Item(Token, i32); Other }
extend Choice implements PartialEq {
    fn eq(read other: Choice): bool {
        match self {
            Choice.Item(_, key) => match other {
                Choice.Item(_, other_key) => key == other_key,
                Choice.Other => false,
            },
            Choice.Other => match other {
                Choice.Item(_, _) => false,
                Choice.Other => true,
            }
        }
    }
}
extend Choice implements Eq {}

fn inspect(read value: Choice): i32 {
    match value {
        Choice.Item(token, _) => token.tag,
        Choice.Other => 0,
    }
}

fn main(): i32 {
    let left = Choice.Item(Token(65), 5)
    let right = Choice.Item(Token(66), 5)
    let observed = match left {
        Choice.Item(token, _) => token.tag,
        Choice.Other => 0,
    }
    let scratch = match Choice.Item(Token(67), 0) {
        Choice.Item(_, key) if key != 0 => 0,
        Choice.Item(token, _) => token.tag + 100,
        Choice.Other => 0,
    }
    let equal = left == right
    let different = Choice.Other != right
    let still_live = inspect(left) + inspect(right)
    let _ = unsafe { putchar(68) }
    if observed == 65 && scratch == 167 && equal && different && still_live == 131 { 0 } else { 1 }
}
