import alloc.hash_map.{ Set }
import alloc.vec.List
import nylon_foundation.{ Span }
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, Scalar }
import super.super.super.{ Binding, Body, CheckError, CheckPhase, CheckReason, Context, Fact, Local, ValueType, checked_fact, child, enumeration, expression, name, node, require_cell_result_source }
import super.super.super.syntax_access.unsupported_reason
import super.super.store_support.{ require_value_type, store_enum_id, store_product_id, store_to_data_type, store_tuple_components, store_value_type, value_is_owned }
import super.ScalarInterval
import super.arm_bindings.{ borrowed_payload_move, escaping_arm_binding }
import super.branch_joining.{ join_branch_values, rewrite_branch_result }
import super.exhaustiveness.{ check_array_pattern, check_scalar_pattern, check_subpattern, cover_pattern, domain_max }
import super.store_patterns.{ bind_copy_tuple_pattern, bind_store_tuple_pattern, check_store_sum_pattern, pattern_variant }

fn collect_optional_patterns<region r>(read context: Context<region r>, id: NodeId, mut patterns: List<NodeId>): Unit {
    let parsed = read context.source.syntax
    let item = node(parsed, id)
    if item.kind.is(NodeKind.PatternOr) {
        for index in item.children.begin..item.children.end {
            collect_optional_patterns(context, parsed.children[index as usize], mut patterns)
        }
    } else if item.kind.is(NodeKind.PatternAt) && item.children.end - item.children.begin == 2u32 {
        collect_optional_patterns(context, child(parsed, item, 1u32), mut patterns)
    } else { patterns.push(id) }
}

fn optional_tag<region r>(read context: Context<region r>, id: NodeId): bool? {
    let parsed = read context.source.syntax
    let item = node(parsed, id)
    if item.kind.is(NodeKind.None) { return present(false) }
    if !item.kind.is(NodeKind.PatternVariant) || item.children.end == item.children.begin { return none }
    let tag = node(parsed, child(parsed, item, 0u32)).span
    let bytes = context.source.bytes.as_slice()
    let spelling = read bytes[tag.begin as usize..tag.end as usize]
    if spelling == b"none" && item.children.end - item.children.begin == 1u32 { present(false) }
    else if spelling == b"present" && item.children.end - item.children.begin == 2u32 { present(true) }
    else { none }
}

fn optional_enum_pattern<region r>(read context: Context<region r>, read body: Body, id: NodeId,
    count: usize, nominal: bool): (usize, u32)? {
    let parsed = read context.source.syntax
    let present(fact) = checked_fact(body, id) else { return none }
    let present(binding) = fact.binding else { return none }
    if let Binding.PayloadPattern(ordinal, first) = binding {
        if ordinal < count { return present((ordinal, first)) }
    } else if let Binding.PatternVariant(bits) = binding {
        if !nominal {
            if bits < count as u128 { return present((bits as usize, node(parsed, id).children.end)) }
        } else if let present(ValueType.Enumeration(owner)) = fact.scalar {
            let variants = read context.declarations[owner.module_index].enumerations[owner.index].variants
            for ordinal in 0usize..variants.len() {
                if variants[ordinal].discriminant_bits == bits { return present((ordinal, node(parsed, id).children.end)) }
            }
        }
    }
    none
}

fn optional_pattern_irrefutable<region r>(read context: Context<region r>, id: NodeId): bool {
    let parsed = read context.source.syntax
    let item = node(parsed, id)
    if item.kind.is(NodeKind.PatternWildcard) || item.kind.is(NodeKind.Name) { return true }
    if item.kind.is(NodeKind.PatternRest) { return true }
    if item.kind.is(NodeKind.PatternField) {
        if item.children.end - item.children.begin == 1u32 { return true }
        return optional_pattern_irrefutable(context, child(parsed, item, 1u32))
    }
    false
}

fn optional_enum_coverage<region r>(read context: Context<region r>, read body: Body,
    read patterns: List<NodeId>, ty: DataType): bool throws CheckError {
    let parsed = read context.source.syntax
    let DataType.Store(tid) = ty else { return false }
    let owner = store_enum_id(context, tid)
    let count = if let present(owner) = owner {
        context.declarations[owner.module_index].enumerations[owner.index].variants.len()
    } else if context.types.store.is_sum(tid) {
        context.types.store.product(tid).variants.len()
    } else { return false }
    var covered = Set<usize>()
    for ordinal in 0usize..count {
        var field = List<NodeId>()
        var complete = false
        var split = false
        var field_count = if let present(owner) = owner {
            context.declarations[owner.module_index].enumerations[owner.index].variants[ordinal].types.len()
        } else { context.types.store.product(tid).variants[ordinal].fields.len() }
        for id in patterns.as_slice() {
            let present((matched, first)) = optional_enum_pattern(context, body, id, count, owner.is_present()) else { continue }
            if matched != ordinal { continue }
            let item = node(parsed, id)
            var refutable = 0usize
            var refutable_id: NodeId? = none
            for position in first..item.children.end {
                let child_id = parsed.children[position as usize]
                if !optional_pattern_irrefutable(context, child_id) {
                    refutable += 1usize
                    refutable_id = present(child_id)
                }
            }
            if refutable == 0usize { complete = true; break }
            if field_count == 1usize && refutable == 1usize, let present(child_id) = refutable_id {
                let child_node = node(parsed, child_id)
                if child_node.kind.is(NodeKind.PatternField) {
                    field.push(child(parsed, child_node, 1u32))
                } else { field.push(child_id) }
            } else { split = true }
        }
        if complete { let _ = covered.insert(ordinal) }
        else if field_count == 1usize && !field.is_empty() && !split {
            let ty = if let present(owner) = owner {
                context.declarations[owner.module_index].enumerations[owner.index].variants[ordinal].types[0usize]
            } else {
                let field_index = context.types.store.product(tid).variants[ordinal].fields[0usize] as usize
                DataType.Store(context.types.store.product(tid).fields[field_index].ty)
            }
            if try optional_payload_coverage(context, body, field, ty) { let _ = covered.insert(ordinal) }
        }
    }
    covered.len() == count
}

fn optional_outcome_coverage<region r>(read context: Context<region r>, read body: Body,
    read patterns: List<NodeId>, ok: DataType, err: DataType): bool throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    var successes = List<NodeId>()
    var errors = List<NodeId>()
    for id in patterns.as_slice() {
        let item = node(parsed, id)
        if !item.kind.is(NodeKind.PatternVariant) || item.children.end - item.children.begin != 2u32 { continue }
        let tag = node(parsed, child(parsed, item, 0u32)).span
        let spelling = read bytes[tag.begin as usize..tag.end as usize]
        if spelling == b"success" { successes.push(child(parsed, item, 1u32)) }
        else if spelling == b"failure" { errors.push(child(parsed, item, 1u32)) }
    }
    !successes.is_empty() && !errors.is_empty() &&
        (try optional_payload_coverage(context, body, successes, ok)) &&
        (try optional_payload_coverage(context, body, errors, err))
}

fn optional_payload_coverage<region r>(read context: Context<region r>, read body: Body,
    read patterns: List<NodeId>, ty: DataType): bool throws CheckError {
    let parsed = read context.source.syntax
    var flattened = List<NodeId>()
    for id in patterns.as_slice() { collect_optional_patterns(context, id, mut flattened) }
    for id in flattened.as_slice() {
        let item = node(parsed, id)
        if item.kind.is(NodeKind.PatternWildcard) || item.kind.is(NodeKind.Name) { return true }
    }
    if let present(payload) = context.types.store.optional_payload_of(ty) {
        return try optional_coverage(context, body, flattened, context.types.store.copy_value_type(payload))
    }
    if let DataType.Store(tid) = ty, let present(payload) = context.types.store.optional_payload(tid) {
        return try optional_coverage(context, body, flattened, store_to_data_type(context, payload))
    }
    if let present(outcome) = context.types.store.outcome_of(ty) {
        return try optional_outcome_coverage(context, body, flattened, context.types.store.effect_value_type(outcome.ok),
            context.types.store.effect_value_type(outcome.err))
    }
    if let DataType.Store(tid) = ty, let present((ok, err)) = context.types.store.outcome_parts(tid) {
        return try optional_outcome_coverage(context, body, flattened, store_to_data_type(context, ok), store_to_data_type(context, err))
    }
    if let DataType.Store(tid) = ty, store_enum_id(context, tid).is_present() || context.types.store.is_sum(tid) {
        return try optional_enum_coverage(context, body, flattened, ty)
    }
    if let present(scalar) = ty.scalar() {
        var ranges = List<ScalarInterval>()
        var redundant = List<Span>()
        for id in flattened.as_slice() {
            let _ = try cover_pattern(context, body, id, scalar, mut ranges, mut redundant)
        }
        return ranges.len() == 1usize && ranges[0usize].low == 0u128 && ranges[0usize].high == domain_max(scalar)
    }
    false
}

fn optional_coverage<region r>(read context: Context<region r>, read body: Body,
    read patterns: List<NodeId>, payload: DataType): bool throws CheckError {
    let parsed = read context.source.syntax
    var absent = false
    var present_patterns = List<NodeId>()
    for id in patterns.as_slice() {
        let item = node(parsed, id)
        if item.kind.is(NodeKind.PatternWildcard) || item.kind.is(NodeKind.Name) { return true }
        if let present(tag) = optional_tag(context, id) {
            if tag { present_patterns.push(child(parsed, item, 1u32)) } else { absent = true }
        }
    }
    if !absent || present_patterns.is_empty() { return false }
    try optional_payload_coverage(context, body, present_patterns, payload)
}

internal fn bind_variant_payload<region r>(read context: Context<region r>, mut body: Body, pattern: SyntaxNode,
    payload: DataType, tuple: bool = false, writable: bool = false, register_bindings: bool = true,
    read_payload: bool = false): usize? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let id = child(parsed, pattern, 1u32)
    let subpattern = node(parsed, id)
    if subpattern.kind.is(NodeKind.PatternWildcard) { return none }
    if subpattern.kind.is(NodeKind.None) {
        if context.types.store.optional_payload_of(payload).is_present() { return none }
        if let DataType.Store(tid) = payload, context.types.store.optional_payload(tid).is_present() { return none }
        throw unsupported_reason(subpattern.span, CheckReason.InvalidOptionalPattern)
    }
    let payload_scalar = payload.scalar()
    if let present(scalar) = payload_scalar,
        subpattern.kind.is(NodeKind.PatternLiteral) || subpattern.kind.is(NodeKind.PatternRange) ||
        subpattern.kind.is(NodeKind.PatternAt) || subpattern.kind.is(NodeKind.PatternOr) {
        try check_scalar_pattern(context, mut body, id, scalar, register_bindings)
        return none
    }
    if subpattern.kind.is(NodeKind.PatternArray) {
        let _ = try check_array_pattern(context, mut body, id, ValueType.from_data(context.types.store, payload), false, register_bindings)
        return none
    }
    if subpattern.kind.is(NodeKind.PatternAt) {
        let _ = try check_subpattern(context, mut body, id, ValueType.from_data(context.types.store, payload), !read_payload, register_bindings)
        return none
    }
    if tuple && subpattern.kind.is(NodeKind.PatternTuple) {
        if let present(_) = context.types.store.read_product_place(payload) { throw unsupported_reason(subpattern.span, CheckReason.UnsupportedPatternPayload) }
        if let DataType.Store(tid) = payload {
            if let present(product) = store_product_id(context, tid) {
                try bind_copy_tuple_pattern(context, mut body, id, product, register_bindings)
                return none
            }
            if let present(elems) = store_tuple_components(context, tid) {
                try bind_store_tuple_pattern(context, mut body, id, tid, elems.as_slice(), register_bindings)
                return none
            }
        }
        throw CheckError(CheckPhase.Type, subpattern.span, "tuple pattern requires a tuple value")
    }
    if subpattern.kind.is(NodeKind.PatternVariant) || subpattern.kind.is(NodeKind.PatternProduct) {
        if let present(nested) = context.types.store.enumeration_of(payload) {
            let _ = try pattern_variant(context, mut body, id, nested, true, read_payload, register_bindings)
            return none
        }
        if let present(opt_payload) = context.types.store.optional_payload_of(payload) {
            let sub_arity = subpattern.children.end - subpattern.children.begin
            if sub_arity == 0u32 { throw unsupported_reason(subpattern.span, CheckReason.InvalidOptionalPattern) }
            let sub_tag = node(parsed, child(parsed, subpattern, 0u32)).span
            let sub_alt = try optional_pattern(read bytes[sub_tag.begin as usize..sub_tag.end as usize], sub_arity, subpattern.span)
            if !sub_alt {
                let _ = try bind_variant_payload(context, mut body, subpattern, context.types.store.copy_value_type(opt_payload), true, false,
                    register_bindings, read_payload)
            }
            return none
        }
        if let present(outcome) = context.types.store.outcome_of(payload) {
            let sub_arity = subpattern.children.end - subpattern.children.begin
            if sub_arity != 2u32 { throw unsupported_reason(subpattern.span, CheckReason.InvalidOutcomePattern) }
            let sub_tag = node(parsed, child(parsed, subpattern, 0u32)).span
            let sp = read bytes[sub_tag.begin as usize..sub_tag.end as usize]
            if sp != b"success" && sp != b"failure" { throw unsupported_reason(subpattern.span, CheckReason.InvalidOutcomePattern) }
            let branch_payload = if sp == b"failure" { outcome.err } else { outcome.ok }
            let _ = try bind_variant_payload(context, mut body, subpattern, context.types.store.effect_value_type(branch_payload), true, false,
                register_bindings, read_payload)
            return none
        }
        if let DataType.Store(tid) = payload {
            if let present(nested) = store_enum_id(context, tid) {
                let _ = try pattern_variant(context, mut body, id, nested, true, read_payload, register_bindings)
                return none
            }
            if let present(opt_tid) = context.types.store.optional_payload(tid) {
                let sub_arity = subpattern.children.end - subpattern.children.begin
                if sub_arity == 0u32 { throw unsupported_reason(subpattern.span, CheckReason.InvalidOptionalPattern) }
                let sub_tag = node(parsed, child(parsed, subpattern, 0u32)).span
                let sub_alt = try optional_pattern(read bytes[sub_tag.begin as usize..sub_tag.end as usize], sub_arity, subpattern.span)
                if !sub_alt {
                    let _ = try bind_variant_payload(context, mut body, subpattern, store_to_data_type(context, opt_tid), true, false,
                        register_bindings, read_payload)
                }
                return none
            }
            if let present((ok_tid, err_tid)) = context.types.store.outcome_parts(tid) {
                let sub_arity = subpattern.children.end - subpattern.children.begin
                if sub_arity != 2u32 { throw unsupported_reason(subpattern.span, CheckReason.InvalidOutcomePattern) }
                let sub_tag = node(parsed, child(parsed, subpattern, 0u32)).span
                let sp = read bytes[sub_tag.begin as usize..sub_tag.end as usize]
                if sp != b"success" && sp != b"failure" { throw unsupported_reason(subpattern.span, CheckReason.InvalidOutcomePattern) }
                let pay_tid = if sp == b"failure" { err_tid } else { ok_tid }
                let _ = try bind_variant_payload(context, mut body, subpattern, store_to_data_type(context, pay_tid), true, false,
                    register_bindings, read_payload)
                return none
            }
            if context.types.store.is_sum(tid) {
                let _ = try check_store_sum_pattern(context, mut body, id, tid, true, read_payload, register_bindings)
                return none
            }
        }
    }
    if subpattern.kind.is(NodeKind.PatternOr) {
        if let DataType.Store(tid) = payload, let present(nested) = store_enum_id(context, tid) {
            for oi in subpattern.children.begin..subpattern.children.end {
                let _ = try pattern_variant(context, mut body, parsed.children[oi as usize], nested, true, read_payload,
                        register_bindings && oi == subpattern.children.begin)
            }
            return none
        }
        if context.types.store.optional_payload_of(payload).is_present() || context.types.store.outcome_of(payload).is_present() {
            for oi in subpattern.children.begin..subpattern.children.end {
                let _ = try check_subpattern(context, mut body, parsed.children[oi as usize], ValueType.from_data(context.types.store, payload),
                    !read_payload, register_bindings && oi == subpattern.children.begin, writable)
            }
            return none
        }
        if let DataType.Store(tid) = payload,
            context.types.store.optional_payload(tid).is_present() || context.types.store.outcome_parts(tid).is_present() {
            for oi in subpattern.children.begin..subpattern.children.end {
                let _ = try check_subpattern(context, mut body, parsed.children[oi as usize], store_value_type(context, tid),
                    !read_payload, register_bindings && oi == subpattern.children.begin, writable)
            }
            return none
        }
    }
    if subpattern.kind.is(NodeKind.PatternLiteral) || subpattern.kind.is(NodeKind.Boolean) ||
        subpattern.kind.is(NodeKind.Integer) || subpattern.kind.is(NodeKind.Character) || subpattern.kind.is(NodeKind.Byte) {
        return none
    }
    if !subpattern.kind.is(NodeKind.Name) { throw unsupported_reason(subpattern.span, CheckReason.UnsupportedPattern) }
    if !register_bindings {
        let spelling = try name(bytes, parsed, subpattern)
        if let present(existing) = context.resolve(body, spelling), let Binding.Local(index) = existing.binding { return present(index) }
        throw unsupported_reason(subpattern.span, CheckReason.UnsupportedPatternBinding)
    }
    let index = body.local_count
    body.local_count += 1usize
    let is_bridge_store = context.types.store.array_of(payload).is_present() || context.types.store.optional_payload_of(payload).is_present() || context.types.store.outcome_of(payload).is_present() ||
        context.types.store.text_backing_of(payload).is_present() || context.types.store.tracked_slice_of(payload).is_present() ||
        context.types.store.mutable_bytes_of(payload).is_present() || context.types.store.region_product_of(payload).is_present() ||
        context.types.store.exclusive_byte_descriptor_of(payload).is_present()
    let local_val = if is_bridge_store {
        ValueType.from_result(context.types.store, payload)
    } else if read_payload, let DataType.Store(tid) = payload, !context.types.store.is_copy(tid),
        let present(product) = store_product_id(context, tid) {
        ValueType.ReadProduct(product)
    } else if writable {
        if let present((p, _)) = context.types.store.product_place(payload) { ValueType.Product(p) }
        else {
            let tid = payload.id()
            store_value_type(context, tid)
        }
    } else {
        let tid = payload.id()
        store_value_type(context, tid)
    }
    let sp = try name(bytes, parsed, subpattern)
    if !register_bindings {
        let present(existing) = context.resolve(body, sp) else {
            throw CheckError(CheckPhase.Type, subpattern.span, "or-pattern alternatives must bind identical names")
        }
        return if let Binding.Local(idx) = existing.binding { present(idx) } else { none }
    }
    body.bind_local(take sp,
        Local(present(local_val), Binding.Local(index), writable))
    if read_payload, let present(enumeration) = context.types.store.enumeration_of(payload),
        !context.declarations[enumeration.module_index].enumerations[enumeration.index].copyable {
        let key = index
        let _ = body.read_enum_bindings.insert(key)
    }
    present(index)
}

pub parent fn match_branch<region r>(read context: Context<region r>, mut body: Body, branch: NodeId,
    reachable: bool, byte_view: bool, expected: ValueType?): ValueType? throws CheckError {
    try expression(context, mut body, branch, reachable, byte_view, false, expected)
}

pub parent fn check_tagged_match<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    positive: DataType, negative: DataType?, reachable: bool, byte_view: bool, expected: ValueType?,
    source: usize? = none, returning: bool = false, scrutinee: ValueType? = none,
    read_payload: bool = false, writable: bool = false, never_failure: bool = false): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let (has_source, source_index) = match source {
        present(index) => (true, index),
        none => (false, 0usize)
    }
    var succeeded = false
    var failed = never_failure
    var nested_ok = 0usize
    var nested_err = 0usize
    var covered_errors = Set<usize>()
    var optional_patterns = List<NodeId>()
    let owned_error = if let present(DataType.Store(tid)) = negative, !context.types.store.is_copy(tid),
            let present(owner) = store_enum_id(context, tid) { present(owner) }
        else { none }
    var result: ValueType? = none
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm = node(parsed, parsed.children[position as usize])
        let id = child(parsed, arm, 0u32)
        let pattern = node(parsed, id)
        let arm_count = arm.children.end - arm.children.begin
        if arm_count != 2u32 && arm_count != 3u32 { throw unsupported_reason(pattern.span, CheckReason.InvalidPatternShape) }
        if negative.is_none() && arm_count == 2u32 { collect_optional_patterns(context, id, mut optional_patterns) }
        if pattern.kind.is(NodeKind.PatternWildcard) {
            succeeded = true
            failed = true
            let branch = child(parsed, arm, arm_count - 1u32)
            let arm_expected = if expected.is_present() { expected }
                else if tuple_has_placeholder(context, result) { none }
                else { result }
            let skip_none = arm_expected.is_none() && node(parsed, branch).kind.is(NodeKind.None)
            if !skip_none {
                let value = try match_branch(context, mut body, branch, reachable, byte_view, arm_expected)
                result = try join_branch_values(context, mut body, result, value, node(parsed, branch).span)
            }
            continue
        }
        if pattern.kind.is(NodeKind.Name) {
            succeeded = true
            failed = true
            let mark = body.shadows.len()
            let sp = try name(bytes, parsed, pattern)
            let slot = Binding.Local(body.local_count)
            body.local_count += 1usize
            body.bind_local(take sp, Local(scrutinee, slot, writable))
            body.record(id, Fact(scrutinee, present(slot), none))
            let branch = child(parsed, arm, arm_count - 1u32)
            let arm_expected = if expected.is_present() { expected }
                else if tuple_has_placeholder(context, result) { none }
                else { result }
            let skip_none = arm_expected.is_none() && node(parsed, branch).kind.is(NodeKind.None)
            if !skip_none {
                let value = try match_branch(context, mut body, branch, reachable, byte_view, arm_expected)
                result = try join_branch_values(context, mut body, result, value, node(parsed, branch).span)
            }
            body.restore_scope(mark)
            continue
        }
        if pattern.kind.is(NodeKind.PatternAt) {
            let mark = body.shadows.len()
            let name_id = child(parsed, pattern, 0u32)
            let sub_id = child(parsed, pattern, 1u32)
            let sp = try name(bytes, parsed, node(parsed, name_id))
            let slot = Binding.Local(body.local_count)
            body.local_count += 1usize
            body.bind_local(take sp, Local(scrutinee, slot, writable))
            body.record(name_id, Fact(scrutinee, present(slot), none))
            let sub_pat = node(parsed, sub_id)
            if sub_pat.kind.is(NodeKind.PatternWildcard) {
                succeeded = true
                failed = true
            } else {
                let sub_arity = sub_pat.children.end - sub_pat.children.begin
                if !sub_pat.kind.is(NodeKind.PatternVariant) || sub_arity == 0u32 { throw unsupported_reason(sub_pat.span, CheckReason.InvalidPatternShape) }
                let sub_tag = node(parsed, child(parsed, sub_pat, 0u32)).span
                let sub_sp = read bytes[sub_tag.begin as usize..sub_tag.end as usize]
                let alternate = if negative.is_present() {
                    if sub_arity != 2u32 || (sub_sp != b"success" && sub_sp != b"failure") { throw unsupported_reason(sub_pat.span, CheckReason.InvalidOutcomePattern) }
                    sub_sp == b"failure"
                } else { try optional_pattern(sub_sp, sub_arity, sub_pat.span) }
                if alternate { nested_err += 1usize } else { nested_ok += 1usize }
                let payload = if alternate { negative } else { present(positive) }
                let index = if let present(ty) = payload {
                    try bind_variant_payload(context, mut body, sub_pat, ty, true, writable, true, read_payload)
                } else { none }
                body.record(sub_id, Fact(none, present(Binding.TaggedPattern(alternate, index)), none))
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
            body.restore_scope(mark)
            continue
        }
        if pattern.kind.is(NodeKind.PatternOr) {
            let mark = body.shadows.len()
            let alt_count = pattern.children.end - pattern.children.begin
            for ai in 0u32..alt_count {
                let sub_id = child(parsed, pattern, ai)
                let sub = node(parsed, sub_id)
                let sub_arity = sub.children.end - sub.children.begin
                if sub.kind.is(NodeKind.None) && !negative.is_present() {
                    nested_err += 1usize
                    continue
                }
                if !sub.kind.is(NodeKind.PatternVariant) || sub_arity == 0u32 { throw unsupported_reason(sub.span, CheckReason.InvalidPatternShape) }
                let sub_tag = node(parsed, child(parsed, sub, 0u32)).span
                let sub_sp = read bytes[sub_tag.begin as usize..sub_tag.end as usize]
                let sub_alt = if negative.is_present() { sub_sp == b"failure" } else { try optional_pattern(sub_sp, sub_arity, sub.span) }
                if sub_alt { nested_err += 1usize } else { nested_ok += 1usize }
                let payload = if sub_alt { negative } else { present(positive) }
                if sub_arity > 1u32, let present(ty) = payload {
                    let _ = try bind_variant_payload(context, mut body, sub, ty, true, writable, ai == 0u32, read_payload)
                }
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
            body.restore_scope(mark)
            continue
        }
        let arity = pattern.children.end - pattern.children.begin
        if !pattern.kind.is(NodeKind.PatternVariant) || arity == 0u32 { throw unsupported_reason(pattern.span, CheckReason.InvalidPatternShape) }
        let tag = node(parsed, child(parsed, pattern, 0u32)).span
        let spelling = read bytes[tag.begin as usize..tag.end as usize]
        let alternate = if negative.is_present() {
            if arity != 2u32 || (spelling != b"success" && spelling != b"failure") { throw unsupported_reason(pattern.span, CheckReason.InvalidOutcomePattern) }
            spelling == b"failure"
        } else { try optional_pattern(spelling, arity, pattern.span) }
        let nested_sub = arm_count == 3u32 || (arity == 2u32 && {
            let sub = node(parsed, child(parsed, pattern, 1u32))
            sub.kind.is(NodeKind.PatternVariant) || sub.kind.is(NodeKind.PatternProduct) || sub.kind.is(NodeKind.PatternOr) || sub.kind.is(NodeKind.PatternLiteral) ||
                sub.kind.is(NodeKind.PatternRange) || sub.kind.is(NodeKind.PatternAt) || sub.kind.is(NodeKind.PatternArray) ||
                sub.kind.is(NodeKind.None) || sub.kind.is(NodeKind.Boolean) || sub.kind.is(NodeKind.Integer) || sub.kind.is(NodeKind.Character) || sub.kind.is(NodeKind.Byte)
        })
        if !nested_sub && ((alternate && failed) || (!alternate && succeeded)) {
            throw CheckError(CheckPhase.Type, arm.span, "unreachable match arm")
        }
        if !nested_sub { if alternate { failed = true } else { succeeded = true } }
        else { if alternate { nested_err += 1usize } else { nested_ok += 1usize } }
        let mark = body.shadows.len()
        let payload = if alternate { negative } else { present(positive) }
        let index = if let present(ty) = payload {
            try bind_variant_payload(context, mut body, pattern, ty, true, writable, true, read_payload)
        } else { none }
        if alternate && arm_count == 2u32, let present(owner) = owned_error, nested_sub {
            let sub = child(parsed, pattern, 1u32)
            if let present(fact) = checked_fact(body, sub), let present(Binding.PayloadPattern(ordinal, first)) = fact.binding {
                var irrefutable = true
                for position in first..node(parsed, sub).children.end {
                    let kind = node(parsed, parsed.children[position as usize]).kind
                    if !kind.is(NodeKind.Name) && !kind.is(NodeKind.PatternWildcard) { irrefutable = false; break }
                }
                if irrefutable { let _ = covered_errors.insert(ordinal) }
            }
            if covered_errors.len() == context.declarations[owner.module_index].enumerations[owner.index].variants.len() {
                failed = true
            }
        }
        if has_source, let present(index) = index {
            let origin = source_index
            let _ = body.cell_arm_sources.insert(index, origin)
        }
        body.record(id, Fact(none, present(Binding.TaggedPattern(alternate, index)), none))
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
            let escaping_read = if let present(ValueType.ReadProduct(_)) = value { true }
                else if let present(ValueType.Enumeration(_)) = value,
                    let present(fact) = checked_fact(body, branch),
                    let present(Binding.Local(slot)) = fact.binding {
                    body.read_enum_bindings.contains(slot)
                } else { false }
            if escaping_read && (read_payload || if let present(_) = context.types.store.read_product_place(positive) { true } else { false }) {
                if let present(wanted) = expected, value_is_owned(context, present(wanted)) {
                    if let present(binding) = escaping_arm_binding(context, arm, branch) {
                        let bytes = context.source.bytes.as_slice()
                        throw borrowed_payload_move(mut body, binding, read bytes[binding.span.begin as usize..binding.span.end as usize])
                    }
                    throw CheckError(CheckPhase.Ownership, node(parsed, branch).span, "a readonly match payload cannot escape its arm")
                }
                if has_source && !body.required_constant &&
                    context.owner.index < context.declarations[context.owner.module_index].functions.len() {
                    let fn_sig = read context.declarations[context.owner.module_index].functions[context.owner.index]
                    if fn_sig.result_source != present(source_index) {
                        if returning || fn_sig.result_source.is_none() {
                            throw CheckError(CheckPhase.Region, node(parsed, branch).span, "returned cell payload must come from the declared input source")
                        }
                    } else {
                        let origin = source_index
                        try require_cell_result_source(parsed, body, branch, origin)
                    }
                }
            }
            result = try join_branch_values(context, mut body, result, value, node(parsed, branch).span)
        }
        if has_source, let present(index) = index {
            let _ = body.cell_arm_sources.remove(index)
        }
        body.restore_scope(mark)
    }
    if negative.is_none() {
        if !(try optional_coverage(context, body, optional_patterns, positive)) {
            throw CheckError(CheckPhase.Type, item.span, "non-exhaustive match")
        }
    } else if (!succeeded && nested_ok < 2usize) || (!failed && (owned_error.is_present() || nested_err < 2usize)) {
        throw CheckError(CheckPhase.Type, item.span, "non-exhaustive match")
    }
    if let present(final_val) = result {
        for position in (item.children.begin + 1u32)..item.children.end {
            let arm = node(parsed, parsed.children[position as usize])
            let arm_count = arm.children.end - arm.children.begin
            if arm_count >= 2u32 {
                rewrite_branch_result(context, mut body, child(parsed, arm, arm_count - 1u32), final_val)
            }
        }
    }
    result
}

internal fn optional_pattern(read spelling: [u8], arity: u32, span: Span): bool throws CheckError {
    if read spelling == b"present" && arity == 2u32 { false }
    else if read spelling == b"none" && arity == 1u32 { true }
    else { throw unsupported_reason(span, CheckReason.InvalidOptionalPattern) }
}

internal fn tuple_has_placeholder<region r>(read context: Context<region r>, value: ValueType?): bool {
    let present(val) = value else { return false }
    let id = match val {
        ValueType.Product(p) => p,
        ValueType.Optional(nylon_types.CopyPayload.Product(p)) => p,
        _ => { return false }
    }
    let kind = context.declarations[id.module_index].products[id.index].members.kind
    if !kind.is(NodeKind.Tuple) { return false }
    for field in context.layouts[id.module_index][id.index].fields.as_slice() {
        if context.types.store.is_unresolved_none(field.field_type.id()) {
            return true
        }
    }
    false
}
