# Operators, expressions and control flow

An expression may produce a value, designate a place or transfer control. A block evaluates its statements in order. Its final undiscarded expression supplies the result. Normal completion without a tail value produces `Unit`.

## Precedence

Rows bind from tightest to loosest. Parentheses override precedence.

| Class | Forms |
| --- | --- |
| Postfix | Call, indexing, field access, `?.` |
| Prefix | Negation, `!`, dereference, `read`, `mut`, `take`, `try`, `capture`, `await` |
| Conversion | `as` |
| Multiplicative | `*`, `/`, `%` |
| Additive | `+`, `-` |
| Shift | `<<`, `>>` |
| Bitwise AND | `&` |
| Bitwise XOR | `^` |
| Bitwise OR | `\|` |
| Comparison | `==`, `!=`, `<`, `<=`, `>`, `>=` |
| Conditional AND | `&&` |
| Conditional OR | `\|\|` |
| Optional fallback | `??` |
| Range | `..`, `..=` |

Comparison and range operators do not chain. Write `low <= x && x < high`. Fallback groups to the right. `&&`, `||` and `??` evaluate the right operand only when needed. Parenthesize combinations of ranges and optional fallback.

## Primitive integer arithmetic

| Operation | Overflow checks enabled | Overflow checks disabled |
| --- | --- | --- |
| Overflow in addition, subtraction or multiplication | Panic | Wrap modulo 2ⁿ |
| Negate signed minimum | Panic | Same bit pattern |
| Divide or take remainder by zero | Panic | Panic |
| Signed minimum divided by −1 or remainder by −1 | Panic | Panic |
| Negative or excessive shift count | Panic | Mask to the operand width’s valid count bits |

Signed right shift propagates the sign bit. Unsigned right shift fills with zeros. Required [constant expressions](constants.md) use checked arithmetic in every profile. Interface overloads follow their declared contracts.

## Branches and loops

```nylon
fn first_multiple(): i32 {
    var n = 1
    loop {
        if n % 7 == 0 { break n }
        n += 1
    }
}
```

An `if` used for a value must supply compatible results on every reachable branch. A condition requires a Boolean. Comma-separated condition clauses run left to right and stop at the first failure. A conditional binding is visible in later clauses and the successful body, never in the failed branch.

```nylon
fn positive(input: i32?): bool {
    if let present(n) = input, n > 0 { true } else { false }
}
```

The second clause is skipped for `none`. The binding `n` is available in that clause and the successful block. A trailing comma without a further condition is invalid.

A value-producing `loop` joins the types of its reachable `break` values. `while` and `for` produce unit. An unlabelled `break` or `continue` targets the innermost loop. Use `label outer: loop`, `break label outer` and `continue label outer` to select an enclosing loop. Control transfers clean up the scopes they leave.

## Related material

[language grammar](../../spec/language-grammar.md) · [semantic rules](../../spec/semantic-rules.md) · [`library/core/ops.ny`](../../library/core/ops.ny)

## In the book

- [Control flow](../book/control-flow.md)

[Language reference](README.md)
