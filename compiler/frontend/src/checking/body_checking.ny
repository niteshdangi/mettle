import alloc.hash_map.{ Map, Set };
import alloc.vec.List;
import core.iter.Iterator;
import nylon_foundation.Span;
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode };
import nylon_types.{ DataType, FieldType, Pointee, PointerAccess, Scalar, SliceBacking, SliceElement };
import nylon_types.TypeIdentity;
import super.super.types.type_resolution.copy_payload_from_pointee;
import super.calls.direct_calls.{ call_expression }
import super.calls.static_methods.{ owner_expression }
import super.erasure.{ erased_argument, erased_owner, owner_erasure, store_erased_shape };
import super.value_checks.{ check_index, check_name_or_field, value_expression };
import super.statement_checks.{ check_binding, check_block, statement_expression };
import super.patterns.store_patterns.{ bind_copy_tuple_pattern, bind_store_tuple_pattern, check_store_sum_pattern, pattern_variant }
import super.patterns.variant_matching.{ bind_variant_payload, tuple_has_placeholder }
import super.patterns.exhaustiveness.{ check_array_pattern, check_scalar_pattern, check_subpattern, is_array_or_slice_value, is_store_array_or_slice }
import super.patterns.match_checks.{ check_match }
import super.patterns.branch_joining.{ coerce_placeholder_value, join_tuple_or_demand, join_tuple_products, join_view_types, rewrite_branch_result }
import super.patterns.arm_bindings.{ pattern_enum, pattern_enum_in_context }
import super.loans.{ LoanMode };
import super.store_support.{ copy_payload_to_store_id, generic_arg_erased, generic_arg_is_slice, generic_arg_is_text, generic_arg_optional_payload, generic_arg_pointee, generic_arg_product, generic_arg_scalar, generic_arg_slice_element, identity_to_value_type, require_value_type, scalar_to_store, store_enum_id, store_index_info, store_is_bytes, store_is_text, store_product_id, store_scalar, store_to_data_type, store_tuple_components, store_types_compatible, store_unify, store_unwrap_view, store_value_type, value_is_non_scalar, value_is_owned, value_scalar, value_type_to_store_id };
import super.super.declaration.constants;
import super.super.{ ArrayOperand, Binding, Body, BodyFacts, CheckError, CheckPhase, CheckReason, CheckedDefinition, Context, ErasedArgument, Expression, Fact,
    IntegerType, IntegerTypes, Literal, Local, LoopScope, MutArgument, NominalType, ProductDemand, Shadow, SourceFile, Specialization,
    ValueType, child, integer, name, node, owned_product_value, ref_cell_payload, require_type,
    value_field_type };
import super.super.syntax_access.unsupported_reason;
import super.super.generics.materialization.extension_members.{ has_generic_extension_member }
import super.super.declaration.declaration_syntax.enumeration;
import super.super.FunctionId;
import super.super.interfaces;
import super.super.resolution.name_lookup.declared_module;
import super.super.resolution.intrinsics.operator_span;
import super.places.{ cell_result_match, checked_fact, checked_place, consuming_operand, loan_place,
    require_cell_result_source, ungroup };
import super.super.error_reporting.{ unsupported_constant_expression }

pub fn loop_label(read parsed: Parsed, item: SyntaxNode): NodeId? {
    if item.children.begin == item.children.end { return none }
    let first = child(parsed, item, 0)
    if node(parsed, first).kind.is(NodeKind.Label) { present(first) } else { none }
}

fn loop_target(read source: SourceFile, read loops: List<LoopScope>, item: SyntaxNode,
    label_node: NodeId?): usize throws CheckError {
    if let present(label_id) = label_node {
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let spelling = try name(bytes, parsed, node(parsed, child(parsed, node(parsed, label_id), 0)))
        var index = loops.len()
        while index > 0usize {
            index -= 1usize
            if let present(candidate) = loops[index].label_node {
                let identifier = node(parsed, child(parsed, node(parsed, candidate), 0))
                let target = try name(bytes, parsed, identifier)
                if target.as_slice() == spelling.as_slice() { return index }
            }
        }
        throw CheckError(CheckPhase.Name, item.span, "unknown loop label", CheckReason.UnknownLoopLabel)
    }
    if loops.is_empty() { throw CheckError(CheckPhase.Type, item.span, "loop control outside a loop") }
    loops.len() - 1usize
}

pub fn literal_condition(read source: SourceFile, id: NodeId): bool? {
    let parsed = read source.syntax
    var item = node(parsed, id)
    if item.kind.is(NodeKind.Conditions) {
        var all_true = true
        for index in item.children.begin..item.children.end {
            let value = literal_condition(source, parsed.children[index as usize])
            if let present(literal) = value {
                if !literal { return present(false) }
            } else { all_true = false }
        }
        return if all_true { present(true) } else { none }
    }
    while item.kind.is(NodeKind.Group) { item = node(parsed, child(parsed, item, 0)) }
    if !item.kind.is(NodeKind.Boolean) { return none }
    present(source.bytes[item.span.begin as usize] == b't')
}

internal fn tagged_expression<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    reachable: bool, expected: ValueType?): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    if item.kind.is(NodeKind.Throw) {
        let present(error) = context.declared_error() else {
            throw CheckError(CheckPhase.Effects, item.span, "throw requires an explicit throws contract")
        }
        let ty = ValueType.from_data(context.types.store, error)
        let operand = child(parsed, item, 0u32)
        let actual = try expression(context, mut body, operand, reachable, false, false, present(ty))
        try require_value_type(context, mut body, actual, ty, node(parsed, operand).span)
        if body.propagating { try body.add_effect(error, item.span) }
        return none
    }
    let payload = if item.kind.is(NodeKind.Success) || item.kind.is(NodeKind.Failure) {
        if let present(ValueType.Outcome(outcome)) = expected {
            let arm = if item.kind.is(NodeKind.Failure) { outcome.err } else { outcome.ok }
            context.types.store.effect_value_type(arm)
        } else if let present(ValueType.Store(tid)) = expected,
            let present((ok_tid, err_tid)) = context.types.store.outcome_parts(tid) {
            store_to_data_type(context, if item.kind.is(NodeKind.Failure) { err_tid } else { ok_tid })
        } else if body.required_constant {
            // `success`/`failure` name no variant of a non-outcome sum such as an optional.
            throw CheckError(CheckPhase.Constant, item.span, "required sum initialization requires a named variant")
        } else { throw unsupported_reason(item.span, CheckReason.UnsupportedTaggedExpression) }
    } else {
        if item.kind.is(NodeKind.None) {
            match expected {
                present(ValueType.Optional(_) | ValueType.ByteSlicePointer(_)) => { return expected },
                present(ValueType.Store(tid)) => {
                    if context.types.store.is_optional(tid) || context.types.store.is_unresolved_none(tid) {
                        return expected
                    }
                    throw unsupported_reason(item.span, CheckReason.UnsupportedTaggedExpression)
                },
                _ => { throw unsupported_reason(item.span, CheckReason.UnsupportedTaggedExpression) }
            }
        }
        if let present(ValueType.ByteSlicePointer(_)) = expected {
            let operand = child(parsed, item, 0u32)
            let actual = try expression(context, mut body, operand, reachable)
            return if actual.is_present() { expected } else { none }
        }
        if let present(ValueType.Optional(payload)) = expected {
            context.types.store.copy_value_type(payload)
        } else if let present(ValueType.Store(tid)) = expected,
            let present(pay_tid) = context.types.store.optional_payload(tid) {
            store_to_data_type(context, pay_tid)
        } else {
            let operand = child(parsed, item, 0u32)
            let actual = try expression(context, mut body, operand, reachable)
            let present(val) = actual else { return none }
            if val.is_bytes() { return present(ValueType.ByteSlicePointer(PointerAccess.Read)) }
            let inferred = if val.is_text() { present(nylon_types.CopyPayload.Text) } else {
                match val {
                    ValueType.Concrete(s) => present(nylon_types.CopyPayload.Scalar(s)),
                    ValueType.Integer(_) => present(nylon_types.CopyPayload.Scalar(body.integers.known(val).or(Scalar.I32))),
                    ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.ReadByteProduct(p) => present(nylon_types.CopyPayload.Product(p)),
                    ValueType.Enumeration(e) => present(nylon_types.CopyPayload.Enumeration(e)),
                    ValueType.Optional(inner) => if let present(dt) = context.types.store.find_optional_data(inner) {
                        present(nylon_types.CopyPayload.Store(dt.id()))
                    } else { none },
                    ValueType.Callable(id) => present(nylon_types.CopyPayload.Callable(id)),
                    ValueType.Erased(shape) => present(nylon_types.CopyPayload.Erased(shape)),
                    ValueType.Store(tid) => present(nylon_types.CopyPayload.Store(tid)),
                    _ => none
                }
            }
            let present(cp) = inferred else { throw unsupported_reason(item.span, CheckReason.UnsupportedTaggedExpression) }
            return present(ValueType.Optional(cp))
        }
    }
    let ty = if let present((sc, PointerAccess.Mut)) = context.types.store.scalar_place(payload) {
        ValueType.ScalarView(sc, true)
    } else { ValueType.from_data(context.types.store, payload) }
    let operand = child(parsed, item, 0u32)
    let actual = if item.kind.is(NodeKind.Present), let present(product) = context.types.store.product_of(payload),
        ref_cell_payload(context.types.store, context.declarations, context.layouts, product).is_present() {
        try consuming_operand(context, mut body, operand, reachable, present(ty))
    } else { try expression(context, mut body, operand, reachable, false, false, present(ty)) }
    if !coerce_placeholder_value(context, mut body, operand, actual, ty) {
        try require_value_type(context, mut body, actual, ty, node(parsed, operand).span)
    }
    if actual.is_present() { expected } else { none }
}

fn tuple_expression<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    id: NodeId, reachable: bool, expected_value: ValueType?): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    if let present(ValueType.Store(tid)) = expected_value, let present(elems) = store_tuple_components(context, tid),
        store_product_id(context, tid).is_none() {
        if (item.children.end - item.children.begin) as usize != elems.len() {
            throw CheckError(CheckPhase.Type, item.span, "tuple element count does not match its type")
        }
        var completes = true
        for index in 0usize..elems.len() {
            let operand = child(parsed, item, index as u32)
            let span = node(parsed, operand).span
            let expected = store_value_type(context, elems[index])
            let actual = if value_is_owned(context, present(expected)) {
                try consuming_operand(context, mut body, operand, reachable && completes, present(expected))
            } else {
                try expression(context, mut body, operand, reachable && completes, expected.is_byte_view(),
                    false, present(expected))
            }
            if !coerce_placeholder_value(context, mut body, operand, actual, expected) {
                try require_value_type(context, mut body, actual, expected, span)
            }
            completes = completes && actual.is_present()
        }
        let result = if completes { expected_value } else { none }
        body.record(id, Fact(result, none, none))
        return result
    }
    let existing_prod = context.declarations[context.owner.module_index].product_applications.get(item.span.begin)
    // A tuple expression's span names the tuple of whichever specialization demanded it last, so a
    // specialized body derives its tuple from the operands instead (`(guard, TimedOut(false))` per `T`).
    // A `none` operand is typed only by a later join, which the span's tuple keeps.
    var none_operand = false
    for index in item.children.begin..item.children.end {
        if node(parsed, parsed.children[index as usize]).kind.is(NodeKind.None) { none_operand = true }
    }
    let generic_context = !none_operand && (!context.type_arguments.is_empty() ||
        context.declarations[context.owner.module_index].member_substitutions.contains_key(context.owner.index))
    let expected_prod = match expected_value {
        present(ValueType.Product(p)) => present(p),
        present(ValueType.Store(tid)) => store_product_id(context, tid),
        _ => none
    }
    let resolved_product = if let present(product) = expected_prod,
        context.declarations[product.module_index].products[product.index].members.kind.is(NodeKind.TypeTuple) ||
        context.declarations[product.module_index].products[product.index].members.kind.is(NodeKind.Tuple),
        context.layouts[product.module_index][product.index].fields.len() == (item.children.end - item.children.begin) as usize {
        if let present(existing) = existing_prod, !(*existing).is(product),
            tuple_has_placeholder(context, expected_value),
            !tuple_has_placeholder(context, present(ValueType.Product(*existing))),
            join_tuple_products(context, *existing, product).is_present() {
            present(*existing)
        } else { present(product) }
    } else if let present(existing) = existing_prod, !generic_context {
        present(*existing)
    } else { none }
    let present(product) = resolved_product else {
        var components = List<ValueType>()
        var completes = true
        for index in item.children.begin..item.children.end {
            let operand = parsed.children[index as usize]
            if node(parsed, operand).kind.is(NodeKind.None) {
                components.push(ValueType.Store(context.types.store.unresolved_none_id()))
                continue
            }
            let actual = if generic_context {
                try consuming_operand(context, mut body, operand, reachable && completes, none)
            } else {
                try expression(context, mut body, operand, reachable && completes)
            }
            let present(val) = actual else { completes = false; continue }
            let comp = match val {
                ValueType.Concrete(s) => present(ValueType.Concrete(s)),
                ValueType.Integer(_) => present(ValueType.Concrete(body.integers.known(val).or(Scalar.I32))),
                ValueType.Product(p) => present(ValueType.Product(p)),
                ValueType.ReadProduct(p) => present(ValueType.ReadProduct(p)),
                ValueType.ReadByteProduct(p) => present(ValueType.ReadByteProduct(p)),
                ValueType.Enumeration(e) => present(ValueType.Enumeration(e)),
                ValueType.Optional(cp) => present(ValueType.Optional(cp)),
                ValueType.Outcome(oc) => present(ValueType.Outcome(oc)),
                ValueType.Text(backing) => present(ValueType.Text(backing)),
                ValueType.TrackedSlice(element, backing) => present(ValueType.TrackedSlice(element, backing)),
                ValueType.MutableBytes(backing) => present(ValueType.MutableBytes(backing)),
                ValueType.ByteSlicePointer(access) => present(ValueType.ByteSlicePointer(access)),
                ValueType.RegionProduct(p, backing) => present(ValueType.RegionProduct(p, backing)),
                ValueType.ExclusiveByteDescriptor(p, backing) => present(ValueType.ExclusiveByteDescriptor(p, backing)),
                ValueType.Store(tid) => present(ValueType.Store(tid)),
                _ => none
            }
            let present(c) = comp else { throw unsupported_reason(node(parsed, operand).span, CheckReason.UnsupportedTupleComponent) }
            components.push(c)
        }
        if !completes { return none }
        if generic_context, let present(key) = super.super.types.type_resolution.tuple_key_from_values(context.types.store, components.as_slice()),
            let present(found) = context.tuples.get(key) {
            let tuple_product = *found
            let found_state = read context.layouts[tuple_product.module_index][tuple_product.index]
            if !found_state.value_eligible && found_state.layout.is_none() &&
                !owned_product_value(context.types.store, context.declarations, context.layouts, tuple_product) {
                throw unsupported_reason(item.span, CheckReason.UnsupportedTupleMaterialization)
            }
            let result = present(ValueType.Product(tuple_product))
            body.record(id, Fact(result, present(Binding.Construct(tuple_product)), none))
            return result
        }
        body.product_demand = present(ProductDemand.TupleExpr(context.owner.module_index, id, take components, item.span))
        throw unsupported_reason(item.span, CheckReason.UnsupportedTupleMaterialization)
    }
    if !context.declarations[product.module_index].products[product.index].members.kind.is(NodeKind.TypeTuple) &&
        !context.declarations[product.module_index].products[product.index].members.kind.is(NodeKind.Tuple) {
        throw CheckError(CheckPhase.Type, item.span, "expected a tuple type")
    }
    let state = read context.layouts[product.module_index][product.index]
    if !state.value_eligible && state.layout.is_none() && !owned_product_value(context.types.store, context.declarations, context.layouts, product) {
        throw unsupported_reason(item.span, CheckReason.UnsupportedTupleMaterialization)
    }
    if (item.children.end - item.children.begin) as usize != state.fields.len() {
        throw CheckError(CheckPhase.Type, item.span, "tuple element count does not match its type")
    }
    var completes = true
    for index in 0usize..state.fields.len() {
        let operand = child(parsed, item, index as u32)
        let span = node(parsed, operand).span
        let expected = try value_field_type(context.types.store, state.fields[index].field_type, span, true)
        let actual = if value_is_owned(context, present(expected)) {
            try consuming_operand(context, mut body, operand, reachable && completes, present(expected))
        } else {
            try expression(context, mut body, operand, reachable && completes, expected.is_byte_view(),
                false, present(expected))
        }
        if !(if let ValueType.Text(SliceBacking.Static) | ValueType.Text(SliceBacking.Anonymous) = expected, let present(act) = actual, act.is_text() { true } else { false }),
            !coerce_placeholder_value(context, mut body, operand, actual, expected) {
            try require_value_type(context, mut body, actual, expected, span)
        }
        completes = completes && actual.is_present()
    }
    let result = if completes { present(ValueType.Product(product)) } else { none }
    body.record(id, Fact(result, present(Binding.Construct(product)), none))
    result
}

internal fn expression<region r>(read context: Context<region r>, mut body: Body, id: NodeId, reachable: bool,
    byte_view: bool = false, pattern_conditions: bool = false, expected_value: ValueType? = none,
    capturing: bool = false, loop_patterns: bool = false, projecting: bool = false, scoped_argument: bool = false,
    array_operand: ArrayOperand = ArrayOperand.None): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let item = node(parsed, id)
    if body.required_constant && !constants.arithmetic.supports(item.kind) && !item.kind.is(NodeKind.Call) {
        throw unsupported_constant_expression(item.span)
    }
    // An erased view expected of a leaf expression: coerce it (structural forms pass the expectation on).
    let expected_erased_shape = match expected_value {
        present(ValueType.Erased(shape)) => present(shape),
        present(ValueType.Store(tid)) => store_erased_shape(context, tid),
        _ => none
    }
    let raw_reborrow = if item.kind.is(NodeKind.Unary), expected_erased_shape.is_present(),
        node(parsed, child(parsed, item, 0u32)).kind.is(NodeKind.Unary) {
        let op = try operator_span(parsed, node(parsed, child(parsed, item, 0u32)))
        read context.source.bytes.as_slice()[op.begin as usize..op.end as usize] == b"*"
    } else { false }
    if let present(shape) = expected_erased_shape, !raw_reborrow, !(item.kind.is(NodeKind.Block) || item.kind.is(NodeKind.If) ||
        item.kind.is(NodeKind.Match) || item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.Unsafe) ||
        item.kind.is(NodeKind.Return) || item.kind.is(NodeKind.Throw) || item.kind.is(NodeKind.Loop)) {
        return if try erased_argument(context, mut body, id, reachable, shape) { expected_value } else { none }
    }
    // An erased owner (`heap any I`) expected of a leaf expression: an owner of a sized payload unsizes into it.
    let expected_owner_product = match expected_value {
        present(ValueType.Product(target)) => present(target),
        present(ValueType.Store(tid)) => store_product_id(context, tid),
        _ => none
    }
    if let present(target) = expected_owner_product, !(item.kind.is(NodeKind.Block) || item.kind.is(NodeKind.If) ||
        item.kind.is(NodeKind.Match) || item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.Unsafe) ||
        item.kind.is(NodeKind.Return) || item.kind.is(NodeKind.Throw) || item.kind.is(NodeKind.Loop)), erased_owner(context, target) {
        return try owner_erasure(context, mut body, id, reachable, target)
    }
    match item.kind {
        NodeKind.Owner => try owner_expression(context, mut body, item, id, reachable, expected_value),
        NodeKind.Call => try call_expression(context, mut body, item, id, reachable, byte_view,
            expected_value, capturing, projecting, scoped_argument),
        NodeKind.Tuple => try tuple_expression(context, mut body, item, id, reachable, expected_value),
        NodeKind.Binary => {
            let mark = body.binary.len()
            var left = child(parsed, item, 0)
            while node(parsed, left).kind.is(NodeKind.Binary) {
                let next = child(parsed, node(parsed, left), 0)
                body.binary.push(left)
                left = next
            }
            let first = if body.binary.len() > mark { node(parsed, body.binary[body.binary.len() - 1usize]) } else { item }
            let op = try operator_span(parsed, first)
            let bytes = context.source.bytes.as_slice()
            let spelling = read bytes[op.begin as usize..op.end as usize]
            var lhs = try expression(context, mut body, left, reachable, projecting: spelling == b"==" || spelling == b"!=")
            while body.binary.len() > mark {
                let nested = body.binary.pop().or_panic()
                let binary = node(parsed, nested)
                lhs = try binary_rhs(context, mut body, nested, binary, lhs, reachable)
                let binding = if let present(fact) = checked_fact(body, nested) { fact.binding } else { none }
                body.record(nested, Fact(lhs, binding, none))
            }
            let scalar = try binary_rhs(context, mut body, id, item, lhs, reachable)
            let binding = if let present(fact) = checked_fact(body, id) { fact.binding } else { none }
            finish_expression(mut body, id, scalar, binding, byte_view)
        },
        NodeKind.Index => try check_index(context, mut body, item, id, reachable, byte_view, expected_value, projecting),
        NodeKind.Name | NodeKind.Field =>
            try check_name_or_field(context, mut body, item, id, reachable, byte_view, expected_value, projecting, array_operand),
        NodeKind.Binding => try check_binding(context, mut body, item, id, reachable, byte_view, expected_value),
        NodeKind.Block => try check_block(context, mut body, item, id, reachable, byte_view, expected_value),
        NodeKind.Unsafe | NodeKind.Assembly | NodeKind.Assign | NodeKind.Return | NodeKind.Throw | NodeKind.Success | NodeKind.Failure | NodeKind.Present | NodeKind.None | NodeKind.Capture | NodeKind.Try | NodeKind.Await =>
            try statement_expression(context, mut body, item, id, reachable, byte_view, expected_value),
        NodeKind.If | NodeKind.Match => {
            let value = if item.kind.is(NodeKind.If) {
                try check_if(context, mut body, item, reachable, byte_view, expected_value)
            } else {
                let matched = try check_match(context, mut body, id, item, reachable, byte_view, expected_value)
                matched
            }
            if let present(ValueType.Array(_)) = value { throw unsupported_reason(item.span, CheckReason.UnsupportedArrayBranchResult) }
            finish_expression(mut body, id, value, none, byte_view)
        },
        NodeKind.For => try check_for(context, mut body, item, id, reachable, byte_view),
        NodeKind.Condition | NodeKind.Conditions | NodeKind.While | NodeKind.Loop | NodeKind.Break | NodeKind.Continue =>
            try control_expression(context, mut body, item, id, reachable, byte_view, pattern_conditions, loop_patterns),
        _ => try value_expression(context, mut body, item, id, reachable, byte_view, expected_value,
            capturing, projecting, scoped_argument, array_operand)
    }
}

internal fn finish_expression(mut body: Body, id: NodeId, scalar: ValueType?, binding: Binding?, byte_view: bool): ValueType? {
    let scalar = if byte_view, let present(ValueType.ByteArray(_)) = scalar { present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)) } else { scalar }
    body.record(id, Fact(scalar, binding, none))
    scalar
}

fn check_for<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    id: NodeId, reachable: bool, byte_view: bool): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    var binding: Binding? = none
    let label_node = loop_label(parsed, item)
    let offset = if label_node.is_present() { 1u32 } else { 0u32 }
    let pattern_id = child(parsed, item, offset)
    let pattern = node(parsed, pattern_id)
    let wildcard = pattern.kind.is(NodeKind.PatternWildcard)
    let tuple_pat = pattern.kind.is(NodeKind.PatternTuple)
    if !wildcard && !tuple_pat && !pattern.kind.is(NodeKind.Name) { throw unsupported_reason(pattern.span, CheckReason.UnsupportedForPattern) }
    let input = child(parsed, item, offset + 1u32)
    let source = node(parsed, ungroup(parsed, input))
    let unit = present(ValueType.Concrete(Scalar.Unit))
    body.loops.push(LoopScope(id, label_node, unit, false, true, ))
    var tuple_elem_types = List<ValueType>()
    var iterator: FunctionId? = none
    var iterable_make: FunctionId? = none
    let element = if source.kind.is(NodeKind.Range) {
        if source.children.end - source.children.begin != 2u32 {
            throw CheckError(CheckPhase.Type, item.span, "for requires a concrete range or array")
        }
        let lower = try expression(context, mut body, child(parsed, source, 0), reachable)
        let upper = try expression(context, mut body, child(parsed, source, 1), reachable && lower.is_present())
        if let present(first) = lower, let present(last) = upper {
            if value_is_non_scalar(context, first) { throw unsupported_reason(source.span, CheckReason.UnsupportedForRange) }
            // Two known, different bound types: the seed expects the upper bound's type.
            if let present(low) = value_scalar(context, mut body, first), let present(high) = value_scalar(context, mut body, last),
                low.integer_width() != 0u32 && high.integer_width() != 0u32 && !low.is(high) {
                try require_value_type(context, mut body, lower, last, source.span)
            }
            try require_value_type(context, mut body, upper, first, source.span)
            if let present(scalar) = value_scalar(context, mut body, last), scalar.integer_width() == 0u32 && !scalar.is(Scalar.Char) {
                throw CheckError(CheckPhase.Type, source.span, "range bounds must be integers")
            }
            lower
        } else { none }
    } else if source.kind.is(NodeKind.Array) && tuple_pat {
        var completes = true
        for pos in source.children.begin..source.children.end {
            let elem_node = node(parsed, parsed.children[pos as usize])
            if elem_node.kind.is(NodeKind.Tuple) {
                var cur_types = List<ValueType>()
                for ti in elem_node.children.begin..elem_node.children.end {
                    let tv = try expression(context, mut body, parsed.children[ti as usize], reachable && completes)
                    if let present(v) = tv { cur_types.push(v) } else { completes = false }
                }
                if tuple_elem_types.is_empty() { tuple_elem_types = take cur_types }
            } else {
                let _ = try expression(context, mut body, parsed.children[pos as usize], reachable && completes)
            }
        }
        if completes { present(ValueType.Concrete(Scalar.Unit)) } else { none }
    } else {
        var operand = ungroup(parsed, input)
        let outer = node(parsed, operand)
        if outer.kind.is(NodeKind.Unary) {
            let operation = try operator_span(parsed, outer)
            if read bytes[operation.begin as usize..operation.end as usize] == b"read" {
                operand = ungroup(parsed, child(parsed, outer, 0u32))
            }
        }
        if let present(place) = try checked_place(context, mut body, operand),
            let present(ValueType.Array(array)) = place.target.scalar {
            try loan_place(mut body, place, input, operand, source.span, reachable, LoanMode.Shared)
            present(ValueType.Concrete(array.element))
        } else {
            let seq = try expression(context, mut body, input, reachable, false, false, none, false, false, true)
            let is_windows = if let present(fact) = checked_fact(body, ungroup(parsed, input)),
                let present(Binding.ByteWindows(_, _)) = fact.binding { true } else { false }
            match seq {
                present(ValueType.Array(array)) => present(ValueType.Concrete(array.element)),
                present(ValueType.ByteArray(_)) => present(ValueType.Concrete(Scalar.U8)),
                present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) | present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)) | present(ValueType.MutableBytes(_)) =>
                    present(if is_windows { ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) } else { ValueType.Concrete(Scalar.U8) }),
                present(ValueType.TrackedSlice(SliceElement.Product(product), SliceBacking.Anonymous)) =>
                    present(if context.declarations[product.module_index].products[product.index].copyable { ValueType.Product(product) } else { ValueType.ReadProduct(product) }),
                present(ValueType.TrackedSlice(element, _)) => match element {
                    nylon_types.SliceElement.Product(product) =>
                        present(if context.declarations[product.module_index].products[product.index].copyable { ValueType.Product(product) } else { ValueType.ReadProduct(product) }),
                    _ => present(ValueType.from_data(context.types.store, context.types.store.slice_element_value_type(element)))
                },
                present(ValueType.ByteSlicePointer(_)) => present(ValueType.Concrete(Scalar.U8)),
                present(ValueType.Text(_)) => present(ValueType.Concrete(Scalar.Char)),
                present(ValueType.Store(tid)) => {
                    let (inner_tid, _, is_view) = store_unwrap_view(context, tid)
                    if let present((elem_tid, _, _)) = store_index_info(context, tid) {
                        present(store_value_type(context, elem_tid))
                    } else if store_is_text(context, inner_tid) {
                        present(ValueType.Concrete(Scalar.Char))
                    } else if let present(product) = store_product_id(context, inner_tid) {
                        let direct_iter = if !is_view {
                            try iterator_witness_or_demand(context, mut body, product, source.span)
                        } else { none }
                        let via_iterable = if direct_iter.is_none() {
                            let input_node = node(parsed, ungroup(parsed, input))
                            let make_name = if input_node.kind.is(NodeKind.Unary),
                                let success(op) = capture operator_span(parsed, input_node) {
                                let w = read bytes[op.begin as usize..op.end as usize]
                                if w == b"mut" { b"iter_mut".to_vec() }
                                else if w == b"read" { b"iter".to_vec() }
                                else { b"into_iter".to_vec() }
                            } else if is_view {
                                b"iter".to_vec()
                            } else {
                                b"into_iter".to_vec()
                            }
                            try iterable_witness_or_demand(context, mut body, product, take make_name, source.span)
                        } else { none }
                        if let present((next, payload)) = direct_iter {
                            iterator = present(next)
                            present(ValueType.from_data(context.types.store, payload))
                        } else if let present((make_fn, next, payload)) = via_iterable {
                            iterable_make = present(make_fn)
                            iterator = present(next)
                            present(ValueType.from_data(context.types.store, payload))
                        } else {
                            let header = read context.declarations[product.module_index].products[product.index]
                            if let present(app) = header.application.as_view(), !app.arguments.is_empty() {
                                let is_set = context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"Set"
                                let arg0 = app.arguments[0usize]
                                if context.types.store.identity_is_erased(arg0) || context.types.store.identity_slice_element(arg0).is_present() {
                                    present(ValueType.Concrete(Scalar.U8))
                                } else {
                                    identity_to_value_type(context, arg0, is_set)
                                }
                            } else { throw CheckError(CheckPhase.Type, item.span, "for requires a concrete range or array") }
                        }
                    } else { throw CheckError(CheckPhase.Type, item.span, "for requires a concrete range or array") }
                },
                present(ValueType.RegionProduct(product, _)) => {
                    let present(core) = context.libraries.get(b"core".to_vec()) else { throw unsupported_reason(source.span, CheckReason.UnsupportedRegionalIterator) }
                    let present(iter) = declared_module(context.sources, *core, b"iter".to_vec()) else { throw unsupported_reason(source.span, CheckReason.UnsupportedRegionalIterator) }
                    let present(nominal) = context.declarations[iter.index].type_names.get(b"Iterator".to_vec()) else { throw unsupported_reason(source.span, CheckReason.UnsupportedRegionalIterator) }
                    let NominalType.Interface(contract) = *nominal else { throw unsupported_reason(source.span, CheckReason.UnsupportedRegionalIterator) }
                    let table = read context.declarations[contract.module_index].interfaces
                    let success(witness) = capture table.read_instance(contract.index, product, source.span) else {
                        body.product_demand = present(ProductDemand.RegionalWitness(contract, product, source.span))
                        throw unsupported_reason(source.span, CheckReason.UnsupportedRegionalIterator)
                    }
                    let present(next) = table.witness_method(witness, b"next".to_vec()) else { throw unsupported_reason(source.span, CheckReason.UnsupportedRegionalIterator) }
                    let method = read context.declarations[next.module_index].functions[next.index]
                    if method.parameters.len() != 1usize || !method.parameters[0usize].is(context.types.store.place(Pointee.Product(product), PointerAccess.Mut)) ||
                        method.error.is_present() || method.unsafe_call { throw unsupported_reason(source.span, CheckReason.UnsupportedRegionalIterator) }
                    let present(payload) = context.types.store.optional_payload_of(method.result) else { throw unsupported_reason(source.span, CheckReason.UnsupportedRegionalIterator) }
                    let slot = try table.associated_index(contract.index, b"Item".to_vec(), source.span)
                    if !context.types.store.copy_value_type(payload).is(table.associated_value_type(context.types.store, witness, slot)) {
                        throw CheckError(CheckPhase.Type, source.span, "iterator result does not match its associated Item type")
                    }
                    iterator = present(next)
                    let header = read context.declarations[product.module_index].products[product.index]
                    if header.name.as_slice() == b"TextParts" || header.name.as_slice() == b"Split" ||
                        header.name.as_slice() == b"SplitAsciiWhitespace" || header.name.as_slice() == b"Lines" ||
                        store_is_text(context, context.types.store.copy_value_type(payload).id()) {
                        present(ValueType.Text(SliceBacking.Anonymous))
                    } else {
                        present(ValueType.from_data(context.types.store, context.types.store.copy_value_type(payload)))
                    }
                },
                present(ValueType.Product(product) | ValueType.ReadProduct(product)) => {
                    let direct_iter = if let present(ValueType.Product(_)) = seq {
                        try iterator_witness_or_demand(context, mut body, product, source.span)
                    } else { none }
                    let via_iterable = if direct_iter.is_none() {
                        let input_node = node(parsed, ungroup(parsed, input))
                        let make_name = if input_node.kind.is(NodeKind.Unary),
                            let success(op) = capture operator_span(parsed, input_node) {
                            let w = read bytes[op.begin as usize..op.end as usize]
                            if w == b"mut" { b"iter_mut".to_vec() }
                            else if w == b"read" { b"iter".to_vec() }
                            else { b"into_iter".to_vec() }
                        } else if let present(ValueType.ReadProduct(_)) = seq {
                            b"iter".to_vec()
                        } else {
                            b"into_iter".to_vec()
                        }
                        try iterable_witness_or_demand(context, mut body, product, take make_name, source.span)
                    } else { none }
                    if let present((next, payload)) = direct_iter {
                        // A product with its own Iterator.next loops through it, so no shape guess is needed.
                        iterator = present(next)
                        present(ValueType.from_data(context.types.store, payload))
                    } else if let present((make_fn, next, payload)) = via_iterable {
                        iterable_make = present(make_fn)
                        iterator = present(next)
                        present(ValueType.from_data(context.types.store, payload))
                    } else {
                    let header = read context.declarations[product.module_index].products[product.index]
                    let map_bucket = {
                        let pfields = read context.layouts[product.module_index][product.index].fields
                        if !pfields.is_empty(), let FieldType.Store(pft0) = pfields[0usize].field_type,
                            let present(tbl) = context.types.store.product_of(DataType.Store(pft0)) {
                            let tfields = read context.layouts[tbl.module_index][tbl.index].fields
                            if tfields.len() >= 2usize,
                                let present(ptr0) = context.types.store.field_pointer_of(tfields[0usize].field_type),
                                let present(ptr1) = context.types.store.field_pointer_of(tfields[1usize].field_type),
                                ptr1.is_scalar_pointee(Scalar.U8) {
                                match ptr0.pointee {
                                    Pointee.Product(bkt) => present(bkt),
                                    Pointee.Store(tid) => store_product_id(context, tid),
                                    _ => none
                                }
                            } else { none }
                        } else { none }
                    }
                    if let present(bucket) = map_bucket {
                        present(ValueType.ReadProduct(bucket))
                    } else if let present(app) = header.application.as_view(), !app.arguments.is_empty() {
                        let is_set = context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"Set"
                        let arg0 = app.arguments[0usize]
                        if context.types.store.identity_is_erased(arg0) || context.types.store.identity_slice_element(arg0).is_present() {
                            present(ValueType.Concrete(Scalar.U8))
                        } else {
                            identity_to_value_type(context, arg0, is_set)
                        }
                    } else if header.name.as_slice() == b"Chars" {
                        present(ValueType.Concrete(Scalar.Char))
                    } else if header.name.as_slice() == b"Split" || header.name.as_slice() == b"SplitAsciiWhitespace" ||
                        header.name.as_slice() == b"Lines" {
                        present(ValueType.Text(SliceBacking.Anonymous))
                    } else if header.name.as_slice() == b"Iter" {
                        if let present(std_root) = context.libraries.get(b"std".to_vec()),
                            let present(ffi_mod) = declared_module(context.sources, *std_root, b"ffi".to_vec()),
                            let present(found) = context.declarations[ffi_mod.index].type_names.get(b"OsStr".to_vec()),
                            let NominalType.Product(os_str) = *found {
                            present(ValueType.ReadByteProduct(os_str))
                        } else { present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) }
                    } else if header.name.as_slice() == b"SplitPaths" {
                        if let present(std_root) = context.libraries.get(b"std".to_vec()),
                            let present(path_mod) = declared_module(context.sources, *std_root, b"path".to_vec()),
                            let present(found) = context.declarations[path_mod.index].type_names.get(b"PathBuf".to_vec()),
                            let NominalType.Product(pb) = *found {
                            present(ValueType.Product(pb))
                        } else { present(ValueType.Text(SliceBacking.Anonymous)) }
                    } else { throw unsupported_reason(source.span, CheckReason.UnsupportedIterable) }
                    }
                },
                none => none,
                _ => { throw CheckError(CheckPhase.Type, item.span, "for requires a concrete range or array") }
            }
        }
    }
    body.loops[body.loops.len() - 1usize].in_range = false
    let mark = body.shadows.len()
    if tuple_pat {
        if !tuple_elem_types.is_empty() {
            let count = (pattern.children.end - pattern.children.begin) as usize
            for ti in 0usize..count {
                let cid = child(parsed, pattern, ti as u32)
                let cnode = node(parsed, cid)
                if cnode.kind.is(NodeKind.Name) && ti < tuple_elem_types.len() {
                    let idx = body.local_count
                    body.local_count += 1usize
                    body.bind_local(try name(bytes, parsed, cnode), Local(present(tuple_elem_types[ti]), Binding.Local(idx), false))
                }
            }
        } else {
            let prod_opt = match element {
                present(ValueType.Product(p)) => present(p),
                present(ValueType.ReadProduct(p)) => present(p),
                present(ValueType.Store(tid)) => store_product_id(context, tid),
                _ => none
            }
            if let present(product) = prod_opt {
                try bind_copy_tuple_pattern(context, mut body, pattern_id, product)
                binding = present(Binding.TuplePattern)
            } else if let present(ValueType.Store(tid)) = element,
                let present(elems) = store_tuple_components(context, tid) {
                try bind_store_tuple_pattern(context, mut body, pattern_id, tid, elems.as_slice())
                binding = present(Binding.TuplePattern)
            }
        }
    } else if !wildcard {
        let identifier = try name(bytes, parsed, pattern)
        let index = body.local_count
        body.local_count += 1usize
        body.bind_local(take identifier, Local(element, Binding.Local(index), false))
        binding = present(Binding.Local(index))
    }
    let iteration = try expression(context, mut body, child(parsed, item, offset + 2u32),
        reachable && element.is_present())
    if let present(make_fn) = iterable_make, let present(next) = iterator {
        let slot = if let present(Binding.Local(index)) = binding { present(index) } else { none }
        binding = present(Binding.IterableLoop(make_fn, next, slot))
    } else if let present(next) = iterator {
        let slot = if let present(Binding.Local(index)) = binding { present(index) } else { none }
        binding = present(Binding.IteratorLoop(next, slot))
    }
    body.restore_scope(mark)
    let _ = body.loops.pop().or_panic()
    finish_expression(mut body, id, if element.is_present() { unit } else { none }, binding, byte_view)
}

fn control_expression<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    id: NodeId, reachable: bool, byte_view: bool, pattern_conditions: bool, loop_patterns: bool): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    var binding: Binding? = none
    let scalar = match item.kind {
        NodeKind.Condition => {
            if !pattern_conditions { throw unsupported_reason(item.span, CheckReason.UnsupportedConditionPattern) }
            let expr_id = child(parsed, item, 1u32)
            let expr_node = node(parsed, expr_id)
            let pattern = child(parsed, item, 0u32)
            let alternatives = node(parsed, pattern)
            if expr_node.kind.is(NodeKind.Tuple) {
                var elem_types = List<ValueType>()
                for ti in expr_node.children.begin..expr_node.children.end {
                    let tv = try expression(context, mut body, parsed.children[ti as usize], reachable, false, false, none, false, false, true)
                    let present(t) = tv else { return none }
                    elem_types.push(t)
                }
                let alt_count = if alternatives.kind.is(NodeKind.PatternOr) { alternatives.children.end - alternatives.children.begin } else { 1u32 }
                for ai in 0u32..alt_count {
                    let sub_id = if alternatives.kind.is(NodeKind.PatternOr) { child(parsed, alternatives, ai) } else { pattern }
                    let sub = node(parsed, sub_id)
                    let reg = ai == 0u32
                    if sub.kind.is(NodeKind.PatternTuple) {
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
                                    try check_scalar_pattern(context, mut body, cid, scalar, reg)
                                } else {
                                    let lit_vt = try expression(context, mut body, cid, reachable, false, false, present(ValueType.Concrete(scalar)))
                                    try require_value_type(context, mut body, lit_vt, ValueType.Concrete(scalar), cnode.span)
                                }
                                continue
                            }
                            if cnode.kind.is(NodeKind.Name) && reg {
                                let sp = try name(bytes, parsed, cnode)
                                let slot = Binding.Local(body.local_count)
                                body.local_count += 1usize
                                body.bind_local(take sp, Local(present(ety), slot, false))
                            } else if cnode.kind.is(NodeKind.PatternAt) || cnode.kind.is(NodeKind.PatternArray) {
                                let _ = try check_subpattern(context, mut body, cid, ety, false, reg)
                            } else if cnode.kind.is(NodeKind.PatternVariant) {
                                if let ValueType.Enumeration(owner) = ety {
                                    let _ = try pattern_variant(context, mut body, cid, owner, true, false, reg)
                                } else if let ValueType.Store(_) = ety {
                                    let _ = try check_subpattern(context, mut body, cid, ety, false, reg)
                                }
                            }
                        }
                    }
                }
                return present(ValueType.Concrete(Scalar.Bool))
            }
            let viewed_name = expr_node.kind.is(NodeKind.Name) && {
                if let success(sp) = capture name(bytes, parsed, expr_node),
                    let present(loc) = context.resolve(body, sp) {
                    let non_take = match loc.binding {
                        Binding.Parameter(slot) =>
                            context.owner.index >= context.declarations[context.owner.module_index].functions.len() ||
                            super.calls.call_backing.declared_mode(context, context.owner, slot, b"take") != present(true),
                        Binding.Local(slot) => body.read_enum_bindings.contains(slot),
                        _ => false
                    }
                    let is_view = match loc.scalar {
                        present(ValueType.ReadProduct(_)) => true,
                        present(ValueType.Store(tid)) => context.types.store.is_view(tid),
                        _ => false
                    }
                    non_take || is_view
                } else { false }
            }
            let cond_projecting = expr_node.kind.is(NodeKind.Field) || viewed_name
            let input = try expression(context, mut body, expr_id, reachable, false, false, none, false, false, cond_projecting)
            if alternatives.kind.is(NodeKind.PatternWildcard) {
                return if input.is_present() { present(ValueType.Concrete(Scalar.Bool)) } else { none }
            }
            if alternatives.kind.is(NodeKind.Name) {
                let sp = try name(bytes, parsed, alternatives)
                let slot = Binding.Local(body.local_count)
                body.local_count += 1usize
                body.bind_local(take sp, Local(input, slot, false))
                body.record(pattern, Fact(input, present(slot), none))
                return if input.is_present() { present(ValueType.Concrete(Scalar.Bool)) } else { none }
            }
            if alternatives.kind.is(NodeKind.PatternTuple) {
                if let present(ValueType.Product(prod)) = input {
                    try bind_copy_tuple_pattern(context, mut body, pattern, prod)
                } else if let present(ValueType.Store(tid)) = input {
                    if let present(prod) = store_product_id(context, tid) {
                        try bind_copy_tuple_pattern(context, mut body, pattern, prod)
                    } else if let present(elems) = store_tuple_components(context, tid) {
                        try bind_store_tuple_pattern(context, mut body, pattern, tid, elems.as_slice())
                    }
                }
                return if input.is_present() { present(ValueType.Concrete(Scalar.Bool)) } else { none }
            }
            if alternatives.kind.is(NodeKind.PatternVariant) &&
                alternatives.children.end - alternatives.children.begin == 2u32 {
                let tag = node(parsed, child(parsed, alternatives, 0u32)).span
                let tag_bytes = read bytes[tag.begin as usize..tag.end as usize]
                if tag_bytes == b"present" {
                    if input.is_none() {
                        let subpattern = node(parsed, child(parsed, alternatives, 1u32))
                        if !subpattern.kind.is(NodeKind.PatternWildcard) { throw unsupported_reason(subpattern.span, CheckReason.UnsupportedOptionalPattern) }
                        body.record(id, Fact(none, present(Binding.OptionalPattern(none)), none))
                        return none
                    }
                    let payload_dt = match input {
                        present(ValueType.Optional(payload)) =>
                            if cond_projecting, let nylon_types.CopyPayload.Product(p) = payload,
                                !context.declarations[p.module_index].products[p.index].copyable {
                                context.types.store.place(Pointee.Product(p), PointerAccess.Read)
                            } else { context.types.store.copy_value_type(payload) },
                        present(ValueType.ByteSlicePointer(_)) => context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic(),
                        present(ValueType.Store(tid)) => {
                            let (inner_tid, was_view, _) = store_unwrap_view(context, tid)
                            let present(pay_tid) = context.types.store.optional_payload(inner_tid) else {
                                throw CheckError(CheckPhase.Type, alternatives.span, "present pattern requires an optional value")
                            }
                            if (cond_projecting || was_view), !context.types.store.is_view(pay_tid),
                                let present(p) = store_product_id(context, pay_tid),
                                !context.declarations[p.module_index].products[p.index].copyable {
                                context.types.store.place(Pointee.Product(p), PointerAccess.Read)
                            } else {
                                store_to_data_type(context, pay_tid)
                            }
                        },
                        _ => {
                            throw CheckError(CheckPhase.Type, alternatives.span, "present pattern requires an optional value")
                        }
                    }
                    let index = try bind_variant_payload(context, mut body, alternatives, payload_dt, true)
                    body.record(id, Fact(present(ValueType.Concrete(Scalar.Bool)), present(Binding.OptionalPattern(index)), none))
                    return present(ValueType.Concrete(Scalar.Bool))
                }
                if tag_bytes == b"success" || tag_bytes == b"failure" {
                    if input.is_none() { return none }
                    let ty = if let present(ValueType.Outcome(outcome)) = input {
                        if tag_bytes == b"failure" { context.types.store.effect_value_type(outcome.err) } else { context.types.store.effect_value_type(outcome.ok) }
                    } else if let present(ValueType.Store(tid)) = input,
                        let present((ok_tid, err_tid)) = context.types.store.outcome_parts(store_unwrap_view(context, tid).0) {
                        store_to_data_type(context, if tag_bytes == b"failure" { err_tid } else { ok_tid })
                    } else {
                        throw CheckError(CheckPhase.Type, alternatives.span, "outcome pattern requires an Outcome value")
                    }
                    let index = try bind_variant_payload(context, mut body, alternatives, ty, true)
                    body.record(id, Fact(present(ValueType.Concrete(Scalar.Bool)), present(Binding.TaggedPattern(tag_bytes == b"failure", index)), none))
                    return present(ValueType.Concrete(Scalar.Bool))
                }
            }
            if alternatives.kind.is(NodeKind.PatternOr), let present(ValueType.Optional(payload)) = input {
                let or_payload_dt = if cond_projecting, let nylon_types.CopyPayload.Product(p) = payload,
                    !context.declarations[p.module_index].products[p.index].copyable {
                    context.types.store.place(Pointee.Product(p), PointerAccess.Read)
                } else { context.types.store.copy_value_type(payload) }
                for position in alternatives.children.begin..alternatives.children.end {
                    let sub = node(parsed, parsed.children[position as usize])
                    if sub.kind.is(NodeKind.PatternVariant) && sub.children.end - sub.children.begin == 2u32 && position == alternatives.children.begin {
                        let _ = try bind_variant_payload(context, mut body, sub, or_payload_dt, true)
                    }
                }
                return present(ValueType.Concrete(Scalar.Bool))
            }
            if alternatives.kind.is(NodeKind.PatternOr), let present(ValueType.Store(tid)) = input,
                let present(pay_tid) = context.types.store.optional_payload(store_unwrap_view(context, tid).0) {
                let or_payload_dt = store_to_data_type(context, pay_tid)
                for position in alternatives.children.begin..alternatives.children.end {
                    let sub = node(parsed, parsed.children[position as usize])
                    if sub.kind.is(NodeKind.PatternVariant) && sub.children.end - sub.children.begin == 2u32 && position == alternatives.children.begin {
                        let _ = try bind_variant_payload(context, mut body, sub, or_payload_dt, true)
                    }
                }
                return present(ValueType.Concrete(Scalar.Bool))
            }
            if alternatives.kind.is(NodeKind.PatternAt) {
                let present(inp) = input else { return none }
                let _ = try check_subpattern(context, mut body, pattern, inp, false, true)
                return present(ValueType.Concrete(Scalar.Bool))
            }
            if alternatives.kind.is(NodeKind.PatternArray) {
                let present(inp) = input else { return none }
                let _ = try check_array_pattern(context, mut body, pattern, inp, false, true)
                return present(ValueType.Concrete(Scalar.Bool))
            }
            if alternatives.kind.is(NodeKind.PatternRange) || alternatives.kind.is(NodeKind.PatternLiteral) ||
                alternatives.kind.is(NodeKind.Integer) || alternatives.kind.is(NodeKind.Character) ||
                alternatives.kind.is(NodeKind.Byte) || alternatives.kind.is(NodeKind.Boolean) || alternatives.kind.is(NodeKind.Unary) {
                let present(inp) = input else { return none }
                if value_is_non_scalar(context, inp) {
                    throw CheckError(CheckPhase.Type, alternatives.span, "scalar pattern cannot match a non-scalar scrutinee")
                }
                let sc = value_scalar(context, mut body, inp).or(Scalar.I32)
                try require_value_type(context, mut body, input, ValueType.Concrete(sc), alternatives.span)
                try check_scalar_pattern(context, mut body, pattern, sc, true)
                return present(ValueType.Concrete(Scalar.Bool))
            }
            if alternatives.kind.is(NodeKind.PatternOr), let present(inp) = input {
                if is_store_array_or_slice(context, inp) {
                    let _ = try check_subpattern(context, mut body, pattern, inp, false, true)
                    return present(ValueType.Concrete(Scalar.Bool))
                }
                if !value_is_non_scalar(context, inp), (if let ValueType.Enumeration(_) | ValueType.Optional(_) | ValueType.Outcome(_) | ValueType.Product(_) = inp { false } else { true }) {
                    let sc = value_scalar(context, mut body, inp).or(Scalar.I32)
                    try require_value_type(context, mut body, input, ValueType.Concrete(sc), alternatives.span)
                    try check_scalar_pattern(context, mut body, pattern, sc, true)
                    return present(ValueType.Concrete(Scalar.Bool))
                }
            }
            if let present(ValueType.Store(tid)) = input, store_enum_id(context, tid).is_none() {
                let (inner_tid, _, _) = store_unwrap_view(context, tid)
                if context.types.store.is_sum(inner_tid) {
                    let sum_read_payload = cond_projecting && !context.types.store.is_copy(inner_tid)
                    if alternatives.kind.is(NodeKind.PatternOr) {
                        for position in alternatives.children.begin..alternatives.children.end {
                            let _ = try check_store_sum_pattern(context, mut body, parsed.children[position as usize], inner_tid, true, sum_read_payload, position == alternatives.children.begin)
                        }
                    } else {
                        let _ = try check_store_sum_pattern(context, mut body, pattern, inner_tid, true, sum_read_payload, true)
                    }
                    return present(ValueType.Concrete(Scalar.Bool))
                }
            }
            let owner = try pattern_enum_in_context(context, input, item.span)
            let enum_read_payload = cond_projecting && !context.declarations[owner.module_index].enumerations[owner.index].copyable
            if alternatives.kind.is(NodeKind.PatternOr) {
                for position in alternatives.children.begin..alternatives.children.end {
                    let _ = try pattern_variant(context, mut body, parsed.children[position as usize], owner, true, enum_read_payload, position == alternatives.children.begin)
                }
            } else {
                let _ = try pattern_variant(context, mut body, pattern, owner, true, enum_read_payload, true)
            }
            present(ValueType.Concrete(Scalar.Bool))
        },
        NodeKind.Conditions => {
            var active = true
            var can_skip = false
            var completes = true
            for index in item.children.begin..item.children.end {
                let id = parsed.children[index as usize]
                let span = node(parsed, id).span
                let clause = try expression(context, mut body, id, reachable && active, false, pattern_conditions, none, false, loop_patterns)
                if let present(value) = clause, !store_unify(context, mut body, value, ValueType.Concrete(Scalar.Bool)) {
                    throw CheckError(CheckPhase.Type, span, "conditional clause must be bool")
                }
                if active {
                    if clause.is_none() && !can_skip { completes = false }
                    let literal = literal_condition(context.source, id)
                    active = clause.is_present() && literal != present(false)
                    can_skip = can_skip || literal != present(true)
                }
            }
            if completes { present(ValueType.Concrete(Scalar.Bool)) } else { none }
        },
        NodeKind.While | NodeKind.Loop => {
            let label_node = loop_label(parsed, item)
            let offset = if label_node.is_present() { 1u32 } else { 0u32 }
            let conditional = item.kind.is(NodeKind.While)
            let isolation = body.loop_isolation
            if !reachable { body.loop_isolation = present(body.loops.len()) }
            let result = if conditional { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            body.loops.push(LoopScope(id, label_node, result, false, false, ))
            let mark = body.shadows.len()
            let (condition_completes, literal) = if conditional {
                let condition = child(parsed, item, offset)
                let scalar = try expression(context, mut body, condition, true, false, true, none, false, true)
                try require_value_type(context, mut body, scalar, ValueType.Concrete(Scalar.Bool), item.span)
                (scalar.is_present(), literal_condition(context.source, condition))
            } else { (true, present(true)) }
            let iteration = try expression(context, mut body, parsed.children[(item.children.end - 1u32) as usize],
                reachable && condition_completes && literal != present(false))
            body.restore_scope(mark)
            let scope = body.loops.pop().or_panic()
            body.loop_isolation = isolation
            if scope.exits || (condition_completes && literal != present(true)) { scope.result } else { none }
        },
        NodeKind.Break | NodeKind.Continue => {
            let label_node = loop_label(parsed, item)
            let target = try loop_target(context.source, body.loops, item, label_node)
            if body.loops[target].in_range { throw unsupported_reason(item.span, CheckReason.UnsupportedLoopControl) }
            binding = present(Binding.Loop(body.loops[target].id))
            if item.kind.is(NodeKind.Break) {
                let offset = if label_node.is_present() { 1u32 } else { 0u32 }
                let actual = if item.children.begin + offset == item.children.end {
                    present(ValueType.Concrete(Scalar.Unit))
                } else { try expression(context, mut body, child(parsed, item, offset), reachable) }
                let expected = body.loops[target].result
                if let present(value) = expected {
                    try require_value_type(context, mut body, actual, value, item.span)
                } else { body.loops[target].result = actual }
                let isolation = body.loop_isolation
                if reachable && actual.is_present() && target >= isolation.or(0usize) {
                    body.loops[target].exits = true
                }
            }
            none
        },
        _ => { throw unsupported_reason(item.span, CheckReason.UnsupportedControlExpression) }
    }
    if let present(ValueType.Array(_)) = scalar,
        item.kind.is(NodeKind.Loop) {
        throw unsupported_reason(item.span, CheckReason.UnsupportedArrayBranchResult)
    }
    finish_expression(mut body, id, scalar, binding, byte_view)
}

fn check_if<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    reachable: bool, byte_view: bool, expected_value: ValueType?): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let mark = body.shadows.len()
    let condition = child(parsed, item, 0)
    let condition_span = node(parsed, condition).span
    let condition_type = try expression(context, mut body, condition, reachable, false, true)
    if let present(value) = condition_type, !store_unify(context, mut body, value, ValueType.Concrete(Scalar.Bool)) {
        throw CheckError(CheckPhase.Type, condition_span, "if condition must be bool")
    }
    let consequent = child(parsed, item, 1)
    let consequent_span = node(parsed, consequent).span
    let literal = literal_condition(context.source, condition)
    let live = reachable && condition_type.is_present()
    let has_else = item.children.end - item.children.begin == 3u32
    let cons_is_none = expected_value.is_none() && has_else && {
        let cn = node(parsed, consequent)
        if cn.kind.is(NodeKind.Block) && cn.children.end > cn.children.begin {
            node(parsed, child(parsed, cn, cn.children.end - cn.children.begin - 1u32)).kind.is(NodeKind.None)
        } else { cn.kind.is(NodeKind.None) }
    }
    let (result, alternative) = if cons_is_none {
        body.restore_scope(mark)
        let alt = try expression(context, mut body, child(parsed, item, 2), live && literal != present(true), byte_view, false, expected_value)
        let res = try expression(context, mut body, consequent, live && literal != present(false), byte_view, false, alt)
        (res, alt)
    } else {
        let res = try expression(context, mut body, consequent, live && literal != present(false), byte_view, false, expected_value)
        body.restore_scope(mark)
        let alt_expected = if expected_value.is_present() { expected_value }
            else if let present(ValueType.Optional(nylon_types.CopyPayload.Product(p))) = res {
                if tuple_has_placeholder(context, present(ValueType.Product(p))) { none } else { res }
            } else if let present(ValueType.Optional(_) | ValueType.ByteSlicePointer(_)) = res { res }
            else if let present(ValueType.Product(p)) = res,
                !context.declarations[p.module_index].products[p.index].members.kind.is(NodeKind.TypeTuple) &&
                !context.declarations[p.module_index].products[p.index].members.kind.is(NodeKind.Tuple) { res }
            else if let present(ValueType.Store(tid)) = res {
                let st = read context.types.store
                if st.is_optional(tid) || st.is_pointer(tid) || st.is_slice(tid) || store_is_text(context, tid) { res }
                else if let present(p) = store_product_id(context, tid),
                    !context.declarations[p.module_index].products[p.index].members.kind.is(NodeKind.TypeTuple) &&
                    !context.declarations[p.module_index].products[p.index].members.kind.is(NodeKind.Tuple) { res }
                else { none }
            }
            else { none }
        let alt = if has_else {
            try expression(context, mut body, child(parsed, item, 2), live && literal != present(true), byte_view, false, alt_expected)
        } else { present(ValueType.Concrete(Scalar.Unit)) }
        (res, alt)
    }
    var joined = if result.is_present() { result } else { alternative }
    if let present(left) = result, let present(right) = alternative,
        !store_unify(context, mut body, left, right) && !store_unify(context, mut body, right, left) {
        joined = join_view_types(context.types.store, left, right)
        if joined.is_none(), let ValueType.Product(p1) = left, let ValueType.Product(p2) = right {
            joined = try join_tuple_or_demand(context, mut body, p1, p2, consequent_span)
        }
        if joined.is_none(),
            let ValueType.Optional(nylon_types.CopyPayload.Product(p1)) = left,
            let ValueType.Optional(nylon_types.CopyPayload.Product(p2)) = right,
            let present(ValueType.Product(p)) = try join_tuple_or_demand(context, mut body, p1, p2, consequent_span) {
            joined = present(ValueType.Optional(nylon_types.CopyPayload.Product(p)))
        }
        if joined.is_none() {
            throw CheckError(CheckPhase.Type, consequent_span, "if branches must have the same result type")
        }
    }
    if let present(final_val) = joined {
        rewrite_branch_result(context, mut body, consequent, final_val)
        if has_else { rewrite_branch_result(context, mut body, child(parsed, item, 2), final_val) }
    }
    if condition_type.is_none() || (literal == present(true) && result.is_none()) ||
        (literal == present(false) && alternative.is_none()) { none }
    else { joined }
}

fn binary_rhs<region r>(read context: Context<region r>, mut body: Body, id: NodeId, item: SyntaxNode,
    lhs: ValueType?, reachable: bool): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let operator = try operator_span(parsed, item)
    let spelling = read bytes[operator.begin as usize..operator.end as usize]
    let logical = spelling == b"&&" || spelling == b"||"
    let literal = if logical { literal_condition(context.source, child(parsed, item, 0)) } else { none }
    let skips = literal == present(spelling == b"||")
    let equality = spelling == b"==" || spelling == b"!="
    let rhs_expected = if equality { lhs } else { none }
    let rhs = try expression(context, mut body, child(parsed, item, 1), reachable && lhs.is_present() && !skips,
        false, false, rhs_expected, projecting: equality)
    let slice_comparison = match (lhs, rhs) {
        (present(l), _) if l.is_bytes() || l.is_text() => true,
        (_, present(r)) if r.is_bytes() || r.is_text() => true,
        (present(ValueType.TrackedSlice(_, _)), _) | (_, present(ValueType.TrackedSlice(_, _))) => true,
        _ => false
    }
    if !slice_comparison && (equality || spelling == b"<" || spelling == b"<=" || spelling == b">" || spelling == b">=") &&
        (view_operand(parsed, bytes, child(parsed, item, 0)) || view_operand(parsed, bytes, child(parsed, item, 1))) {
        throw CheckError(CheckPhase.Type, item.span, "view comparisons require explicitly comparing the referenced values")
    }
    if !body.required_constant && (equality || spelling == b"<" || spelling == b"<=" || spelling == b">" || spelling == b">=") {
        let lhs_enum = match lhs {
            present(ValueType.Enumeration(id)) => present(id),
            present(ValueType.Store(tid)) => store_enum_id(context, tid),
            _ => none
        }
        let rhs_enum = match rhs {
            present(ValueType.Enumeration(id)) => present(id),
            present(ValueType.Store(tid)) => store_enum_id(context, tid),
            _ => none
        }
        if let present(left) = lhs_enum, let present(right) = rhs_enum, left.is(right),
            let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(cmp) = declared_module(context.sources, *core_root, b"cmp".to_vec()) {
            if equality,
                let present(nominal) = context.declarations[cmp.index].type_names.get(b"PartialEq".to_vec()),
                let NominalType.Interface(contract) = *nominal {
                let method = if spelling == b"==" { b"eq".to_vec() } else { b"ne".to_vec() }
                if let success(target) = capture context.declarations[contract.module_index].interfaces.select(contract.index,
                    interfaces.Target.Enumeration(left), List<Pointee>(), method, operator) {
                    let result = present(ValueType.Concrete(Scalar.Bool))
                    body.record(id, Fact(result, present(Binding.EnumComparison(target)), none))
                    return result
                }
                if value_is_owned(context, lhs) {
                    throw CheckError(CheckPhase.Type, operator, "enum does not implement PartialEq")
                }
            } else if !equality,
                let present(nominal) = context.declarations[cmp.index].type_names.get(b"PartialOrd".to_vec()),
                let NominalType.Interface(contract) = *nominal {
                let method = if spelling == b"<" { b"lt".to_vec() } else if spelling == b"<=" { b"le".to_vec() }
                    else if spelling == b">" { b"gt".to_vec() } else { b"ge".to_vec() }
                let witness = if let success(t) = capture context.declarations[contract.module_index].interfaces.select(contract.index,
                    interfaces.Target.Enumeration(left), List<Pointee>(), method, operator) { present(t) }
                else if let success(t) = capture context.declarations[contract.module_index].interfaces.select(contract.index,
                    interfaces.Target.Enumeration(left), List<Pointee>(), b"partial_cmp".to_vec(), operator) { present(t) }
                else { none }
                if let present(target) = witness {
                    let result = present(ValueType.Concrete(Scalar.Bool))
                    body.record(id, Fact(result, present(Binding.EnumComparison(target)), none))
                    return result
                }
            }
        }
    }
    let lhs_is_ptr = match lhs {
        present(ValueType.DoublePointer(_, _)) => true,
        present(ValueType.Store(tid)) => context.types.store.is_pointer(tid),
        _ => false
    }
    let rhs_is_ptr = match rhs {
        present(ValueType.DoublePointer(_, _)) => true,
        present(ValueType.Store(tid)) => context.types.store.is_pointer(tid),
        _ => false
    }
    if !body.required_constant && (spelling == b"==" || spelling == b"!=") && (lhs_is_ptr || rhs_is_ptr) {
        if lhs.is_none() || rhs.is_none() { return none }
        if let present(l) = lhs, let present(r) = rhs,
            (store_unify(context, mut body, l, r) || store_unify(context, mut body, r, l)) {
            return present(ValueType.Concrete(Scalar.Bool))
        }
        if let present(ValueType.DoublePointer(la, _)) = lhs, let present(ValueType.Store(rtid)) = rhs,
            let present(right) = context.types.store.thin_pointer_parts(rtid),
            (la as u32) == (right.access as u32) {
            return present(ValueType.Concrete(Scalar.Bool))
        }
        if let present(ValueType.Store(ltid)) = lhs, let present(left) = context.types.store.thin_pointer_parts(ltid),
            let present(ValueType.DoublePointer(ra, _)) = rhs,
            (left.access as u32) == (ra as u32) {
            return present(ValueType.Concrete(Scalar.Bool))
        }
        throw CheckError(CheckPhase.Type, operator, "comparison operands must have the same type")
    }
    if !body.required_constant && (spelling == b"==" || spelling == b"!=" || spelling == b"<" ||
        spelling == b"<=" || spelling == b">" || spelling == b">="),
        let present(left) = lhs, let present(right) = rhs,
        value_is_non_scalar(context, left) || value_is_non_scalar(context, right) {
        let eq_only = spelling == b"==" || spelling == b"!="
        let l_bytes = left.is_bytes() ||
            (if let ValueType.Store(tid) = left { store_is_bytes(context, tid) } else { false }) ||
            (if let ValueType.Array(a) = left { a.element.is(Scalar.U8) } else { false }) ||
            (if let ValueType.Product(p) | ValueType.ReadProduct(p) = left {
                let hdr = read context.declarations[p.module_index].products[p.index]
                hdr.name.as_slice() == b"List<u8>" || (
                    if let present(app) = hdr.application.as_view(), !app.arguments.is_empty(),
                        context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"List",
                        app.arguments[0usize].id().same(nylon_types.store.records.TypeId.u8()) { true } else { false }
                )
            } else { false })
        let r_bytes = right.is_bytes() ||
            (if let ValueType.Store(tid) = right { store_is_bytes(context, tid) } else { false }) ||
            (if let ValueType.Array(a) = right { a.element.is(Scalar.U8) } else { false }) ||
            (if let ValueType.Product(p) | ValueType.ReadProduct(p) = right {
                let hdr = read context.declarations[p.module_index].products[p.index]
                hdr.name.as_slice() == b"List<u8>" || (
                    if let present(app) = hdr.application.as_view(), !app.arguments.is_empty(),
                        context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"List",
                        app.arguments[0usize].id().same(nylon_types.store.records.TypeId.u8()) { true } else { false }
                )
            } else { false })
        let l_text = left.is_text() || (if let ValueType.Store(tid) = left { store_is_text(context, tid) } else { false })
        let r_text = right.is_text() || (if let ValueType.Store(tid) = right { store_is_text(context, tid) } else { false })
        let l_slice = left.slice().is_present() || (if let ValueType.Store(tid) = left { context.types.store.is_slice(store_unwrap_view(context, tid).0) } else { false })
        let r_slice = right.slice().is_present() || (if let ValueType.Store(tid) = right { context.types.store.is_slice(store_unwrap_view(context, tid).0) } else { false })
        let ok = if l_bytes && r_bytes { true }
            else if l_text && r_text { true }
            else if eq_only && l_slice && r_slice { true }
            else if eq_only && ((is_list(context, left) && (r_slice || (if let ValueType.Array(_) = right { true } else { false }))) ||
                (is_list(context, right) && (l_slice || (if let ValueType.Array(_) = left { true } else { false })))) { true }
            // Arrays, slices and optionals order structurally.
            else if !eq_only && (l_slice || (if let ValueType.Array(_) = left { true } else { false })) &&
                (r_slice || (if let ValueType.Array(_) = right { true } else { false })) { true }
            else if !eq_only, let ValueType.Optional(a) = left, let ValueType.Optional(b) = right {
                context.types.store.copy_value_type(a).is(context.types.store.copy_value_type(b))
            }
            else if eq_only, let ValueType.Optional(lp) = left, let ValueType.Optional(rp) = right {
                match (lp, rp) {
                    (nylon_types.CopyPayload.Product(a) | nylon_types.CopyPayload.ReadProduct(a),
                     nylon_types.CopyPayload.Product(b) | nylon_types.CopyPayload.ReadProduct(b)) => a.is(b),
                    (nylon_types.CopyPayload.Enumeration(a) | nylon_types.CopyPayload.ReadEnumeration(a),
                     nylon_types.CopyPayload.Enumeration(b) | nylon_types.CopyPayload.ReadEnumeration(b)) => a.is(b),
                    (nylon_types.CopyPayload.Store(a), nylon_types.CopyPayload.Store(b)) =>
                        store_types_compatible(context.types.store, a, b),
                    _ => context.types.store.copy_value_type(lp).is(context.types.store.copy_value_type(rp))
                }
            }
            else if eq_only, let ValueType.Enumeration(a) = left, let ValueType.Enumeration(b) = right { a.is(b) }
            else if eq_only && (store_unify(context, mut body, left, right) || store_unify(context, mut body, right, left)) { true }
            else {
                let lp = match left {
                    ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.ReadByteProduct(p) => present(p),
                    ValueType.Store(tid) => store_product_id(context, tid),
                    _ => none
                }
                let rp = match right {
                    ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.ReadByteProduct(p) => present(p),
                    ValueType.Store(tid) => store_product_id(context, tid),
                    _ => none
                }
                if let present(a) = lp, let present(b) = rp { a.is(b) }
                else if let ValueType.Store(a) = left, let ValueType.Store(b) = right {
                    store_types_compatible(context.types.store, a, b)
                } else { false }
            }
        if ok {
            // A nominal product compares only through its declared comparison interface.
            if !(l_bytes && r_bytes) && !(l_text && r_text) && !is_list(context, left), let present(product) = match left {
                ValueType.Product(p) | ValueType.ReadProduct(p) => present(p),
                ValueType.Store(tid) => store_product_id(context, tid),
                _ => none
            } {
                let header = read context.declarations[product.module_index].products[product.index]
                if header.application.is_none() && header.parameters.is_empty() && !header.name.is_empty() &&
                    header.name[0usize] != b'(' && !comparison_declared(context, product, eq_only, operator) {
                    throw CheckError(CheckPhase.Type, item.span, "product comparisons require a declared comparison interface")
                }
            }
            // Ordering two values of one product (not bytes or text, which compare natively) calls its PartialOrd method.
            if !eq_only && !(l_bytes && r_bytes) && !(l_text && r_text), let present(product) = match left {
                ValueType.Product(p) | ValueType.ReadProduct(p) => present(p),
                ValueType.Store(tid) => store_product_id(context, tid),
                _ => none
            } {
                let method = if spelling == b"<" { b"lt".to_vec() } else if spelling == b"<=" { b"le".to_vec() }
                    else if spelling == b">" { b"gt".to_vec() } else { b"ge".to_vec() }
                let witness = if let present(t) = ordering_witness(context, product, method, operator) { present(t) }
                    else { ordering_witness(context, product, b"partial_cmp".to_vec(), operator) }
                if let present(target) = witness {
                    let result = present(ValueType.Concrete(Scalar.Bool))
                    body.record(id, Fact(result, present(Binding.EnumComparison(target)), none))
                    return result
                }
                if has_generic_extension_member(context.types.store, context.sources, context.declarations,
                    context.package_mounts, context.libraries, product, b"partial_cmp".to_vec(), false) {
                    body.product_demand = present(ProductDemand.GenericMethod(product, b"partial_cmp".to_vec(), operator))
                    throw unsupported_reason(operator, CheckReason.UnsupportedBinaryOperation)
                }
            }
            return present(ValueType.Concrete(Scalar.Bool))
        }
    }
    if (spelling == b"+" || spelling == b"-" || spelling == b"*" || spelling == b"/" ||
        spelling == b"%" || spelling == b"&" || spelling == b"|" || spelling == b"^" ||
        spelling == b"<<" || spelling == b">>") {
        if let present(left) = lhs {
            if let present(right) = rhs {
                if value_is_non_scalar(context, left) || value_is_non_scalar(context, right) {
                    if let present(core_root) = context.libraries.get(b"core".to_vec()) {
                        if let present(ops_mod) = declared_module(context.sources, *core_root, b"ops".to_vec()) {
                            let (iface_name, method_name) = if spelling == b"+" { (b"Add".to_vec(), b"add".to_vec()) }
                                else if spelling == b"-" { (b"Sub".to_vec(), b"sub".to_vec()) }
                                else if spelling == b"*" { (b"Mul".to_vec(), b"mul".to_vec()) }
                                else if spelling == b"/" { (b"Div".to_vec(), b"div".to_vec()) }
                                else if spelling == b"%" { (b"Rem".to_vec(), b"rem".to_vec()) }
                                else if spelling == b"&" { (b"BitAnd".to_vec(), b"bitand".to_vec()) }
                                else if spelling == b"|" { (b"BitOr".to_vec(), b"bitor".to_vec()) }
                                else if spelling == b"^" { (b"BitXor".to_vec(), b"bitxor".to_vec()) }
                                else if spelling == b"<<" { (b"Shl".to_vec(), b"shl".to_vec()) }
                                else { (b"Shr".to_vec(), b"shr".to_vec()) }
                            if let present(nominal) = context.declarations[ops_mod.index].type_names.get(iface_name) {
                                if let NominalType.Interface(contract) = *nominal {
                                    let target_opt: interfaces.Target? = match left {
                                        ValueType.Product(p) | ValueType.ReadProduct(p) => present(interfaces.Target.Product(p)),
                                        ValueType.Store(tid) => {
                                            let (inner, _, _) = store_unwrap_view(context, tid)
                                            if let present(p) = store_product_id(context, inner) { present(interfaces.Target.Product(p)) }
                                            else if let present(sc) = store_scalar(inner) { present(interfaces.Target.Scalar(sc)) }
                                            else { none }
                                        },
                                        _ => {
                                            if let present(sc) = value_scalar(context, mut body, left) { present(interfaces.Target.Scalar(sc)) }
                                            else { none }
                                        }
                                    }
                                    if let present(target) = target_opt {
                                        var rhs_args = List<Pointee>()
                                        if let present(sc) = value_scalar(context, mut body, right) {
                                            rhs_args.push(Pointee.Scalar(sc))
                                        } else if let ValueType.Product(rp) | ValueType.ReadProduct(rp) = right {
                                            rhs_args.push(Pointee.Product(rp))
                                        } else if let ValueType.Store(rtid) = right {
                                            let (rinner, _, _) = store_unwrap_view(context, rtid)
                                            if let present(rp) = store_product_id(context, rinner) {
                                                rhs_args.push(Pointee.Product(rp))
                                            } else if let present(sc) = store_scalar(rinner) {
                                                rhs_args.push(Pointee.Scalar(sc))
                                            } else {
                                                rhs_args.push(Pointee.Store(rinner))
                                            }
                                        }
                                        let selected = match capture context.declarations[contract.module_index].interfaces.select(
                                            contract.index, target, take rhs_args, method_name, operator) {
                                            success(fn_id) => present(fn_id),
                                            failure(_) => match capture context.declarations[contract.module_index].interfaces.select(
                                                contract.index, target, List<Pointee>(), method_name, operator) {
                                                success(fn_id) => present(fn_id),
                                                failure(_) => none
                                            }
                                        }
                                        if let present(fn_id) = selected {
                                            let sig = read context.declarations[fn_id.module_index].functions[fn_id.index]
                                            if sig.parameters.len() == 2usize {
                                                let rhs_expected = ValueType.from_data(context.types.store, sig.parameters[1usize])
                                                try require_value_type(context, mut body, present(right), rhs_expected, operator)
                                                let res = present(ValueType.from_data(context.types.store, sig.result))
                                                body.record(id, Fact(res, present(Binding.EnumComparison(fn_id)), none))
                                                return res
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    if let present(actual) = lhs, value_is_non_scalar(context, actual) { throw unsupported_reason(operator, CheckReason.UnsupportedBinaryOperation) }
    if let present(actual) = rhs, value_is_non_scalar(context, actual) { throw unsupported_reason(operator, CheckReason.UnsupportedBinaryOperation) }
    if logical {
        let left_bool = if let present(left) = lhs { store_unify(context, mut body, left, ValueType.Concrete(Scalar.Bool)) } else { true }
        let right_bool = if let present(right) = rhs { store_unify(context, mut body, right, ValueType.Concrete(Scalar.Bool)) } else { true }
        if !left_bool || !right_bool {
            throw CheckError(CheckPhase.Type, operator, "logical operands must both be bool")
        }
        if literal.is_present() && !skips && rhs.is_none() { none } else { lhs }
    } else if spelling == b"==" || spelling == b"!=" || spelling == b"<" ||
              spelling == b"<=" || spelling == b">" || spelling == b">=" {
        if let present(left) = lhs, let present(right) = rhs {
            if !store_unify(context, mut body, left, right) && !store_unify(context, mut body, right, left) {
                throw CheckError(CheckPhase.Type, operator, "comparison operands must have the same type")
            }
            return present(ValueType.Concrete(Scalar.Bool))
        }
        none
    } else if spelling == b"+" || spelling == b"-" || spelling == b"*" ||
              spelling == b"/" || spelling == b"%" || spelling == b"&" ||
              spelling == b"|" || spelling == b"^" || spelling == b"<<" || spelling == b">>" {
        let shift = spelling == b"<<" || spelling == b">>"
        let bitwise = spelling == b"&" || spelling == b"|" || spelling == b"^"
        let message = if shift { "shift operands must both be integers" }
            else if bitwise { "bitwise operands must be integers of the same type" }
            else { "arithmetic operands must be integers of the same type" }
        if bitwise, let present(left) = lhs, let present(right) = rhs,
            let present(Scalar.Bool) = value_scalar(context, mut body, left),
            let present(Scalar.Bool) = value_scalar(context, mut body, right) {
            if body.required_constant { return lhs }
            throw unsupported_reason(operator, CheckReason.UnsupportedBoolBitwise)
        }
        let arithmetic = !shift && !bitwise
        if let present(left) = lhs, let present(scalar) = value_scalar(context, mut body, left),
            scalar.integer_width() == 0u32 && !(arithmetic && scalar.is_float()) {
            try reject_non_integer_operand(body, scalar, bitwise, item.span)
            throw CheckError(CheckPhase.Type, operator, message)
        }
        if let present(right) = rhs, let present(scalar) = value_scalar(context, mut body, right),
            scalar.integer_width() == 0u32 && !(arithmetic && scalar.is_float()) {
            try reject_non_integer_operand(body, scalar, bitwise, item.span)
            throw CheckError(CheckPhase.Type, operator, message)
        }
        if let present(left) = lhs, let present(right) = rhs {
            if !shift && !store_unify(context, mut body, left, right) && !store_unify(context, mut body, right, left) {
                // Two known scalars of different types: the seed unifies the left operand with
                // the right one and reports the whole operation.
                if let present(want) = value_scalar(context, mut body, right), let present(got) = value_scalar(context, mut body, left),
                    !want.is(got) {
                    super.super.record_type_mismatch(mut body, ValueType.Concrete(want), ValueType.Concrete(got), item.span)
                    throw CheckError(CheckPhase.Type, item.span, message)
                }
                throw CheckError(CheckPhase.Type, operator, message)
            }
            return lhs
        }
        none
    } else {
        throw unsupported_reason(operator, CheckReason.UnsupportedBinaryOperation)
    }
}

// The seed's diagnostics for an operand that is not an integer: a float under a bitwise operator
// and a character in required-constant arithmetic are reported at the whole operation.
fn reject_non_integer_operand(read body: Body, scalar: Scalar, bitwise: bool, span: Span): Unit throws CheckError {
    if bitwise && scalar.is_float() {
        throw CheckError(CheckPhase.Type, span, "operation requires a resolved bool or integer type")
    }
    if body.required_constant && scalar.is(Scalar.Char) {
        throw CheckError(CheckPhase.Type, span, "constant arithmetic requires integer operands")
    }
}

// The result type a function without a declared result takes from its body, as the seed's
// inferFunctionResult does: the body's value type, integer literals defaulting to i32. none
// keeps the declared Unit (no value, or a value this native port cannot yet name).
// A product the body needs before it can be checked (a tuple value's product) is left in `demands`.
internal fn infer_body_result<region r>(read context: Context<region r>, root: NodeId, unsafe_context: bool,
    mut demands: List<ProductDemand>, asynchronous: bool = false): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    var first = root
    while node(parsed, first).children.begin != node(parsed, first).children.end {
        first = child(parsed, node(parsed, first), 0u32)
    }
    let begin = first.index as usize
    let count = root.index as usize - begin + 1usize
    var body = Body(List<super.super.ClosureCapture>(), false, begin, List<Fact?>(), IntegerTypes(List<IntegerType>()), List<Literal>(), List<NodeId>(),
        List<(Span, ValueType)>(), List<Specialization>(), none, none,
        none, Map<usize, usize>(),
        Map<List<u8>, usize>(), List<usize>(), List<Local>(), List<Shadow>(), List<NodeId>(),
        List<LoopScope>(), none, 0usize, false, unsafe_context, false,
        Map<(u32, usize), NodeId>(), none, Set<usize>(), Map<u32, MutArgument>(), Map<u32, ErasedArgument>(),
        Set<usize>(), Set<usize>(), Set<(bool, usize)>(), Set<usize>(), Set<usize>(), Set<usize>(), Set<u32>(), Set<usize>(), Set<u32>(), none, false, none, asynchronous, true,
        alloc.string.from_text(""), none, false, List<super.super.ReportedError>(), none)
    body.expressions.reserve_exact(count)
    for _ in 0usize..count { body.expressions.push(none) }
    let checked = match capture expression(context, mut body, root, true, false, false, none) {
        success(found) => found,
        failure(error) => {
            match take core.mem.replace(mut body.product_demand, none) {
                present(demand) => { demands.push(take demand) },
                none => {}
            }
            throw error
        }
    }
    var yielded = checked
    if yielded.is_none() { yielded = body.inferred_return }
    if let present(ValueType.Closure(literal)) = yielded, !asynchronous {
        let demand = try super.super.generics.specialization.escaping_closures.escaping_local_closure(context, mut body, literal)
        match take demand {
            present(found) => { demands.push(take found); return none },
            none => {}
        }
    }
    let present(value) = yielded else {
        // A body that never yields its value (`loop {}`) has the result Never, unless an early
        // `return` decides the result instead.
        for index in begin..(begin + count) {
            if node(parsed, NodeId(index as u32)).kind.is(NodeKind.Return) { return none }
        }
        return present(ValueType.Concrete(Scalar.Never))
    }
    match value {
        ValueType.Concrete(scalar) => if scalar.is(Scalar.Unit) { none } else { present(value) },
        ValueType.Integer(_) => present(ValueType.Concrete(body.integers.known(value).or(Scalar.I32))),
        ValueType.Product(_) | ValueType.Enumeration(_) | ValueType.Optional(_) | ValueType.Outcome(_) => present(value),
        ValueType.Array(_) | ValueType.Store(_) | ValueType.Text(_) | ValueType.MutableBytes(_) => present(value),
        ValueType.TrackedSlice(_, _) | ValueType.ByteArray(_) | ValueType.RegionProduct(_, _) => present(value),
        ValueType.ExclusiveByteDescriptor(_, _) | ValueType.Callable(_) | ValueType.DoublePointer(_, _) => present(value),
        ValueType.ByteSlicePointer(_) | ValueType.Erased(_) | ValueType.AtomicOrdering | ValueType.AtomicPlace(_) => present(value),
        ValueType.ReadProduct(_) | ValueType.MutReceiverResult(_) | ValueType.ReadByteProduct(_) => present(value),
        ValueType.RawBytePointer(_, _) | ValueType.ScalarView(_, _) => present(value),
        _ => none
    }
}

internal fn export_body_detail<region r>(read context: Context<region r>, mut body: Body, error: CheckError, mut detail: alloc.string.String): Unit {
    if !body.detail.is_empty() {
        detail.push_str(body.detail.as_text())
    } else if let CheckPhase.Type = error.phase {
        let maybe_mismatch = body.mismatch
        if let present(mismatch) = maybe_mismatch {
            let at = mismatch.span
            if at.source == error.span.source && at.begin == error.span.begin && at.end == error.span.end {
                super.super.format_type_mismatch(context, mut body, mismatch.expected, mismatch.actual, mut detail)
            }
        }
    } else if error.reason.is(super.super.CheckReason.AmbiguousImport) {
        // Name the used item: the written path's last component.
        let parsed = read context.source.syntax
        let bytes = context.source.bytes.as_slice()
        let end = error.span.end as usize
        if !parsed.nodes.is_empty() && parsed.nodes[0usize].span.source == error.span.source &&
            error.span.begin < error.span.end && end <= bytes.len() {
            var start = error.span.begin as usize
            var at = start
            while at < end {
                if bytes[at] == 46u8 { start = at + 1usize }
                at += 1usize
            }
            if start < end {
                detail.push_str("ambiguous import for '")
                detail.push_str(alloc.string.String.from_utf8_lossy(read bytes[start..end]).as_text())
                detail.push_str("'")
            }
        }
    }
}

internal fn check_body<region r>(read context: Context<region r>, root: NodeId, expected: ValueType,
    required_constant: bool, unsafe_context: bool, asynchronous: bool = false): CheckedDefinition throws CheckError {
    var detail = alloc.string.from_text("")
    try check_body_with_detail(context, root, expected, required_constant, unsafe_context, asynchronous, mut detail)
}

internal fn check_body_with_detail<region r>(read context: Context<region r>, root: NodeId, expected: ValueType,
    required_constant: bool, unsafe_context: bool, asynchronous: bool, mut detail: alloc.string.String): CheckedDefinition throws CheckError {
    var more = List<super.super.ReportedError>()
    try check_body_impl(context, root, expected, required_constant, unsafe_context, asynchronous, mut detail, mut more, false)
}

// Checks a function body as check_body_with_detail does. With `recovering` it goes on past an error in
// one statement of the body block: when statement errors were recorded, several_errors() is thrown and
// every error of the body, each with its own detail, is left in `more` in the order found.
internal fn check_body_reporting<region r>(read context: Context<region r>, root: NodeId, expected: ValueType,
    required_constant: bool, unsafe_context: bool, asynchronous: bool, mut detail: alloc.string.String,
    mut more: List<super.super.ReportedError>, recovering: bool): CheckedDefinition throws CheckError {
    try check_body_impl(context, root, expected, required_constant, unsafe_context, asynchronous, mut detail, mut more, recovering)
}

// Moves every recorded statement error, with its detail, to `more`; the caller throws several_errors()
// in their place. The records are moved whole: the seed compiler tracks an error copied out of a list
// as a view of it, so a recorded error is never itself thrown or copied out.
fn take_recovered(mut body: Body, mut more: List<super.super.ReportedError>): Unit {
    more.append(mut body.recovered)
}

fn check_body_impl<region r>(read context: Context<region r>, root: NodeId, expected: ValueType,
    required_constant: bool, unsafe_context: bool, asynchronous: bool, mut detail: alloc.string.String,
    mut more: List<super.super.ReportedError>, recovering: bool): CheckedDefinition throws CheckError {
    let parsed = read context.source.syntax
    let result_source = if required_constant || context.owner.index >= context.declarations[context.owner.module_index].functions.len() { none }
        else { context.declarations[context.owner.module_index].functions[context.owner.index].result_source }
    let slice_result = if let ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) = expected { true } else { false }
    let byte_result = if let ValueType.ReadByteProduct(_) = expected { true } else { slice_result }
    let cell_result = if let present(source) = result_source {
        if let present((_, cell_access)) = context.types.store.optional_cell_of(context.declarations[context.owner.module_index].functions[context.owner.index].parameters[source]),
            let PointerAccess.Read = cell_access { true }
        else { false }
    } else { false }
    let cell_return_match = if cell_result { cell_result_match(parsed, root) } else { none }
    var first = root
    while node(parsed, first).children.begin != node(parsed, first).children.end {
        first = child(parsed, node(parsed, first), 0u32)
    }
    let begin = first.index as usize
    let count = root.index as usize - begin + 1usize
    var body = Body(List<super.super.ClosureCapture>(), false, begin, List<Fact?>(), IntegerTypes(List<IntegerType>()), List<Literal>(), List<NodeId>(),
        List<(Span, ValueType)>(), List<Specialization>(), none, none,
        cell_return_match, Map<usize, usize>(),
        Map<List<u8>, usize>(), List<usize>(), List<Local>(), List<Shadow>(), List<NodeId>(),
        List<LoopScope>(), none, 0usize, required_constant, unsafe_context, node(parsed, root).kind.is(NodeKind.DefaultValue),
        Map<(u32, usize), NodeId>(), none, Set<usize>(), Map<u32, MutArgument>(), Map<u32, ErasedArgument>(),
        Set<usize>(), Set<usize>(), Set<(bool, usize)>(), Set<usize>(), Set<usize>(), Set<usize>(), Set<u32>(), Set<usize>(), Set<u32>(), none, false, none, asynchronous, false,
        alloc.string.from_text(""), none, recovering, List<super.super.ReportedError>(), none)
    body.expressions.reserve_exact(count)
    for _ in 0usize..count { body.expressions.push(none) }
    var cursor_slot: usize? = none
    if !required_constant, let present(cursor_name) = context.declarations[context.owner.module_index].variadic_cursors.get(context.owner.index) {
        let slot = body.local_count
        body.local_count += 1usize
        cursor_slot = present(slot)
        let _ = body.addressed_locals.insert(slot + 0usize)
        body.bind_local(cursor_name.as_slice().to_vec(), Local(present(ValueType.VaList), Binding.Local(slot), true))
    }
    if !required_constant, let present(cap_entry) = context.declarations[context.owner.module_index].closure_fn_captures.get(context.owner.index) {
        let cap_list = read cap_entry.1
        for ci in 0usize..cap_list.len() {
            let slot = body.local_count
            body.local_count += 1usize
            // A view capture arrives as a place: its uses load and store through it.
            if context.types.store.is_place(cap_list[ci].ty) { let _ = body.addressed_locals.insert(slot + 0usize) }
            body.bind_local(cap_list[ci].name.as_slice().to_vec(),
                Local(present(ValueType.from_data(context.types.store, cap_list[ci].ty)), Binding.Local(slot), cap_list[ci].writable))
        }
    }
    let result = match take capture expression(context, mut body, root, true, expected.is_byte_view(), false, present(expected)) {
        success(result) => result,
        failure(error) => {
            match take core.mem.replace(mut body.product_demand, none) {
                present(request) => { return CheckedDefinition.Product(take request) },
                none => {}
            }
            match take core.mem.replace(mut body.closure_demand, none) {
                present(request) => { return CheckedDefinition.Closure(take request) },
                none => {}
            }
            // After a recorded statement error the failure that ends the body is reported after it
            // when it is of a kind a statement reports on its own; an ownership or unsupported
            // failure may follow from the recorded statement, so it is left out.
            if !body.recovered.is_empty() {
                let independent = match error.phase {
                    CheckPhase.Type | CheckPhase.Name | CheckPhase.Unsafe | CheckPhase.Region => true,
                    _ => false
                }
                if independent {
                    var text = alloc.string.from_text("")
                    export_body_detail(context, mut body, error, mut text)
                    body.recovered.push(super.super.ReportedError(error, take text))
                }
                take_recovered(mut body, mut more)
                throw super.super.several_errors(node(parsed, root).span)
            }
            export_body_detail(context, mut body, error, mut detail)
            throw error
        }
    }
    if !body.recovered.is_empty() {
        take_recovered(mut body, mut more)
        throw super.super.several_errors(node(parsed, root).span)
    }
    let span = node(parsed, root).span
    if let present(ValueType.VaList) = result,
        !required_constant && context.owner.index < context.declarations[context.owner.module_index].functions.len() {
        // The seed reports an escaping cursor at its function, from the `fn` keyword.
        let function = node(parsed, context.declarations[context.owner.module_index].functions[context.owner.index].declaration)
        throw CheckError(CheckPhase.Ownership, super.super.declaration.declaration_syntax.function_keyword_span(context.source.bytes.as_slice(), parsed, function),
            "a variadic cursor cannot escape its invocation")
    }
    if required_constant || match expected {
        ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | ValueType.TrackedSlice(SliceElement.Product(_), SliceBacking.Anonymous) => false,
        ValueType.RegionProduct(_, _) | ValueType.Text(SliceBacking.Parameter(_)) | ValueType.Text(SliceBacking.Static) | ValueType.TrackedSlice(_, _) => true,
        _ => false
    } {
        if let failure(error) = capture require_value_type(context, mut body, result, expected, span) {
            export_body_detail(context, mut body, error, mut detail)
            throw error
        }
    } else if let present(value) = result, !store_unify(context, mut body, value, expected) {
        // Byte and text expectations are tested before the tuple match: the reference compiler cannot lower their nested patterns there.
        let expects_bytes = if let ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) = expected { true } else { false }
        let expects_text = if let ValueType.Text(SliceBacking.Anonymous) | ValueType.Text(SliceBacking.Parameter(_)) = expected { true } else { false }
        let compatible = if expects_bytes {
            value.is_bytes() || (if let ValueType.Store(tid) = value { store_is_bytes(context, tid) } else { false })
        } else if expects_text {
            value.is_text() || (if let ValueType.Store(tid) = value { store_is_text(context, tid) } else { false })
        } else { match (value, expected) {
            (ValueType.Optional(nylon_types.CopyPayload.Product(a)), ValueType.Optional(nylon_types.CopyPayload.ReadProduct(b))) => a.is(b),
            (ValueType.Optional(nylon_types.CopyPayload.ReadProduct(a)), ValueType.Optional(nylon_types.CopyPayload.Product(b))) => a.is(b),
            (ValueType.Optional(nylon_types.CopyPayload.Enumeration(a)), ValueType.Optional(nylon_types.CopyPayload.ReadEnumeration(b))) => a.is(b),
            (ValueType.Optional(nylon_types.CopyPayload.ReadEnumeration(a)), ValueType.Optional(nylon_types.CopyPayload.Enumeration(b))) => a.is(b),
            (ValueType.Product(a), ValueType.ReadProduct(b) | ValueType.ReadByteProduct(b)) => a.module_index == b.module_index && a.index == b.index,
            (ValueType.ReadProduct(a) | ValueType.ReadByteProduct(a) | ValueType.RegionProduct(a, _), ValueType.Product(b)) => a.module_index == b.module_index && a.index == b.index,
            (ValueType.ReadProduct(a), ValueType.ReadByteProduct(b)) => a.is(b),
            (ValueType.ReadByteProduct(a), ValueType.ReadProduct(b)) => a.is(b),
            (_, ValueType.ByteSlicePointer(_)) => value.is_bytes() || value.is_text() || value.slice().is_present() || match value {
                ValueType.Product(_) | ValueType.ReadProduct(_) | ValueType.ReadByteProduct(_) | ValueType.RegionProduct(_, _) | ValueType.MutableBytes(_) | ValueType.Array(_) | ValueType.Optional(_) | ValueType.Store(_) => true,
                _ => false
            },
            _ => false
        } }
        if !compatible {
            if let present(payload) = expected.optional(), store_unify(context, mut body, value, ValueType.from_data(context.types.store, context.types.store.copy_value_type(payload))) {
                throw unsupported_reason(span, CheckReason.UnsupportedOptionalResult)
            }
            if let ValueType.Store(tid) = expected, let present(pay_tid) = context.types.store.optional_payload(tid),
                store_unify(context, mut body, value, store_value_type(context, pay_tid)) {
                throw unsupported_reason(span, CheckReason.UnsupportedOptionalResult)
            }
            let borrowed_static_mismatch = (if let ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) = value { true } else { false }) &&
                (if let ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) = expected { true } else { false })
            if borrowed_static_mismatch {
                if let failure(error) = capture require_value_type(context, mut body, result, expected, span) {
                    export_body_detail(context, mut body, error, mut detail)
                    throw error
                }
            }
            super.super.record_type_mismatch(mut body, expected, value, span)
            let error = CheckError(CheckPhase.Type, span, "function body does not match its declared result type")
            export_body_detail(context, mut body, error, mut detail)
            throw error
        }
    }
    if result.is_present() && cell_result, let present(source) = result_source {
        try require_cell_result_source(parsed, body, root, source)
    }
    let locals = body.local_count
    var integers = take body.integers
    for (span, value) in body.c_varargs.as_slice() {
        let eligible = if let ValueType.DoublePointer(_, _) = value {
            true
        } else if let ValueType.Concrete(_) | ValueType.Integer(_) = value {
            DataType.from_scalar(integers.known(value).or(Scalar.I32)).is_c_vararg()
        } else if let ValueType.Store(tid) = value {
            if context.types.store.is_pointer(tid) { true }
            else if let present(sc) = store_scalar(tid) { DataType.from_scalar(sc).is_c_vararg() }
            else { false }
        } else { false }
        if !eligible { throw CheckError(CheckPhase.Signature, span, "variadic argument has no C-compatible representation") }
    }
    let drafts = take body.expressions
    let literals = take body.literals
    let negations = take body.negations
    var expressions = List<Expression?>()
    var pending_arrays = List<(usize, nylon_types.ScalarArray)>()
    var pending_slices = List<(usize, ValueType)>()
    expressions.reserve_exact(count)
    for draft in take drafts {
        let expression = if let present(fact) = draft {
            let (scalar, product, slice, pointer, enumeration) = match fact.scalar {
                present(ValueType.Product(id)) => {
                    if !context.layouts[id.module_index][id.index].value_eligible &&
                        !context.owns_value(present(ValueType.Product(id))) {
                        (none, none, present(context.types.store.place(Pointee.Product(id), PointerAccess.Mut)), none, none)
                    } else { (none, present(id), none, none, none) }
                },
                present(ValueType.Closure(_)) => (present(Scalar.Unit), none, none, none, none),
                present(ValueType.Array(array)) => {
                    if let present(dt) = context.types.store.find_array_data(array) {
                        (none, none, present(dt), none, none)
                    } else {
                        pending_arrays.push((expressions.len(), array))
                        (none, none, none, none, none)
                    }
                },
                present(ValueType.RegionProduct(id, backing)) => {
                    if let present(dt) = context.types.store.find_region_product(id, backing) {
                        (none, none, present(dt), none, none)
                    } else {
                        pending_slices.push((expressions.len(), ValueType.RegionProduct(id, backing)))
                        (none, none, none, none, none)
                    }
                },
                present(ValueType.ReadProduct(id)) => (none, none, present(context.types.store.place(Pointee.Product(id), PointerAccess.Read)), none, none),
                present(ValueType.MutReceiverResult(id)) => (none, none, present(context.types.store.place(Pointee.Product(id), PointerAccess.Mut)), none, none),
                present(ValueType.ReadByteProduct(id)) => (none, none, present(context.types.store.read_byte_product(id)), none, none),
                present(ValueType.RawBytePointer(id, _)) => (none, none, present(context.types.store.raw_byte_pointer(id)), none, none),
                present(ValueType.Enumeration(id)) => (none, none, none, none, present(id)),
                present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)) | present(ValueType.ByteArray(_)) => {
                    if let present(dt) = context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Static) {
                        (none, none, present(dt), none, none)
                    } else {
                        pending_slices.push((expressions.len(), ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)))
                        (none, none, none, none, none)
                    }
                },
                present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) => {
                    if let present(dt) = context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous) {
                        (none, none, present(dt), none, none)
                    } else {
                        pending_slices.push((expressions.len(), ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)))
                        (none, none, none, none, none)
                    }
                },
                present(ValueType.MutableBytes(backing)) => {
                    if let present(dt) = context.types.store.find_mutable_bytes(backing) {
                        (none, none, present(dt), none, none)
                    } else {
                        pending_slices.push((expressions.len(), ValueType.MutableBytes(backing)))
                        (none, none, none, none, none)
                    }
                },
                present(ValueType.ExclusiveByteDescriptor(id, backing)) => {
                    if let present(dt) = context.types.store.find_exclusive_byte_descriptor(id, backing) {
                        (none, none, present(dt), none, none)
                    } else {
                        pending_slices.push((expressions.len(), ValueType.ExclusiveByteDescriptor(id, backing)))
                        (none, none, none, none, none)
                    }
                },
                present(ValueType.TrackedSlice(element, backing)) => {
                    if let present(dt) = context.types.store.find_tracked_slice(element, backing) {
                        (none, none, present(dt), none, none)
                    } else {
                        pending_slices.push((expressions.len(), ValueType.TrackedSlice(element, backing)))
                        (none, none, none, none, none)
                    }
                },
                present(ValueType.Text(SliceBacking.Temporary(_))) => {
                    if let present(dt) = context.types.store.find_text_data(SliceBacking.Anonymous) {
                        (none, none, present(dt), none, none)
                    } else {
                        pending_slices.push((expressions.len(), ValueType.Text(SliceBacking.Anonymous)))
                        (none, none, none, none, none)
                    }
                },
                present(ValueType.Text(backing)) => {
                    if let present(dt) = context.types.store.find_text_data(backing) {
                        (none, none, present(dt), none, none)
                    } else {
                        pending_slices.push((expressions.len(), ValueType.Text(backing)))
                        (none, none, none, none, none)
                    }
                },
                present(ValueType.DoublePointer(access, inner)) => {
                    let inner_id = context.types.store.thin_pointer(inner).id()
                    let ptr = nylon_types.ThinPointer(access, Pointee.Store(inner_id))
                    if let present(found) = context.types.store.find_thin_pointer(ptr) {
                        (none, none, present(DataType.Store(found)), present(ptr), none)
                    } else {
                        pending_slices.push((expressions.len(), ValueType.DoublePointer(access, inner)))
                        (none, none, none, present(ptr), none)
                    }
                },
                present(ValueType.AtomicPlace(scalar)) => (none, none, present(context.types.store.read_atomic_pointer(scalar)), none, none),
                present(ValueType.AtomicOrdering) => (none, none, present(context.types.store.ordering_data()), none, none),
                present(ValueType.VaList) => (none, none, present(context.types.store.va_list_data()), none, none),
                present(ValueType.Erased(shape) | ValueType.ErasedPointer(_, shape)) => (none, none, present(context.types.store.erased_data(shape)), none, none),
                present(ValueType.Store(tid)) => if let present(sc) = store_scalar(tid) {
                    (present(sc), none, none, none, none)
                } else if let present(tp) = context.types.store.thin_pointer_parts(tid) {
                    (none, none, present(DataType.Store(tid)), present(tp), none)
                } else { (none, none, present(DataType.Store(tid)), none, none) },
                present(ValueType.ScalarView(scalar, mutable)) =>
                    (none, none, present(if mutable { context.types.store.place(Pointee.Scalar(scalar), PointerAccess.Mut) } else { context.types.store.place(Pointee.Scalar(scalar), PointerAccess.Read) }), none, none),
                present(ValueType.ByteSlicePointer(access)) => (none, none, present(context.types.store.byte_slice_pointer(access)), none, none),
                present(ValueType.Outcome(_)) | present(ValueType.Optional(_)) | present(ValueType.Callable(_)) | present(ValueType.ConstantArray(_)) =>
                    (none, none, none, none, none),
                present(value) => (present(integers.known(value).or(Scalar.I32)), none, none, none, none),
                none => (none, none, none, none, none)
            }
            let integer = fact.integer
            let outcome = if let present(value) = fact.scalar { value.outcome() } else { none }
            let optional = if let present(value) = fact.scalar { value.optional() } else { none }
            let callable = if let present(ValueType.Callable(id)) = fact.scalar { present(id) } else { none }
            present(Expression(scalar, fact.binding, integer, product, slice, pointer, enumeration, outcome, optional, callable))
        } else { none }
        expressions.push(expression)
    }
    for id in take negations {
        let present(fact) = expressions[id.index as usize - begin] else { panic("missing checked negation") }
        let present(scalar) = fact.scalar else { panic("missing checked negation type") }
        if !scalar.is_signed() && !scalar.is_float() {
            throw CheckError(CheckPhase.Type, node(parsed, id).span, "operator is not available for this scalar type")
        }
    }
    for literal in take literals {
        let index = literal.id.index as usize - begin
        let expression = expressions[index]
        let present(fact) = expression else { panic("missing checked literal") }
        let present(scalar) = fact.scalar else { panic("missing checked literal type") }
        let width = scalar.integer_width()
        let magnitude = literal.magnitude
        let negative = literal.id.index != literal.operand.index
        let limit = if scalar.is_signed() {
            let minimum_magnitude = 1u128 << (width - 1u32)
            if negative { minimum_magnitude } else { minimum_magnitude - 1u128 }
        } else if negative { 0u128 }
        else { scalar.integer_mask() }
        if magnitude > limit {
            let message = match scalar {
                Scalar.I8 => "integer literal is outside the i8 range",
                Scalar.I16 => "integer literal is outside the i16 range",
                Scalar.I32 => "integer literal is outside the i32 range",
                Scalar.I64 => "integer literal is outside the i64 range",
                Scalar.I128 => "integer literal is outside the i128 range",
                Scalar.Isize => "integer literal is outside the isize range",
                Scalar.U8 => "integer literal is outside the u8 range",
                Scalar.U16 => "integer literal is outside the u16 range",
                Scalar.U32 => "integer literal is outside the u32 range",
                Scalar.U64 => "integer literal is outside the u64 range",
                Scalar.U128 => "integer literal is outside the u128 range",
                Scalar.Usize => "integer literal is outside the usize range",
                _ => panic("literal inferred as a non-integer")
            }
            throw CheckError(if body.required_constant { CheckPhase.Constant } else { CheckPhase.Type }, node(parsed, literal.operand).span, message)
        }
        let bits = if negative && magnitude != 0u128 { scalar.integer_mask() - magnitude + 1u128 } else { magnitude }
        expressions[index] = present(Expression(present(scalar), fact.binding, present(bits), none, none, none, none, none, none, none))
    }
    CheckedDefinition.Body(BodyFacts(take body.captures, begin, take expressions, take body.mutable_arguments, take body.erasures, take body.addressed_locals, take body.addressed_parameters,
        take body.taken_places, take pending_arrays, take pending_slices, cursor_slot),
        locals, take body.specializations)
}

fn is_builtin_for_shape<region r>(read context: Context<region r>, product: nylon_types.ProductId): bool {
    let header = read context.declarations[product.module_index].products[product.index]
    let origin = if let present(app) = header.application.as_view() { app.origin } else { product }
    let shape = read context.declarations[origin.module_index].products[origin.index].name
    let n = shape.as_slice()
    n == b"List" || n == b"Map" || n == b"Set" || n == b"Chars" || n == b"Split" ||
        n == b"SplitAsciiWhitespace" || n == b"Lines" || n == b"SplitPaths" ||
        (n == b"Iter" && header.application.is_none())
}

// The Iterator.next witness of a product with no built-in loop shape (List, Map, Set and the text
// and path iterators keep theirs). Materializes generic Iterator.next on demand.
fn iterator_witness_or_demand<region r>(read context: Context<region r>, mut body: Body,
    product: nylon_types.ProductId, span: Span): (FunctionId, DataType)? throws CheckError {
    if is_builtin_for_shape(context, product) { return none }
    let mut_self = context.types.store.place(Pointee.Product(product), PointerAccess.Mut)
    if let present(core) = context.libraries.get(b"core".to_vec()),
        let present(iter) = declared_module(context.sources, *core, b"iter".to_vec()),
        let present(nominal) = context.declarations[iter.index].type_names.get(b"Iterator".to_vec()),
        let NominalType.Interface(contract) = *nominal {
        let table = read context.declarations[contract.module_index].interfaces
        if let success(witness) = capture table.read_instance(contract.index, product, span),
            let present(next) = table.witness_method(witness, b"next".to_vec()) {
            let method = read context.declarations[next.module_index].functions[next.index]
            if method.parameters.len() == 1usize &&
                (method.parameters[0usize].is(mut_self) ||
                    (if let present(mp) = context.types.store.mut_product_place(method.parameters[0usize]) { mp.is(product) } else { false })) &&
                method.error.is_none() && !method.unsafe_call,
                let present(payload) = context.types.store.optional_payload_of(method.result) {
                return present((next, context.types.store.copy_value_type(payload)))
            }
        }
    }
    if let present(decl) = context.declarations[product.module_index].inherent_methods.get((0u8, product.index, b"next".to_vec())),
        let present(fi) = context.declarations[decl.module_index].definition_ids[decl.index] {
        let next = FunctionId(decl.module_index, fi)
        let method = read context.declarations[next.module_index].functions[next.index]
        if method.parameters.len() == 1usize &&
            (method.parameters[0usize].is(mut_self) ||
                (if let present(mp) = context.types.store.mut_product_place(method.parameters[0usize]) { mp.is(product) } else { false })) &&
            method.error.is_none() && !method.unsafe_call,
            let present(payload) = context.types.store.optional_payload_of(method.result) {
            return present((next, context.types.store.copy_value_type(payload)))
        }
    }
    if has_generic_extension_member(context.types.store, context.sources, context.declarations,
        context.package_mounts, context.libraries, product, b"next".to_vec(), false) {
        body.product_demand = present(ProductDemand.GenericMethod(product, b"next".to_vec(), span))
        throw unsupported_reason(span, CheckReason.UnsupportedIteratorShape)
    }
    none
}

fn iterable_witness_or_demand<region r>(read context: Context<region r>, mut body: Body,
    product: nylon_types.ProductId, take make_name: List<u8>, span: Span): (FunctionId, FunctionId, DataType)? throws CheckError {
    if is_builtin_for_shape(context, product) { return none }
    let taking = make_name.as_slice() == b"into_iter"
    var make_fn: FunctionId? = none
    if let present(decl) = context.declarations[product.module_index].inherent_methods.get((0u8, product.index, make_name.as_slice().to_vec())),
        let present(fi) = context.declarations[decl.module_index].definition_ids[decl.index] {
        make_fn = present(FunctionId(decl.module_index, fi))
    }
    if make_fn.is_none() {
        let w0 = try context.declarations[context.owner.module_index].interfaces.safe_instance_method(
            product, make_name.as_slice().to_vec(), span, taking)
        if let present(interfaces.InstanceMethod.Concrete(fn_id)) = w0 {
            make_fn = present(fn_id)
        } else if product.module_index != context.owner.module_index {
            let w1 = try context.declarations[product.module_index].interfaces.safe_instance_method(
                product, make_name.as_slice().to_vec(), span, taking)
            if let present(interfaces.InstanceMethod.Concrete(fn_id)) = w1 {
                make_fn = present(fn_id)
            }
        }
        if make_fn.is_none() {
            for mod_i in 0usize..context.declarations.len() {
                if mod_i == context.owner.module_index || mod_i == product.module_index { continue }
                let wm = try context.declarations[mod_i].interfaces.safe_instance_method(
                    product, make_name.as_slice().to_vec(), span, taking)
                if let present(interfaces.InstanceMethod.Concrete(fn_id)) = wm {
                    make_fn = present(fn_id)
                    break
                }
            }
        }
    }
    if make_fn.is_none() {
        if has_generic_extension_member(context.types.store, context.sources, context.declarations,
            context.package_mounts, context.libraries, product, make_name.as_slice().to_vec(), taking) {
            body.product_demand = present(ProductDemand.GenericMethod(product, take make_name, span))
            throw unsupported_reason(span, CheckReason.UnsupportedIteratorShape)
        }
        return none
    }
    let present(maker) = make_fn else { return none }
    let make_method = read context.declarations[maker.module_index].functions[maker.index]
    if make_method.parameters.len() != 1usize || make_method.error.is_present() || make_method.unsafe_call {
        return none
    }
    let iter_product = if let present(p) = context.types.store.product_of(make_method.result) { present(p) }
        else if let present((p, _)) = context.types.store.region_product_of(make_method.result) { present(p) }
        else if let DataType.Store(tid) = make_method.result { store_product_id(context, tid) }
        else { none }
    let present(iter_prod) = iter_product else { return none }
    let present((next_fn, payload)) = try iterator_witness_or_demand(context, mut body, iter_prod, span) else { return none }
    present((maker, next_fn, payload))
}

// `read x` / `mut x` written directly as a comparison operand.
fn view_operand(read parsed: Parsed, read bytes: [u8], id: NodeId): bool {
    var current = node(parsed, id)
    while current.kind.is(NodeKind.Group) && current.children.end - current.children.begin == 1u32 {
        current = node(parsed, child(parsed, current, 0u32))
    }
    if !current.kind.is(NodeKind.Unary) { return false }
    let present(operation) = current.operation else { return false }
    let span = parsed.tokens[operation as usize].span
    let word = read bytes[span.begin as usize..span.end as usize]
    word == b"read" || word == b"mut"
}

fn is_list<region r>(read context: Context<region r>, value: ValueType): bool {
    let product = match value {
        ValueType.Product(p) | ValueType.ReadProduct(p) => present(p),
        ValueType.Store(tid) => store_product_id(context, tid),
        _ => none
    }
    let present(id) = product else { return false }
    let header = read context.declarations[id.module_index].products[id.index]
    let present(app) = header.application.as_view() else { return false }
    context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"List"
}

// Whether the product implements core.cmp.PartialEq (equality) or PartialOrd (ordering).
fn comparison_declared<region r>(read context: Context<region r>, product: nylon_types.ProductId, equality: bool, span: Span): bool {
    let interface_name = if equality { b"PartialEq".to_vec() } else { b"PartialOrd".to_vec() }
    let method = if equality { b"eq".to_vec() } else { b"lt".to_vec() }
    if let present(core_root) = context.libraries.get(b"core".to_vec()),
        let present(cmp) = declared_module(context.sources, *core_root, b"cmp".to_vec()),
        let present(nominal) = context.declarations[cmp.index].type_names.get(interface_name),
        let NominalType.Interface(contract) = *nominal {
        return (capture context.declarations[contract.module_index].interfaces.select(contract.index,
            interfaces.Target.Product(product), List<Pointee>(), method, span)).is_success()
    }
    for m_idx in 0usize..context.declarations.len() {
        if let present(nominal) = context.declarations[m_idx].type_names.get(interface_name),
            let NominalType.Interface(contract) = *nominal,
            (capture context.declarations[contract.module_index].interfaces.select(contract.index,
                interfaces.Target.Product(product), List<Pointee>(), method, span)).is_success() {
            return true
        }
    }
    false
}

fn ordering_witness<region r>(read context: Context<region r>, product: nylon_types.ProductId, method: List<u8>, span: Span): FunctionId? {
    var candidate: FunctionId? = none
    if let present(core_root) = context.libraries.get(b"core".to_vec()),
        let present(cmp) = declared_module(context.sources, *core_root, b"cmp".to_vec()),
        let present(nominal) = context.declarations[cmp.index].type_names.get(b"PartialOrd".to_vec()),
        let NominalType.Interface(contract) = *nominal {
        if let success(t) = capture context.declarations[contract.module_index].interfaces.select(contract.index,
            interfaces.Target.Product(product), List<Pointee>(), method.as_slice().to_vec(), span) {
            candidate = present(t)
        } else if let success(t) = capture context.declarations[contract.module_index].interfaces.select(contract.index,
            interfaces.Target.Product(product), alloc.vec.from_array([Pointee.Product(product)]), method.as_slice().to_vec(), span) {
            candidate = present(t)
        }
    }
    if candidate.is_none(),
        let present(decl) = context.declarations[product.module_index].inherent_methods.get((0u8, product.index, method.as_slice().to_vec())),
        let present(idx) = context.declarations[decl.module_index].definition_ids[decl.index] {
        candidate = present(FunctionId(decl.module_index, idx))
    }
    let present(target) = candidate else { return none }
    let function = read context.declarations[target.module_index].functions[target.index]
    if function.parameters.len() != 2usize || function.error.is_present() || function.unsafe_call { return none }
    present(target)
}
