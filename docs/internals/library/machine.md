# Machine operations

Select instructions using the [target profile](../../reference/platforms.md). A feature available on the build host says nothing about another machine running the binary. Guard feature-specific calls unless the deployment baseline guarantees the feature. Validate lane indices and immediate operands against the instruction before lowering.

For bit helpers, `N` is the operand width in bits. Interpret unsigned arithmetic modulo `2^N`.

## Integer bit helpers

| Helper stem | Result |
| --- | --- |
| `_blcfill` | `x & (x + 1)` |
| `_blci` | `x | ~(x + 1)` |
| `_blcic` | `~x & (x + 1)` |
| `_blcmsk` | `x ^ (x + 1)` |
| `_blcs` | `x | (x + 1)` |
| `_blsfill` | `x | (x - 1)` |
| `_blsic` | `~x | (x - 1)` |
| `_t1mskc` | `~x | (x + 1)` |
| `_tzmsk` | `~x & (x - 1)` |

## WebAssembly operations

| Native family | Instruction behavior |
| --- | --- |
| `iNxL`, `uNxL`, `fNxL` constructors | Place arguments into lanes in increasing lane-index order |
| `splat`, `extract_lane`, `replace_lane` | Replicate, read or replace the indicated lane |
| `shuffle` | Select constant lanes from the concatenated two-input lane sequence |
| `swizzle` | Select source bytes using byte indices; out-of-range indices yield zero |
| `eq`, `ne`, `lt`, `le`, `gt`, `ge` | Lane comparisons produce all-one or all-zero lane masks |
| `add`, `sub`, `mul`, `neg` on integers | Lane-wise arithmetic modulo the lane width |
| `add_sat`, `sub_sat`, `narrow` | Clamp to the operation's signed/unsigned destination range |
| `shl`, `shr` | Mask the shift count to the lane width; signed right shift extends the sign |
| `extend_low`, `extend_high`, `extmul_low`, `extmul_high` | Select the low/high input half and extend with the indicated signedness before use |
| `extadd_pairwise` / `dot` | Widen and combine the specified adjacent lane products/sums |
| `all_true`, `any_true`, `bitmask` | Reduce nonzero lanes/bits or gather each lane's high bit |
| `and`, `or`, `xor`, `not`, `andnot`, `bitselect` | Apply the corresponding bitwise operation to the carrier |
| Float arithmetic, min/max, pseudo-min/max and conversions | Preserve the distinct named instruction's NaN, zero-sign, rounding and saturation rules |
| `load`, `store`, lane/extension/splat/zero loads and lane stores | Access only the instruction's byte extent and perform its declared lane arrangement |

[Library contracts](../library.md)
