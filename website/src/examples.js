export const examples = [
    `import std.io

type Cart { total: i32 }

fn add(mut cart: Cart, price: i32) {
    cart.total += price
}

fn main() {
    var cart = Cart(total: 12)
    add(mut cart, 8)
    io.print(f"Total: {cart.total}\\n")
}`,
    ...[false, true].map(
        (bad) => `import std.io

type Ticket { seat: i32 }

fn main() {
    let ticket = Ticket(seat: 24)
    let guest = take ticket
    io.print(f"Seat: {${bad ? "ticket" : "guest"}.seat}\\n")
}`,
    ),
];
