# Writing nylon documentation

Write in the present tense. Describe behavior, prerequisites and limits that affect the reader. Document language rules and platform requirements independently of any particular compiler build. Track implementation gaps, temporary workarounds and release progress in the issue tracker. Use the nylon compiler and its package paths for build instructions, examples and source links. Apply this rule to contributor guides and repository READMEs as well.

## Choose where the information belongs

| Reader’s question | Destination |
| --- | --- |
| How does this concept work? | [Book](../book/README.md). Introduce prerequisites and follow one example through its consequences. |
| What behavior does the language require? | [Reference](../reference/README.md). State the rule, its exceptions and a boundary case. |
| How do I complete this task? | [Guides](../guides/README.md). Give the starting directory, the commands and a way to verify the result. |
| Can I run a small example? | [Examples](../examples/README.md). Include a complete program, filename, input and expected output. |
| What does a particular function promise? | The declaration’s source comment. Link to the module from the [API index](../api/README.md) when appropriate. |

Keep an operation’s contract in one place. For example, the language reference defines the behavior of a move, while a function’s source comment explains which resource the caller gives up.

## Public items

Use `//!` for the enclosing module and `///` for the item that follows. The generator includes the signature, so use the first sentence to explain what the caller gets back.

```nylon
/// Returns the final request count and consumes the counter.
pub fn finish(take counter: Counter): i32 {
    counter.value
}
```

For functions that can fail, describe the input that triggers each failure and what happens to the caller’s data.

## Checking examples

Run these commands from the package directory to generate the API pages and test the examples in source comments.

```sh
nylon doc . -o build/nylon/doc
nylon test . --doc
```

The doctest command skips standalone Markdown files. Check book examples separately. For a program that should fail, verify that the compiler rejects the intended line. Then apply the suggested fix and check the result.

For example, in [Who owns the counter?](../book/ownership.md), the ownership check should fail at `first.value`. Replacing it with `second.value` should print `Count: 42` and exit successfully.

## Check a Markdown change

Read the page from its linked starting point. An example that needs an import, a manifest or an earlier declaration should either include it or link to its exact prerequisite. Mark a fragment by saying where to insert it. Mark intentionally rejected listings with the fence information `nylon,compile_fail` and identify the expected operation in prose.

For a new book chapter, update the numbered contents and both neighboring navigation links. For a guide or example, update its section index. Resolve paths relative to the page containing each link. Check shell redirections for files that could be overwritten and distinguish standard error from successful output.

Run `git diff --check` for working-tree edits and `git diff --cached --check` after staging new files. These commands check whitespace. Record any additional link checks, compilation and example execution separately.

[Source documentation walkthrough](../guides/documentation.md) · [Contributing](README.md)
