# Examples

Each page contains a complete single-file program. Save the listing under the filename shown and run the command from that directory. The shell examples use Bash. See [Installation](../book/installation.md) if `nylon` is missing.

## Text and files

- [Number nonblank lines](number-lines.md) reads standard input until EOF, skips whitespace and preserves source line numbers.
- [Find a value in a settings file](settings.md) accepts a path, reports malformed records and distinguishes an absent key from an empty value.
- [Count consecutive events](runs.md) groups adjacent values without collecting the input.

## Values and ownership

- [Move a reservation between rooms](transfer.md) checks both balances before changing either.
- [Split a bill exactly](split.md) distributes leftover cents using integer division.
- [Keep a snapshot while editing a string](snapshot.md) separates a temporary view from an independent copy.
- [Undo the last edit](undo.md) moves owned strings between a current value and a history list.

## Failure and concurrency

- [Decode a two-byte length](header.md) checks byte order and arithmetic boundaries.
- [Validate a port number](port.md) separates invalid input from an out-of-range value using typed errors.
- [Combine independent worker results](workers.md) joins both workers before producing a total.

For a multi-file program, see [Build a command and a library](../guides/packages.md). For examples meant to fail during checking, see [Resolve an ownership error](../guides/ownership.md).

[nylon documentation](../README.md)
