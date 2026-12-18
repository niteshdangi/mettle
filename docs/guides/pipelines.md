# Process files without losing the previous output

Use [Count consecutive events](../examples/runs.md) to summarize an event log. That program can print rows before it finds a malformed line. Keep the last good summary until a complete run succeeds.

## Reproduce the failure

Save the example as `runs.ny` in a fresh directory. These commands create or replace files there.

```sh
nylon build runs.ny -o runs
printf '2\n2\n4\n' > events.txt
./runs < events.txt > counts.txt
cat counts.txt
```

The first column is the event code. The second is the length of the run.

```text
2 2
4 1
```

Now feed in a bad record. Write the partial output to a different file so the original remains intact.

```sh
printf '7\n8\nbad\n' > events.txt
./runs < events.txt > partial.txt 2> errors.txt
echo "$?"
cat partial.txt
cat errors.txt
```

Expect status 2, a row `7 1` and the diagnostic `Expected an integer.` The switch to code 8 already completed the first run. The bad line prevented the program from completing the second.

## Publish only a successful result

In Bash, run the following block from the same directory.

```sh
(
    tmp=$(mktemp ./counts.XXXXXXXX) || exit 1
    trap 'rm -f -- "$tmp"' EXIT
    ./runs < events.txt > "$tmp" || exit "$?"
    mv -- "$tmp" counts.txt
)
```

The subshell keeps the exit trap local. `mktemp` creates a unique file beside the destination. If the program fails, the subshell preserves its status and removes the temporary file. If it succeeds, a same-filesystem rename replaces the published file. A reader opening `counts.txt` sees the previous file or the completed replacement.

Check `cat counts.txt` after the bad input. It should still show the original two rows. Replace `bad` with `8` and repeat the block. The new rows should be `7 1` and `8 2`.

The new file inherits the temporary file’s permissions. Set the intended permissions before renaming if other users need access. This procedure assumes a single publisher. It does not serialize writers or guarantee durability after a power failure.

## Read from another command

For `producer | ./runs`, Bash normally reports the status of the last command. A failed producer can leave a valid-looking prefix. Enable `set -o pipefail` inside the subshell and check the whole pipeline before renaming if both commands must succeed.

[File operations](../book/files.md) · [Guides](README.md)
