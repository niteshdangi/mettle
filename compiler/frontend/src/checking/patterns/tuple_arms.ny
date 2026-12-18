import alloc.hash_map.{ Set }
import alloc.vec.List
import nylon_syntax.{ Kind, NodeId, NodeKind, SyntaxNode }
import nylon_types.{ EnumId, Scalar }
import super.super.super.{ Binding, Body, CheckError, CheckPhase, CheckReason, Context, Fact, Local, ValueType, checked_fact, child, expression, integer, name, node, unsupported_reason }
import super.super.store_support.{ require_value_type, store_enum_id, store_scalar, value_is_non_scalar, value_scalar }
import super.branch_joining.{ join_branch_values, rewrite_branch_result }
import super.exhaustiveness.{ check_scalar_pattern, check_subpattern, is_store_array_or_slice }
import super.store_patterns.{ pattern_variant }
import super.variant_matching.{ bind_variant_payload, match_branch, optional_pattern, tuple_has_placeholder }

// The names one tuple-subject arm binds, in source order (an or-pattern by its first alternative);
// binding one name twice is rejected at the second binding.
fn collect_tuple_arm_bindings<region r>(read context: Context<region r>, id: NodeId, mut bound: Set<List<u8>>): Unit throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let pattern = node(parsed, id)
    if pattern.kind.is(NodeKind.Name) {
        let spelling = try name(bytes, parsed, pattern)
        if (try super.super.super.constant_target(context, context.owner.module_index, spelling, pattern.span)).is_present() { return }
        if !bound.insert(spelling.as_slice().to_vec()) {
            throw CheckError(CheckPhase.Name, pattern.span, "duplicate pattern binding")
        }
        return
    }
    if pattern.kind.is(NodeKind.PatternOr) {
        if pattern.children.end > pattern.children.begin {
            try collect_tuple_arm_bindings(context, child(parsed, pattern, 0u32), mut bound)
        }
        return
    }
    if pattern.kind.is(NodeKind.PatternField) {
        if pattern.children.end > pattern.children.begin {
            try collect_tuple_arm_bindings(context, parsed.children[(pattern.children.end - 1u32) as usize], mut bound)
        }
        return
    }
    if pattern.kind.is(NodeKind.PatternVariant) || pattern.kind.is(NodeKind.PatternProduct) {
        var delimiter = pattern.tokens.end
        for ti in pattern.tokens.begin..pattern.tokens.end {
            let token = parsed.tokens[ti as usize]
            if token.kind.is(Kind.Symbol) {
                let tok = read bytes[token.span.begin as usize..token.span.end as usize]
                if tok == b"(" || tok == b"{" {
                    delimiter = ti
                    break
                }
            }
        }
        var index = pattern.children.begin
        while index < pattern.children.end {
            let part = node(parsed, parsed.children[index as usize])
            if part.tokens.begin >= delimiter {
                try collect_tuple_arm_bindings(context, parsed.children[index as usize], mut bound)
            }
            index += 1u32
        }
        return
    }
    if !pattern.kind.is(NodeKind.PatternTuple) { return }
    var index = pattern.children.begin
    while index < pattern.children.end {
        try collect_tuple_arm_bindings(context, parsed.children[index as usize], mut bound)
        index += 1u32
    }
}

// The arms of a match over a tuple's components, shared by a literal `match (a, b)` and a
// copyable tuple-typed scrutinee; `covering` also requires the unguarded arms to cover every value.
pub parent fn check_tuple_arms<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    read elem_types: List<ValueType>, reachable: bool, byte_view: bool, expected: ValueType?,
    covering: bool): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    if covering {
        // Lowering projects the components and tests each arm's tuple pattern; a whole-tuple
        // binding or at-pattern has no component form.
        for position in (item.children.begin + 1u32)..item.children.end {
            let arm = node(parsed, parsed.children[position as usize])
            let pat = node(parsed, child(parsed, arm, 0u32))
            let alt_count = if pat.kind.is(NodeKind.PatternOr) { pat.children.end - pat.children.begin } else { 1u32 }
            for ai in 0u32..alt_count {
                let sub = if pat.kind.is(NodeKind.PatternOr) { node(parsed, child(parsed, pat, ai)) } else { pat }
                if !sub.kind.is(NodeKind.PatternTuple) && !sub.kind.is(NodeKind.PatternWildcard) { throw unsupported_reason(sub.span, CheckReason.UnsupportedPatternShape) }
            }
        }
    }
    var result: ValueType? = none
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm = node(parsed, parsed.children[position as usize])
        let arm_count = arm.children.end - arm.children.begin
        if arm_count != 2u32 && arm_count != 3u32 { throw unsupported_reason(arm.span, CheckReason.UnsupportedPatternShape) }
        let pat_id = child(parsed, arm, 0u32)
        let pat = node(parsed, pat_id)
        let scope = body.shadows.len()
        let alt_count = if pat.kind.is(NodeKind.PatternOr) { pat.children.end - pat.children.begin } else { 1u32 }
        for ai in 0u32..alt_count {
            let sub_id = if pat.kind.is(NodeKind.PatternOr) { child(parsed, pat, ai) } else { pat_id }
            let sub = node(parsed, sub_id)
            let bind = ai == 0u32
            if sub.kind.is(NodeKind.Name) {
                let sp = try name(bytes, parsed, sub)
                if let present(cidx) = try super.super.super.constant_target(context, context.owner.module_index, sp, sub.span) {
                    match context.constants[cidx].ty {
                        super.super.super.ConstantType.Scalar(sc) if sc.integer_width() != 0u32 || sc.is(Scalar.Bool) => {},
                        _ => { throw CheckError(CheckPhase.Type, sub.span, "constant pattern supports only integer and bool constants") }
                    }
                }
            }
            if sub.kind.is(NodeKind.PatternTuple) {
                var arm_bound = Set<List<u8>>()
                try collect_tuple_arm_bindings(context, sub_id, mut arm_bound)
                let n = (sub.children.end - sub.children.begin) as usize
                if n != elem_types.len() {
                    throw CheckError(CheckPhase.Type, sub.span, "tuple pattern arity does not match subject")
                }
                for ei in 0usize..n {
                    let cid = child(parsed, sub, ei as u32)
                    let cnode = node(parsed, cid)
                    let ety = elem_types[ei]
                    if cnode.kind.is(NodeKind.PatternWildcard) { continue }
                    if cnode.kind.is(NodeKind.PatternLiteral) || cnode.kind.is(NodeKind.PatternRange) ||
                        cnode.kind.is(NodeKind.Boolean) || cnode.kind.is(NodeKind.Integer) ||
                        cnode.kind.is(NodeKind.Character) || cnode.kind.is(NodeKind.Byte) {
                        if value_is_non_scalar(context, ety) {
                            throw CheckError(CheckPhase.Type, cnode.span, "scalar literal pattern cannot match a non-scalar tuple element")
                        }
                        let scalar = value_scalar(context, mut body, ety).or(Scalar.I32)
                        try require_value_type(context, mut body, present(ety), ValueType.Concrete(scalar), cnode.span)
                        if cnode.kind.is(NodeKind.PatternLiteral) || cnode.kind.is(NodeKind.PatternRange) {
                            try check_scalar_pattern(context, mut body, cid, scalar, bind)
                        } else {
                            let lit_vt = try expression(context, mut body, cid, reachable, false, false, present(ValueType.Concrete(scalar)))
                            try require_value_type(context, mut body, lit_vt, ValueType.Concrete(scalar), cnode.span)
                        }
                        continue
                    }
                    if cnode.kind.is(NodeKind.Name) {
                        // Lowering binds each element name from its recorded slot, in every alternative.
                        let sp = try name(bytes, parsed, cnode)
                        if bind {
                            let slot = Binding.Local(body.local_count)
                            body.local_count += 1usize
                            body.bind_local(take sp, Local(present(ety), slot, false))
                            body.record(cid, Fact(present(ety), present(slot), none))
                        } else if let present(existing) = context.resolve(body, sp) {
                            body.record(cid, Fact(present(ety), present(existing.binding), none))
                        }
                    } else if cnode.kind.is(NodeKind.PatternAt) || cnode.kind.is(NodeKind.PatternArray) {
                        let _ = try check_subpattern(context, mut body, cid, ety, false, bind)
                    } else if cnode.kind.is(NodeKind.PatternVariant) || cnode.kind.is(NodeKind.PatternProduct) {
                        if let ValueType.Enumeration(owner) = ety {
                            let _ = try pattern_variant(context, mut body, cid, owner, true, false, bind)
                        } else if let ValueType.Optional(payload) = ety {
                            let arity = cnode.children.end - cnode.children.begin
                            if arity > 0u32 {
                                let tag = node(parsed, child(parsed, cnode, 0u32)).span
                                let alt = try optional_pattern(read bytes[tag.begin as usize..tag.end as usize], arity, cnode.span)
                                if !alt && bind {
                                    let _ = try bind_variant_payload(context, mut body, cnode, context.types.store.copy_value_type(payload), true)
                                }
                            }
                        } else if let ValueType.Outcome(_) = ety {
                            let _ = try check_subpattern(context, mut body, cid, ety, false, bind)
                        } else if let ValueType.Store(_) = ety {
                            let _ = try check_subpattern(context, mut body, cid, ety, false, bind)
                        }
                    } else if cnode.kind.is(NodeKind.PatternOr) {
                        if let ValueType.Enumeration(owner) = ety {
                            for oi in cnode.children.begin..cnode.children.end {
                                let _ = try pattern_variant(context, mut body, parsed.children[oi as usize], owner, true, false, bind && oi == cnode.children.begin)
                            }
                        } else if !value_is_non_scalar(context, ety) {
                            let scalar = value_scalar(context, mut body, ety).or(Scalar.I32)
                            try require_value_type(context, mut body, present(ety), ValueType.Concrete(scalar), cnode.span)
                            try check_scalar_pattern(context, mut body, cid, scalar, bind)
                        } else if is_store_array_or_slice(context, ety) {
                            let _ = try check_subpattern(context, mut body, cid, ety, false, bind)
                        } else if let ValueType.Store(_) = ety {
                            let _ = try check_subpattern(context, mut body, cid, ety, false, bind)
                        }
                    }
                }
            }
        }
        if arm_count == 3u32 {
            let raw_guard = child(parsed, arm, 1u32)
            let guard_expr = if node(parsed, raw_guard).kind.is(NodeKind.Guard) {
                child(parsed, node(parsed, raw_guard), 0u32)
            } else { raw_guard }
            let guard_val = try expression(context, mut body, guard_expr, reachable)
            try require_value_type(context, mut body, guard_val, ValueType.Concrete(Scalar.Bool), node(parsed, guard_expr).span)
        }
        let branch = child(parsed, arm, arm_count - 1u32)
        let arm_expected = if expected.is_present() { expected }
            else if tuple_has_placeholder(context, result) { none }
            else { result }
        let skip_none = arm_expected.is_none() && node(parsed, branch).kind.is(NodeKind.None)
        if !skip_none {
            let value = try match_branch(context, mut body, branch, reachable, byte_view, arm_expected)
            result = try join_branch_values(context, mut body, result, value, node(parsed, branch).span)
        }
        body.restore_scope(scope)
    }
    if covering {
        let covered = try tuple_match_exhaustive(context, body, item, elem_types)
        if !covered { throw CheckError(CheckPhase.Type, item.span, "non-exhaustive match") }
    }
    if let present(final_val) = result {
        for position in (item.children.begin + 1u32)..item.children.end {
            let arm = node(parsed, parsed.children[position as usize])
            let ac = arm.children.end - arm.children.begin
            if ac >= 2u32 {
                rewrite_branch_result(context, mut body, child(parsed, arm, ac - 1u32), final_val)
            }
        }
    }
    result
}

// Whether the unguarded arms of a tuple match cover every value: usefulness over the component
// columns. Bool, enum and optional columns split by constructor, and a variant pattern covers its
// variant whatever its payload sub-patterns are, as the enum match's coverage counts it; any
// other column is covered only by an irrefutable pattern.
fn tuple_match_exhaustive<region r>(read context: Context<region r>, read body: Body, item: SyntaxNode,
    read elem_types: List<ValueType>): bool throws CheckError {
    let parsed = read context.source.syntax
    var rows = List<List<NodeId>>()
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm = node(parsed, parsed.children[position as usize])
        if arm.children.end - arm.children.begin != 2u32 { continue }
        let pat_id = child(parsed, arm, 0u32)
        let pat = node(parsed, pat_id)
        let alt_count = if pat.kind.is(NodeKind.PatternOr) { pat.children.end - pat.children.begin } else { 1u32 }
        for ai in 0u32..alt_count {
            let sub_id = if pat.kind.is(NodeKind.PatternOr) { child(parsed, pat, ai) } else { pat_id }
            let sub = node(parsed, sub_id)
            if sub.kind.is(NodeKind.PatternWildcard) { return true }
            if !sub.kind.is(NodeKind.PatternTuple) || (sub.children.end - sub.children.begin) as usize != elem_types.len() { continue }
            var row = List<NodeId>()
            for ei in 0usize..elem_types.len() { row.push(child(parsed, sub, ei as u32)) }
            rows.push(take row)
        }
    }
    var selected = List<usize>()
    for index in 0usize..rows.len() { selected.push(index) }
    try tuple_rows_exhaustive(context, body, rows, elem_types, selected, 0usize)
}

fn tuple_rows_exhaustive<region r>(read context: Context<region r>, read body: Body, read rows: List<List<NodeId>>,
    read elem_types: List<ValueType>, read selected: List<usize>, column: usize): bool throws CheckError {
    if selected.is_empty() { return false }
    if column == elem_types.len() { return true }
    let ety = elem_types[column]
    let count = tuple_column_constructors(context, ety)
    var heads = Set<usize>()
    var defaults = List<usize>()
    for si in 0usize..selected.len() {
        let index = selected[si]
        let irrefutable = try column_pattern_heads(context, body, rows[index][column], ety, mut heads)
        if irrefutable { defaults.push(index) }
    }
    if count == 0usize || heads.len() < count {
        return try tuple_rows_exhaustive(context, body, rows, elem_types, defaults, column + 1usize)
    }
    for constructor in 0usize..count {
        var specialized = List<usize>()
        for si in 0usize..selected.len() {
            let index = selected[si]
            var covered = Set<usize>()
            let irrefutable = try column_pattern_heads(context, body, rows[index][column], ety, mut covered)
            if irrefutable || covered.contains(constructor) { specialized.push(index) }
        }
        let rest = try tuple_rows_exhaustive(context, body, rows, elem_types, specialized, column + 1usize)
        if !rest { return false }
    }
    true
}

// The enumeration a tuple component column ranges over, if any.
fn tuple_column_enum<region r>(read context: Context<region r>, ety: ValueType): EnumId? {
    match ety {
        ValueType.Enumeration(owner) => present(owner),
        ValueType.Store(tid) => store_enum_id(context, tid),
        _ => none
    }
}

fn tuple_column_is_bool(ety: ValueType): bool {
    match ety {
        ValueType.Concrete(scalar) => scalar.is(Scalar.Bool),
        ValueType.Store(tid) => if let present(scalar) = store_scalar(tid) { scalar.is(Scalar.Bool) } else { false },
        _ => false
    }
}

fn tuple_column_is_optional<region r>(read context: Context<region r>, ety: ValueType): bool {
    match ety {
        ValueType.Optional(_) => true,
        ValueType.Store(tid) => context.types.store.optional_payload(tid).is_present(),
        _ => false
    }
}

// How many constructors a column's type has (false/true, none/present, or the variants); zero
// when only an irrefutable pattern covers it.
fn tuple_column_constructors<region r>(read context: Context<region r>, ety: ValueType): usize {
    if tuple_column_is_bool(ety) || tuple_column_is_optional(context, ety) { return 2usize }
    if let present(owner) = tuple_column_enum(context, ety) {
        return context.declarations[owner.module_index].enumerations[owner.index].variants.len()
    }
    0usize
}

// Adds the constructors a component pattern covers to `heads`; true when it covers every value.
fn column_pattern_heads<region r>(read context: Context<region r>, read body: Body, id: NodeId, ety: ValueType,
    mut heads: Set<usize>): bool throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let pattern = node(parsed, id)
    if pattern.kind.is(NodeKind.PatternWildcard) || pattern.kind.is(NodeKind.Name) || pattern.kind.is(NodeKind.PatternTuple) {
        return true
    }
    if pattern.kind.is(NodeKind.PatternAt) {
        return try column_pattern_heads(context, body, child(parsed, pattern, 1u32), ety, mut heads)
    }
    if pattern.kind.is(NodeKind.PatternOr) {
        var irrefutable = false
        for position in pattern.children.begin..pattern.children.end {
            let alternative = parsed.children[position as usize]
            let whole = try column_pattern_heads(context, body, alternative, ety, mut heads)
            if whole { irrefutable = true }
        }
        return irrefutable
    }
    if tuple_column_is_bool(ety) {
        let spelling = read bytes[pattern.span.begin as usize..pattern.span.end as usize]
        if spelling == b"true" { let _ = heads.insert(1usize) }
        else if spelling == b"false" { let _ = heads.insert(0usize) }
        return false
    }
    if tuple_column_is_optional(context, ety) {
        if pattern.kind.is(NodeKind.None) {
            let _ = heads.insert(0usize)
        } else if pattern.kind.is(NodeKind.PatternVariant) && pattern.children.end > pattern.children.begin {
            let tag = node(parsed, child(parsed, pattern, 0u32)).span
            let tag_spelling = read bytes[tag.begin as usize..tag.end as usize]
            if tag_spelling == b"none" { let _ = heads.insert(0usize) }
            else if tag_spelling == b"present" { let _ = heads.insert(1usize) }
        }
        return false
    }
    if let present(owner) = tuple_column_enum(context, ety), let present(fact) = checked_fact(body, id) {
        if let present(Binding.PayloadPattern(ordinal, _)) = fact.binding {
            let _ = heads.insert(ordinal)
        } else if let present(Binding.PatternVariant(bits)) = fact.binding {
            let variants = read context.declarations[owner.module_index].enumerations[owner.index].variants
            for ordinal in 0usize..variants.len() {
                if variants[ordinal].discriminant_bits == bits {
                    let _ = heads.insert(ordinal)
                    break
                }
            }
        }
    }
    false
}
