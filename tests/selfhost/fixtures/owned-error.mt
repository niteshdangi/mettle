extern "C" { unsafe fn putchar(value: i32): i32; }

type Token {
    tag: i32
    drop { let _ = unsafe { putchar(self.tag) } }
}
enum Bad { Hit(Token); Miss }
enum EmptyError { Hit }

fn empty(): Unit throws EmptyError { throw EmptyError.Hit }
fn empty_forward(): Unit throws EmptyError { try empty() }

fn attempt(fail: bool): i32 throws Bad {
    let cleanup = Token(65)
    if fail { throw Bad.Hit(Token(67)) }
    7
}
fn forward(fail: bool): i32 throws Bad {
    let cleanup = Token(66)
    try attempt(fail)
}
fn main(): i32 {
    match capture empty_forward() {
        success(_) => { return 1 },
        failure(EmptyError.Hit) => {}
    }
    let ok = match take capture forward(false) {
        success(value) => value,
        failure(_) => 0
    }
    let err = match take capture forward(true) {
        success(_) => 0,
        failure(Bad.Hit(token)) => token.tag,
        failure(Bad.Miss) => 1
    }
    let _ = unsafe { putchar(10) }
    if ok == 7 && err == 67 { 0 } else { 2 }
}
