# Control flow

A workshop admits groups in arrival order. If one group is too large, a smaller group behind it can still fit.

```nylon
fn main(): i32 {
    let requests = [3, 6, 2]
    var free = 5
    var index = 0usize
    while index < requests.len() {
        let group = requests[index]
        index += 1
        if group > free { continue }
        free -= group
        if free == 0 { break }
    }
    if free == 0 { 0 } else { 1 }
}
```

The first group takes three seats. The second needs six, so `continue` skips the rest of that iteration. The third takes the last two. At that point `break` leaves the loop immediately.

## Where should the index advance?

Follow the request for six seats. By the time the program reaches `continue`, `index` is already 2. If you moved the increment below the rejection check, the next pass would inspect the same oversized group forever.

The condition uses `<` because a three-element array has indices 0, 1 and 2. With `<=`, an early `break` could hide a bad index. Try the requests `[3, 6, 1]` with the original condition. One seat remains, so the program reaches the end of the array and exits with status 1.

When you need each element once, a [for loop](iteration.md) can manage the index for you.

Reference · [Operators, expressions and control flow](../reference/expressions.md)

---

[← Functions and return values](functions.md) · [Contents](README.md) · [User-defined types →](user-types.md)
