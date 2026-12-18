import alloc.hash_map.{ Map, Set }
import alloc.vec.List
import nylon_foundation.{ Span }
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ EffectPayload, FieldType, Pointee, PointerAccess, Scalar, SliceBacking, SliceElement }
import super.super.super.{ Binding, Body, CellSource, CheckError, CheckPhase, CheckReason, Context, Fact, Local, ValueType, checked_fact, checked_place, child, expression, node, operator_span, optional_cell_match, require_type, take_owned_place, ungroup, unsupported_reason }
import super.super.loans.LoanMode
import super.super.places.loan_place
import super.super.store_support.{ require_value_type, store_enum_id, store_scalar, store_to_data_type, store_tuple_components, store_unwrap_view, store_value_type, value_is_owned }
import super.{ ScalarInterval }
import super.arm_bindings.{ borrowed_payload_move, escaping_arm_binding, pattern_enum_in_context }
import super.branch_joining.{ join_branch_values, rewrite_branch_result }
import super.exhaustiveness.{ check_scalar_pattern, check_subpattern, cover_pattern, domain_max, is_store_array_or_slice }
import super.store_patterns.{ bind_store_tuple_pattern, check_store_sum_pattern, pattern_variant }
import super.tuple_arms.{ check_tuple_arms }
import super.variant_matching.{ check_tagged_match, match_branch, tuple_has_placeholder }

internal fn check_match<region r>(read context: Context<region r>, mut body: Body, id: NodeId, item: SyntaxNode,
    reachable: bool, byte_view: bool, expected: ValueType?): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let scrutinee = child(parsed, item, 0u32)
    let source = node(parsed, scrutinee)
    let bytes = context.source.bytes.as_slice()
    var taking = false
    var mutating = false
    if let present(token) = item.operation {
        let access = parsed.tokens[token as usize].span
        let op_sp = read bytes[access.begin as usize..access.end as usize]
        if op_sp == b"take" { taking = true }
        else if op_sp == b"mut" { mutating = true }
        else { throw unsupported_reason(access, CheckReason.UnsupportedMatchAccess) }
    }
    if !taking && !mutating, let present((storage, payload)) = try optional_cell_match(context, body, scrutinee) {
        let source = if let CellSource.Parameter(index) = storage { present(index) } else { none }
        let returning = if let present(tail) = body.cell_return_match { tail.index == id.index } else { false }
        if returning && !body.required_constant &&
            context.owner.index < context.declarations[context.owner.module_index].functions.len() &&
            source != context.declarations[context.owner.module_index].functions[context.owner.index].result_source {
            throw CheckError(CheckPhase.Region, item.span, "returned cell payload must come from the declared input source")
        }
        body.record(scrutinee, Fact(none, present(Binding.ReadOptionalCell(storage, payload)), none))
        return try check_tagged_match(context, mut body, item, context.types.store.place(Pointee.Product(payload), PointerAccess.Read), none, reachable, byte_view,
            expected, source, returning)
    }
    let explicit_read = source.kind.is(NodeKind.Unary) && {
        let access = try operator_span(parsed, source)
        read bytes[access.begin as usize..access.end as usize] == b"read"
    }
    if !taking && source.kind.is(NodeKind.Tuple) {
        var elem_types = List<ValueType>()
        for ti in source.children.begin..source.children.end {
            let tv = try expression(context, mut body, parsed.children[ti as usize], reachable, false, false, none, false, false, true)
            let present(t) = tv else { return none }
            elem_types.push(t)
        }
        return try check_tuple_arms(context, mut body, item, elem_types, reachable, byte_view, expected, false)
    }
    let enclosing_capture = body.scoped_slice_capture
    body.scoped_slice_capture = if source.kind.is(NodeKind.Capture) {
        present(ungroup(parsed, child(parsed, source, 0u32)))
    } else { none }
    let input = if taking {
        let value = try take_owned_place(context, mut body, scrutinee, scrutinee, reachable, true)
        if value.is_present() { value } else { try expression(context, mut body, scrutinee, reachable) }
    } else if mutating {
        var mutable_enum_place = false
        if let present(place) = try checked_place(context, mut body, scrutinee) {
            try loan_place(mut body, place, id, scrutinee, source.span, reachable, LoanMode.Exclusive)
            let owner = match place.target.scalar {
                present(ValueType.Enumeration(owner)) => present(owner),
                present(ValueType.Store(tid)) => store_enum_id(context, tid),
                _ => none
            }
            if let present(owner) = owner {
                mutable_enum_place = context.declarations[owner.module_index].enumerations[owner.index].has_payloads
            }
        }
        let input = try expression(context, mut body, scrutinee, reachable, false, false, none, false, false, true)
        if mutable_enum_place { body.record(scrutinee, Fact(input, present(Binding.ReadMatchPlace(scrutinee)), none)) }
        input
    } else if explicit_read {
        let operand = child(parsed, source, 0u32)
        if let present(place) = try checked_place(context, mut body, operand, true) {
            if let present(ValueType.Optional(payload)) = place.target.scalar {
                let op_node = node(parsed, ungroup(parsed, operand))
                let read_opt_bind = if op_node.kind.is(NodeKind.Field),
                    let nylon_types.CopyPayload.Product(_) = payload,
                    let Binding.Project(_, member) | Binding.ProjectPlace(_, member) | Binding.LoadField(_, member) = place.target.binding {
                    present(Binding.OptionalFieldCell(member, child(parsed, op_node, 0u32), operand))
                } else { none }
                body.record(scrutinee, Fact(place.target.scalar, read_opt_bind, none))
                place.target.scalar
            } else if let present(ValueType.Outcome(_)) = place.target.scalar {
                body.record(scrutinee, Fact(place.target.scalar, none, none))
                place.target.scalar
            } else if let present(ValueType.Store(tid)) = place.target.scalar,
                context.types.store.is_optional(tid) || context.types.store.is_outcome(tid) {
                body.record(scrutinee, Fact(place.target.scalar, none, none))
                place.target.scalar
            } else if let present(ValueType.Store(tid)) = place.target.scalar,
                context.types.store.is_sum(tid), store_enum_id(context, tid).is_none() {
                body.record(scrutinee, Fact(place.target.scalar, present(Binding.ReadMatchPlace(operand)), none))
                place.target.scalar
            } else {
                let owner = try pattern_enum_in_context(context, place.target.scalar, source.span)
                let definition = read context.declarations[owner.module_index].enumerations[owner.index]
                if definition.copyable && !definition.has_payloads { throw unsupported_reason(source.span, CheckReason.UnsupportedPatternType) }
                body.record(scrutinee, Fact(place.target.scalar, present(Binding.ReadMatchPlace(operand)), none))
                place.target.scalar
            }
        } else {
            let v = try expression(context, mut body, operand, reachable, false, false, none, false, false, true)
            body.record(scrutinee, Fact(v, none, none))
            v
        }
    } else { try expression(context, mut body, scrutinee, reachable, false, false, none, false, false, true) }
    body.scoped_slice_capture = enclosing_capture
    // A copyable tuple-typed scrutinee matches componentwise, as a literal `match (a, b)` does.
    if !taking && !mutating && !explicit_read, let present(ValueType.Product(tuple)) = input,
        !value_is_owned(context, input) {
        let header = read context.declarations[tuple.module_index].products[tuple.index]
        if header.members.kind.is(NodeKind.TypeTuple) || header.members.kind.is(NodeKind.Tuple) {
            let layout = read context.layouts[tuple.module_index][tuple.index]
            var elem_types = List<ValueType>()
            for index in 0usize..layout.fields.len() {
                elem_types.push(store_value_type(context, layout.fields[index].field_type.id()))
            }
            return try check_tuple_arms(context, mut body, item, elem_types, reachable, byte_view, expected, true)
        }
    }
    if let present(ValueType.Optional(payload)) = input {
        let as_view_call = source.kind.is(NodeKind.Call) && {
            let c = node(parsed, child(parsed, source, 0u32))
            c.kind.is(NodeKind.Field) && {
                let m = node(parsed, child(parsed, c, 1u32)).span
                let sp = read bytes[m.begin as usize..m.end as usize]
                sp == b"as_view" || sp == b"as_mut"
            }
        }
        let is_read_unary = source.kind.is(NodeKind.Unary) && {
            let op = source.span
            op.end - op.begin >= 4u32 && read bytes[op.begin as usize..(op.begin as usize + 4usize)] == b"read"
        }
        let owned = value_is_owned(context, input) && !as_view_call && !is_read_unary
        let read_payload = !taking && !mutating && owned
        let res = try check_tagged_match(context, mut body, item, context.types.store.copy_value_type(payload), none, reachable, byte_view, expected,
            none, false, input, read_payload, mutating)
        return res
    }
    if let present(ValueType.Store(tid)) = input {
        let (inner_tid, _, _) = store_unwrap_view(context, tid)
        if let present(payload_tid) = context.types.store.optional_payload(inner_tid) {
            let as_view_call = source.kind.is(NodeKind.Call) && {
                let c = node(parsed, child(parsed, source, 0u32))
                c.kind.is(NodeKind.Field) && {
                    let m = node(parsed, child(parsed, c, 1u32)).span
                    let sp = read bytes[m.begin as usize..m.end as usize]
                    sp == b"as_view" || sp == b"as_mut"
                }
            }
            let is_read_unary = source.kind.is(NodeKind.Unary) && {
                let op = source.span
                op.end - op.begin >= 4u32 && read bytes[op.begin as usize..(op.begin as usize + 4usize)] == b"read"
            }
            let owned = value_is_owned(context, input) && !as_view_call && !is_read_unary
            let read_payload = !taking && !mutating && owned
            let res = try check_tagged_match(context, mut body, item, store_to_data_type(context, payload_tid), none,
                reachable, byte_view, expected, none, false, input, read_payload, mutating)
            return res
        }
        if let present((ok_tid, err_tid)) = context.types.store.outcome_parts(inner_tid) {
            let is_read_unary = source.kind.is(NodeKind.Unary) && {
                let op = source.span
                op.end - op.begin >= 4u32 && read bytes[op.begin as usize..(op.begin as usize + 4usize)] == b"read"
            }
            let owned = value_is_owned(context, input) && !source.kind.is(NodeKind.Capture) && !is_read_unary
            let res = try check_tagged_match(context, mut body, item, store_to_data_type(context, ok_tid),
                present(store_to_data_type(context, err_tid)), reachable, byte_view, expected, none, false, input, !taking && !mutating && owned, mutating)
            return res
        }
        if let present(elems) = store_tuple_components(context, inner_tid) {
            var result: ValueType? = none
            for position in (item.children.begin + 1u32)..item.children.end {
                let arm = node(parsed, parsed.children[position as usize])
                let arm_count = arm.children.end - arm.children.begin
                if arm_count != 2u32 && arm_count != 3u32 { throw unsupported_reason(arm.span, CheckReason.UnsupportedPatternShape) }
                let scope = body.shadows.len()
                let pat_id = child(parsed, arm, 0u32)
                let pat = node(parsed, pat_id)
                if pat.kind.is(NodeKind.PatternTuple) {
                    try bind_store_tuple_pattern(context, mut body, pat_id, inner_tid, elems.as_slice(), true)
                } else {
                    let _ = try check_subpattern(context, mut body, pat_id, store_value_type(context, inner_tid), taking, true)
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
            if let present(final_val) = result {
                for position in (item.children.begin + 1u32)..item.children.end {
                    let arm = node(parsed, parsed.children[position as usize])
                    let ac = arm.children.end - arm.children.begin
                    if ac >= 2u32 {
                        rewrite_branch_result(context, mut body, child(parsed, arm, ac - 1u32), final_val)
                    }
                }
            }
            return result
        }
    }
    if let present(ValueType.ByteSlicePointer(_)) = input {
        let res = try check_tagged_match(context, mut body, item, context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic(), none, reachable, byte_view, expected, none, false, input)
        return res
    }
    if let present(ValueType.Outcome(outcome)) = input {
        let is_read_unary = source.kind.is(NodeKind.Unary) && {
            let op = source.span
            op.end - op.begin >= 4u32 && read bytes[op.begin as usize..(op.begin as usize + 4usize)] == b"read"
        }
        let owned = value_is_owned(context, input) && !source.kind.is(NodeKind.Capture) && !is_read_unary
        let never_failure = if source.kind.is(NodeKind.Capture) {
            let operand = ungroup(parsed, child(parsed, source, 0u32))
            if let present(fact) = checked_fact(body, operand), let present(Binding.CaptureCall(target, _, _)) = fact.binding,
                let present(error) = context.declarations[target.module_index].functions[target.index].error { error.is_scalar(Scalar.Never) } else { false }
        } else { false }
        let res = try check_tagged_match(context, mut body, item, context.types.store.effect_value_type(outcome.ok), present(context.types.store.effect_value_type(outcome.err)),
            reachable, byte_view, expected, none, false, input, !taking && !mutating && owned, mutating, never_failure)
        if let EffectPayload.BorrowedBytes = outcome.ok, let present(value) = res, value.slice().is_present() {
            throw CheckError(CheckPhase.Region, item.span, "captured receiver slice cannot escape its match")
        }
        return res
    }
    let scalar_scrutinee: Scalar? = match input {
        present(ValueType.Concrete(sc)) =>
            if sc.integer_width() != 0u32 || sc.is(Scalar.Char) || sc.is(Scalar.Bool) { present(sc) } else { none },
        present(ValueType.Integer(int_ty)) => {
            let iv = ValueType.Integer(int_ty)
            let sc = body.integers.known(iv).or(Scalar.I32)
            try require_type(context.types.store, mut body, present(iv), ValueType.Concrete(sc), node(parsed, scrutinee).span)
            present(sc)
        },
        present(ValueType.Store(tid)) => {
            if let present(sc) = store_scalar(tid),
                sc.integer_width() != 0u32 || sc.is(Scalar.Char) || sc.is(Scalar.Bool) { present(sc) } else { none }
        },
        _ => none
    }
    if let present(sc) = scalar_scrutinee {
        var ranges = List<ScalarInterval>()
        if sc.is(Scalar.Char) { ranges.push(ScalarInterval(0xd800u128, 0xdfffu128)) }
        var result: ValueType? = none
        for position in (item.children.begin + 1u32)..item.children.end {
            let arm = node(parsed, parsed.children[position as usize])
            let arm_count = arm.children.end - arm.children.begin
            if arm_count != 2u32 && arm_count != 3u32 { throw unsupported_reason(arm.span, CheckReason.UnsupportedPatternShape) }
            let scope = body.shadows.len()
            let pattern_id = child(parsed, arm, 0u32)
            try check_scalar_pattern(context, mut body, pattern_id, sc, true)
            // Guarded arms must be reachable but cannot establish coverage.
            var saved = List<ScalarInterval>()
            if arm_count == 3u32 {
                for entry in ranges.as_slice() { saved.push(entry) }
            }
            var redundant = List<Span>()
            if !(try cover_pattern(context, body, pattern_id, sc, mut ranges, mut redundant)) {
                throw CheckError(CheckPhase.Type, arm.span, "unreachable match arm")
            }
            if !redundant.is_empty() {
                throw CheckError(CheckPhase.Type, redundant[0usize], "unreachable or-pattern alternative")
            }
            if arm_count == 3u32 { ranges = take saved }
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
        if ranges.len() != 1usize || ranges[0usize].low != 0u128 || ranges[0usize].high != domain_max(sc) {
            throw CheckError(CheckPhase.Type, item.span, "non-exhaustive match")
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
        return result
    }
    if let present(arr_ty) = input, is_store_array_or_slice(context, arr_ty) {
        var result: ValueType? = none
        var exhaustive = false
        for position in (item.children.begin + 1u32)..item.children.end {
            let arm = node(parsed, parsed.children[position as usize])
            let arm_count = arm.children.end - arm.children.begin
            if arm_count != 2u32 && arm_count != 3u32 { throw unsupported_reason(arm.span, CheckReason.UnsupportedPatternShape) }
            let scope = body.shadows.len()
            let pat_id = child(parsed, arm, 0u32)
            let irref = try check_subpattern(context, mut body, pat_id, arr_ty, taking, true, mutating)
            if irref && arm_count == 2u32 { exhaustive = true }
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
        if !exhaustive {
            throw CheckError(CheckPhase.Type, item.span, "non-exhaustive match")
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
        return result
    }
    if let present(ValueType.Store(tid)) = input, store_enum_id(context, tid).is_none() {
        let (inner_tid, _, _) = store_unwrap_view(context, tid)
        if context.types.store.is_sum(inner_tid) {
            let read_payload = explicit_read || (!taking && !mutating && value_is_owned(context, input))
            var remaining = context.types.store.product(inner_tid).variants.len()
            var cover = Set<usize>()
            var result: ValueType? = none
            for position in (item.children.begin + 1u32)..item.children.end {
                let arm = node(parsed, parsed.children[position as usize])
                let arm_count = arm.children.end - arm.children.begin
                if arm_count != 2u32 && arm_count != 3u32 { throw unsupported_reason(arm.span, CheckReason.UnsupportedPatternShape) }
                let scope = body.shadows.len()
                let pat_id = child(parsed, arm, 0u32)
                let pat = node(parsed, pat_id)
                let is_or = pat.kind.is(NodeKind.PatternOr)
                let count = if is_or { pat.children.end - pat.children.begin } else { 1u32 }
                for idx in 0u32..count {
                    let sub_id = if is_or { child(parsed, pat, idx) } else { pat_id }
                    let variant = try check_store_sum_pattern(context, mut body, sub_id, inner_tid, true, read_payload, idx == 0u32, mutating)
                    if arm_count == 2u32 {
                        if let present(ordinal) = variant {
                            if cover.insert(ordinal) && remaining > 0usize { remaining -= 1usize }
                        } else {
                            remaining = 0usize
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
            if remaining != 0usize {
                throw CheckError(CheckPhase.Type, item.span, "non-exhaustive match")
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
            return result
        }
    }
    let owner = try pattern_enum_in_context(context, input, node(parsed, scrutinee).span)
    let read_payload = explicit_read || (!taking && !mutating && value_is_owned(context, input))
    var remaining = context.declarations[owner.module_index].enumerations[owner.index].variants.len()
    var cover = Set<usize>()
    var nested_counts = Map<usize, usize>()
    var result: ValueType? = none
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm = node(parsed, parsed.children[position as usize])
        let arm_count = arm.children.end - arm.children.begin
        if arm_count != 2u32 && arm_count != 3u32 {
            throw unsupported_reason(node(parsed, child(parsed, arm, 1u32)).span, CheckReason.UnsupportedPatternShape)
        }
        let pattern = child(parsed, arm, 0u32)
        let alternatives = node(parsed, pattern)
        let is_or = alternatives.kind.is(NodeKind.PatternOr)
        let count = if is_or { alternatives.children.end - alternatives.children.begin } else { 1u32 }
        let before = remaining
        let scope = body.shadows.len()
        let first_local_begin = body.local_count
        var first_local_end = body.local_count
        var redundant: Span? = none
        var any_nested = false
        for index in 0u32..count {
            let id = if is_or { child(parsed, alternatives, index) } else { pattern }
            let alt_nested = arm_count == 3u32 || {
                let pnode = node(parsed, id)
                var found = false
                let check_node = if pnode.kind.is(NodeKind.PatternAt) {
                    node(parsed, child(parsed, pnode, 1u32))
                } else { pnode }
                if check_node.kind.is(NodeKind.PatternVariant) || check_node.kind.is(NodeKind.PatternProduct) {
                    for pi in check_node.children.begin..check_node.children.end {
                        var pn = node(parsed, parsed.children[pi as usize])
                        if pn.kind.is(NodeKind.PatternField) && pn.children.end > pn.children.begin {
                            pn = node(parsed, parsed.children[(pn.children.end - 1u32) as usize])
                        }
                        if pn.kind.is(NodeKind.PatternVariant) || pn.kind.is(NodeKind.PatternLiteral) ||
                            pn.kind.is(NodeKind.PatternRange) || pn.kind.is(NodeKind.PatternAt) || pn.kind.is(NodeKind.PatternArray) ||
                            pn.kind.is(NodeKind.Boolean) || pn.kind.is(NodeKind.Integer) || pn.kind.is(NodeKind.Character) ||
                            pn.kind.is(NodeKind.Byte) || pn.kind.is(NodeKind.PatternTuple) || pn.kind.is(NodeKind.PatternOr) ||
                            pn.kind.is(NodeKind.PatternProduct) {
                            found = true
                            break
                        }
                    }
                }
                found
            }
            if alt_nested { any_nested = true }
            let id_span = node(parsed, id).span
            let variant = try pattern_variant(context, mut body, id, owner, true, read_payload, index == 0u32, mutating)
            if is_or {
                if index == 0u32 {
                    first_local_end = body.local_count
                } else {
                    var seen = Set<usize>()
                    var stack = List<NodeId>()
                    stack.push(id)
                    while let present(cur_id) = stack.pop() {
                        let cur = node(parsed, cur_id)
                        if cur.kind.is(NodeKind.Name) {
                            let idx = cur_id.index as usize
                            if idx >= body.first && idx - body.first < body.expressions.len(),
                                let present(f) = body.expressions[idx - body.first] {
                                if let present(Binding.Local(s)) = f.binding, s >= first_local_begin && s < first_local_end {
                                    let _ = seen.insert(s)
                                } else {
                                    throw CheckError(CheckPhase.Type, alternatives.span, "or-pattern alternatives must bind identical names")
                                }
                            }
                        } else {
                            for ci in cur.children.begin..cur.children.end {
                                let child_id = parsed.children[ci as usize]
                                stack.push(child_id)
                            }
                        }
                    }
                    if seen.len() != first_local_end - first_local_begin {
                        throw CheckError(CheckPhase.Type, alternatives.span, "or-pattern alternatives must bind identical names")
                    }
                }
            }
            if !alt_nested {
                let useful = remaining != 0usize && (if let present(ordinal) = variant { cover.insert(ordinal) } else { true })
                if useful {
                    remaining = if variant.is_present() { remaining - 1usize } else { 0usize }
                } else if redundant.is_none() { redundant = present(id_span) }
            } else if let present(ordinal) = variant {
                let prev = if let present(c) = nested_counts.get(ordinal) { *c } else { 0usize }
                let _ = nested_counts.insert(ordinal, prev + 1usize)
            }
        }
        if !any_nested && before == remaining {
            throw CheckError(CheckPhase.Type, arm.span, "unreachable match arm")
        }
        if !any_nested, let present(span) = redundant {
            throw CheckError(CheckPhase.Type, span, "unreachable or-pattern alternative")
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
            if read_payload, let present(ValueType.ReadProduct(_)) = value,
                let present(wanted) = expected, value_is_owned(context, present(wanted)) {
                if let present(binding) = escaping_arm_binding(context, arm, branch) {
                    let bytes = context.source.bytes.as_slice()
                    throw borrowed_payload_move(mut body, binding, read bytes[binding.span.begin as usize..binding.span.end as usize])
                }
                throw CheckError(CheckPhase.Ownership, node(parsed, branch).span,
                    "a readonly match payload cannot escape its arm")
            }
            result = try join_branch_values(context, mut body, result, value, node(parsed, branch).span)
        }
        body.restore_scope(scope)
    }
    if remaining != 0usize {
        for ord in 0usize..context.declarations[owner.module_index].enumerations[owner.index].variants.len() {
            if !cover.contains(ord), let present(cnt) = nested_counts.get(ord), *cnt >= 2usize {
                if remaining > 0usize { remaining -= 1usize }
            }
        }
    }
    if remaining != 0usize {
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

// `[u8] from static` fields: the only slice fields tuple components merge.
pub parent fn static_bytes_field(read store: nylon_types.TypeStore, field: FieldType): bool {
    if let present((Pointee.Scalar(Scalar.U8), SliceBacking.Static)) = store.field_slice_of(field) { true } else { false }
}
