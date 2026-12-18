# Destruction, cleanup and panic

Destruction runs for initialized values when their owning scope ends, on explicit destruction or when initialized storage is replaced. Moving a value transfers this responsibility. The end of a borrow alone does not destroy the owner.

## Order

| Storage | Destruction order |
| --- | --- |
| Locals still owned by a block | Reverse declaration order |
| Owned parameters | After the function body’s locals |
| Record with `drop` | User block first, then fields in declaration order |
| Tuple or array | Increasing element index |
| Unmoved expression temporaries | Reverse construction order at their cleanup point |

```nylon
type Guard {
    id: i32
    drop { std.io.print(f"{self.id}\n") }
}

fn main(): i32 {
    let a = Guard(1)
    let b = Guard(2)
    core.mem.drop(a)
    0
}
```

Explicit destruction prints 1 before the function exits and 2 at exit. Omitting `core.mem.drop(a)` reverses the order. A borrowed parameter does not destroy its referent.

## Temporary scopes

An ordinary expression statement releases its remaining temporaries at the end of the statement. A plain Boolean condition releases its temporaries before entering the selected body. A conditional pattern retains the matched input through the successful body and releases it before `else` on failure. A short-circuited operand that never runs constructs nothing.

A direct borrowed initializer can extend its temporary operand into the binding’s block. This rule does not inspect an arbitrary view-returning callee to extend its inputs.

## Replacement and failure

Ordinary replacement evaluates the right side first, resolves the destination once, destroys its initialized old value and installs the new value. Failure during operand evaluation does not roll back earlier side effects.

If old-value destruction panics under unwinding, remaining field cleanup completes and the pending replacement is installed before unwinding continues. A second destructor panic during that unwind aborts.

A return constructs its result before leaving scopes. `break`, `continue` and propagated [typed failures](errors.md) clean up the scopes they cross. Panic follows the selected unwind or abort policy. An abort provides no guarantee of stack cleanup.

## Related material

[semantic rules](../../spec/semantic-rules.md) · [memory and concurrency](../../spec/memory-and-concurrency.md) · [`library/core/panic.ny`](../../library/core/panic.ny)

## In the book

- [Resource cleanup](../book/cleanup.md)

[Language reference](README.md)
