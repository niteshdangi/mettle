# Constants and evaluation

[`tests/compiler/consteval`](../../tests/compiler/consteval)

Required `const` items can hold supported products, including products
constructed from other constants or returned by `const fn`. Named fields and
field projections are checked normally; a scalar projection can itself be used
in another required constant or as an array extent. Imports and forward
references follow the same resolution and cycle checks as scalar constants.

## In the book

- [Constant evaluation](../book/constants.md)

[Language reference](README.md)
