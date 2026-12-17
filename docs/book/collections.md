# Arrays, slices and collections

An array works well for a known set of requests. A slice lets a function process several different lengths. A list can grow as requests arrive.

```nylon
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
    if total(morning) == total(evening.as_slice()) { 0 } else { 1 }
}
```

The morning array has three entries. The evening list has two. Both add up to six. The parameter `read groups: [i32]` gives `total` access to the elements and the length without requiring ownership of either collection.

An empty list needs no special branch. The loop condition fails on its first check, leaving the total at zero.

## Growing a list

A push may require a larger allocation. Finish using any slice into the old storage before pushing again. When you only need to compare totals, keep the integer result and ask for a fresh slice after the update.

[Slice length example](../../tests/source/run/arrays/slice-length-uses-view-metadata.ny) · [List implementation](../../library/alloc/vec.ny)

Reference · [Iteration and ranges](../reference/iterators.md)

---

[← Strings and text](text.md) · [Contents](README.md) · [Generic functions and types →](generics.md)
