# Strings and text

A room label might start as a literal, then grow as you add a building name. Borrow text for inspection and use an owned string to assemble the label.

```nylon
import alloc.string
import core.text.Text

fn byte_count(read label: Text): usize {
    label.len()
}

fn main(): i32 {
    var label = string.from_text("Café")
    let before = byte_count(label.as_text())
    label.push_str(" B")
    let after = byte_count(label.as_text())
    if before == 5usize && after == 7usize { 0 } else { 1 }
}
```

`string.from_text` creates storage the program owns. `as_text()` lends a view of its contents. The function returns a number, so the first view can expire before `push_str` changes the string.

## Four letters, five bytes

In this literal, `C`, `a` and `f` each occupy one UTF-8 byte. The final `é` occupies two. Appending a space and a capital B adds two more bytes.

Use byte lengths to size a file or network message. A display limit needs a different rule. Even counting Unicode scalar values can surprise you because a letter and a combining accent can appear as one symbol.

[Owned string operations](../../library/alloc/string.ny)

Reference · [Types, conversions and inference](../reference/types.md)

---

[← Handling errors with outcomes](outcomes.md) · [Contents](README.md) · [Arrays, slices and collections →](collections.md)
