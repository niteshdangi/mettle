# Strings and text

A room label might start as a literal, then grow as you add a building name. Borrow text for inspection and use an owned string to assemble the label.

```nylon
import std.io
import alloc.string
import core.text.Text

fn byte_count(read room_name: Text): usize {
    room_name.len()
}

fn main(): i32 {
    var room_name = string.from_text("Café")
    let before = byte_count(room_name.as_text())
    room_name.push_str(" B")
    let after = byte_count(room_name.as_text())
    let name = room_name.as_text()
    io.print(f"{name} grew from {before} to {after} bytes.\n")
    0
}
```

`string.from_text` creates storage the program owns. `as_text()` lends a view of its contents. The function returns a number, so the first view can expire before `push_str` changes the string.

## Four letters, five bytes

In this literal, `C`, `a` and `f` each occupy one UTF-8 byte. The final `é` occupies two. Appending a space and a capital B adds two more bytes.

Use byte lengths to size a file or network message. A display limit needs a different rule. Even counting Unicode scalar values can surprise you because a letter and a combining accent can appear as one symbol.

[Owned string operations](../../library/alloc/string.ny)

## Read a line without losing the original

A booking clerk pastes a room name with a space on either side. The input also contains a line ending. Add this code inside `main` before the final zero.

```nylon,snippet
    let raw = string.from_text("  Café B \r\n")
    let cleaned = raw.as_text().trim()
    io.print(f"[{cleaned}]\n")
    let original = raw.as_text().len()
    let trimmed = cleaned.len()
    io.print(f"{original} bytes received, {trimmed} kept\n")
```

The brackets make the boundaries visible. Expect `[Café B]` and lengths of 12 and 7. The two leading spaces, the trailing space and both bytes of the line ending account for the difference. `trim` leaves the space between the words alone.

`cleaned` is a view into `raw`. To save the name after discarding the original line, use `string.from_text(cleaned)` while the line is still alive. To compare the name once and move on, keep just the view. The [number game](guess.md) takes that second approach for every answer.

---

[← Handling errors with outcomes](outcomes.md) · [Contents](README.md) · [Project · Guess a number →](guess.md)
