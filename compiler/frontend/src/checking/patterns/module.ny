internal module arm_bindings;
internal module store_patterns;
internal module variant_matching;
internal module branch_joining;
internal module exhaustiveness;
internal module tuple_arms;
internal module match_checks;

// Bias signed bits into unsigned order so even i128::MIN and u128::MAX
// can be represented without a wider type. Intervals have inclusive ends.
copy type ScalarInterval { low: u128; high: u128 }
