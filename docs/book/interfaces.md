# Interfaces and implementations

A receipt printer can work with several kinds of purchases if each knows its cost. Define the operation the printer needs, then implement it for a ticket.

```nylon
import std.io

interface Priced {
    fn cents(): i32;
}

type Ticket {
    price: i32
}

extend Ticket implements Priced {
    fn cents(): i32 { self.price }
}

fn print_price<T: Priced>(item: T): Unit {
    let amount = item.cents()
    io.print(f"{amount} cents\n")
}

fn main(): i32 {
    print_price(Ticket(350))
    0
}
```

The bound `T: Priced` lets the compiler check the call to `cents` inside `print_price`. Try adding a `Pair` with two ticket prices. Implement `cents` by adding them and pass a pair to the same function.

## Combining requirements

```nylon,snippet
interface Stocked: Priced {
    fn available(): i32;
}
```

A checkout that promises delivery needs both a price and a stock count. A type implementing `Stocked` also has to implement `Priced`. Keep the printer’s bound at `Priced` so it still accepts items without inventory.

## Calling a function on a type

The receipt printer has a ticket when it calls `cents`. A desk opening for the day has no sales record yet. How can a generic function create the first record without knowing its fields?

```nylon
import std.io

interface OpeningBalance: Sized {
    static fn open(): Self;
}

type Sales {
    tickets: i32
    cents: i32
}

extend Sales implements OpeningBalance {
    static fn open(): Sales { Sales(0, 0) }
}

fn start<T: OpeningBalance>(): T { T.(OpeningBalance).open() }

fn main(): i32 {
    var today = start<Sales>()
    today.tickets += 1
    today.cents += 350
    io.print(f"Sold {today.tickets} ticket for {today.cents} cents.\n")
    0
}
```

Read the program from `start<Sales>()` upwards. The caller chooses `Sales` as `T`. The bound guarantees that the type has an `open` operation. The notation `T.(OpeningBalance).open()` identifies which interface supplies it, even if another interface also has a method named `open`.

## Why does the declaration say Self?

`Self` stands for the implementing type. The implementation for `Sales` must return `Sales`. A second type could keep separate counts for full-price and discounted tickets. Its `open` function would return that second type. The implementation knows how to initialize its fields. The generic caller only needs to know the result is a complete value of the chosen type.

`static` makes the operation available before an instance exists. `Sized` requires the implementing type to have a known size. Remove the bound on `T` in `start`. The body now promises to work for every type, including ones with no opening balance. The compiler must check that promise even though this program only calls it for `Sales`.

For a desk that only ever tracks one kind of sale, `Sales(0, 0)` is enough. The interface becomes useful when several types share the same opening procedure but initialize different data.

[Qualified interface calls](../../tests/source/run/types/qualified-interface-call-validates-actual-self.ny)

---

[← Project · A one-entry cache](cache.md) · [Contents](README.md) · [Owning a heap allocation →](heap.md)
