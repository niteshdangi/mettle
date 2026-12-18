# Tokens, literals and grammar

A source file contains module items encoded in UTF-8. Invalid UTF-8 is rejected before tokenization. Source locations refer to the original bytes, including when two spellings of a name compare equal.

## Identifiers and comments

An identifier begins with an underscore or a Unicode XID_Start character. Subsequent characters must be underscores or XID_Continue characters. Names compare after NFC normalization. Case matters. Backticks allow a reserved word to appear as an identifier, as in `` std.fs.`read` ``. They cannot enclose spaces, punctuation or another backtick.

| Opening text | Extent or attachment |
| --- | --- |
| `//` | Through the end of the line |
| `/*` | Through its matching `*/`, including nested block comments |
| `///` | Documentation for the following item |
| `//!` | Documentation for the enclosing module |

A block comment containing a newline can separate statements. Removing comments cannot merge adjacent identifiers into one name.

## Reserved words

These spellings cannot be used as ordinary unquoted identifiers. A longer identifier such as `local_count` or `room_label` is valid.

```text
alias as async await break capture const continue
copy drop else enum extern failure false fn
for heap if implements import in init interface
internal label let local loop macro match module
mut none pinned present pub read receiver region
return shared static success take throw throws true
try type union unsafe var weak where while
```

The single underscore `_` is reserved for wildcard and discard positions. Case matters. For example, `copy` is reserved and `Copy` names a capability. The word `parent` is contextual in [visibility modifiers](modules.md#visibility) and can still name a field.

See the [seed token table](../../bootstrap/syntax/token.cpp) and the [native identifier predicate](../../compiler/syntax/src/parser.ny).

## Numeric tokens

Integer literals use decimal digits or a `0b`, `0o` or `0x` prefix for binary, octal or hexadecimal. An underscore may separate digits. A suffix such as `u8` selects the [numeric type](types.md). The minus sign is a separate operator. The signed minimum literal `-128i8` is valid even though positive `128i8` is out of range.

Decimal floating literals can include an exponent and an `f32` or `f64` suffix. A fractional point needs digits on both sides. `1..3` consists of two integers and a range operator.

## Text and character tokens

| Form | Meaning |
| --- | --- |
| `'é'` | One Unicode scalar value |
| `"é"` | UTF-8 text |
| `b'\x41'` | One byte |
| `b"AB"` | Byte sequence |
| `f"{{{n}}}"` | The formatted value of `n` inside literal braces |

Ordinary literals recognize escaped delimiters, `\\`, `\n`, `\r`, `\t` and `\0`. Unicode escapes use `\u{hex}` and must name a scalar value. Byte escapes use two hexadecimal digits. A combining sequence containing two scalars cannot be one character literal.

A text block starts with `"""` followed only by optional horizontal whitespace and a line ending. The indentation before the closing delimiter is removed from each content line. A nonblank line must have that prefix. Short blank lines become empty lines. Line endings normalize to LF and the last line has no implicit trailing LF. Backslashes and braces are literal.

```nylon
let path = """
    C:\work
    {archive}
    """
```

## Statement boundaries

A semicolon or an unsuppressed newline separates statements. Parentheses, array literals and generic lists suppress statement newlines. A nested brace block restores them. A comma or operator requiring a right operand continues the expression. A complete expression followed by a newline normally ends there. Keep a returned expression on the same logical line as `return`. A leading dot or operator on the next line cannot extend an already complete expression. An `else` can follow its `if` across comments and newlines but cannot cross an explicit semicolon.

```nylon
fn value(): i32 { 2 + 3 }
fn discard(): Unit { 2 + 3; }
```

Trailing comments and newlines before `}` preserve the tail expression. A final semicolon discards its value. See [expressions](expressions.md) for grouping and block results.

## Related material

[language grammar](../../spec/language-grammar.md) · [`compiler/syntax`](../../compiler/syntax)

[Language reference](README.md)
