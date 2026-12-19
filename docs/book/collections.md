# Arrays, slices and collections

An array works well for a known set of requests. A slice lets a function process several different lengths. A list can grow as requests arrive.

```nylon
import std.io

import alloc.vec.List

fn total(read groups: [i32]): i32 {
    var sum = 0
    var i = 0usize
    while i < groups.len() {
        sum += groups[i]
        i += 1
    }
    sum
}

fn main(): i32 {
    let morning = [2, 3, 1]
    var evening = List<i32>()
    evening.push(4)
    evening.push(2)
    let early = total(morning)
    let late = total(evening.as_slice())
    io.print(f"Morning: {early}, evening: {late}\n")
    0
}
```

The morning array has three entries. The evening list has two. Both add up to six. The parameter `read groups: [i32]` gives `total` access to the elements and the length without requiring ownership of either collection.

An empty list needs no special branch. The loop condition fails on its first check, leaving the total at zero.

## Growing a list

A push may require a larger allocation. Finish using any slice into the old storage before pushing again. When you only need to compare totals, keep the integer result and ask for a fresh slice after the update.

[Slice length example](../../tests/source/run/arrays/slice-length-uses-view-metadata.ny) · [List implementation](../../library/alloc/vec.ny)

## Why a slice has a length of its own

Replace the calculation of `late` with these lines.

```nylon,snippet
    let previous = total(evening.as_slice())
    evening.push(3)
    let late = total(evening.as_slice())
    io.print(f"Before the last request: {previous}\n")
```

The first slice describes two initialized entries. The next describes three. Even if the allocation had space for the third entry all along, the earlier slice described only two. Spare capacity belongs to the list’s storage manager. A reader can only visit initialized elements.

## When a total loses information

Compare `[3, 2, 1]` with `[2, 3, 1]`. Both total six. With four seats and whole groups, the first order admits four people and the second admits three. The same sum produces different answers because each decision changes the starting point for the next one.

Try writing `fn seats_left(read groups: [i32]): i32` using the [admission rule](functions.md). Start with four seats. The two arrays should leave zero and one respectively. The [booking desk](desk.md) keeps the original order and explains each decision in its output.

---

[← Owning a heap allocation](heap.md) · [Contents](README.md) · [Iterators and ranges →](iteration.md)
