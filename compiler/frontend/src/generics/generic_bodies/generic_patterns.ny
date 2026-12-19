import alloc.hash_map.{ Map }
import alloc.vec.{ List }
import nylon_foundation.{ Diagnostics, Span }
import nylon_syntax.{ Kind, NodeId, NodeKind, SyntaxNode }
import nylon_types.{ Pointee, PointerAccess, Scalar }
import super.super.super.checking.patterns.variant_matching.{ optional_pattern }
import super.super.super.{ CheckError, CheckPhase, CheckReason, Context, GenericMoves, GenericPayload, GenericSignature, GenericType, ValueType, child, integer, name, node, scalar_type, unsupported_reason }
import super.super.super.resolution.intrinsics.{ operator_span }
import super.super.specialization.substitution.{ concrete_generic_type }
import super.super.super.checking.places.{ optional_cell_access, optional_cell_read, ungroup, validate_cell_access }
import super.super.super.checking.body_checking.{ expression }
import super.super.super.checking.store_support.{ scalar_to_store }
import super.bare_calls.{ bind_generic_pattern }
import super.body_helpers.{ require_generic_type }
import super.generic_values.{ check_generic_value, generic_payload }
import super.signatures.{ gt_is_never, gt_optional, gt_product, gt_scalar }

pub parent fn generic_cell_deref<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, read moved: GenericMoves, id: NodeId,
    unsafe_context: bool): (usize, usize)? throws CheckError {
    let parsed = read context.source.syntax
    let present((base, arguments)) = try optional_cell_access(context.source, id) else { return none }
    let spelling = try name(context.source.bytes.as_slice(), parsed, base)
    if moved.find_local(spelling.as_slice()).is_present() { return none }
    let present(index) = parameters.get(spelling) else { return none }
    let GenericType.RefCellParameter(_, slot) = signature.parameters[*index] else { return none }
    try validate_cell_access(node(parsed, id).span, arguments, unsafe_context)
    present((*index, slot))
}

pub parent fn check_generic_present<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode,
    tail: bool): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let operand = child(parsed, item, 0u32)
    if tail, let present(payload) = gt_optional(context.types.store, signature.result) {
        let concrete = context.types.store.copy_value_type(payload)
        let present(effect) = context.types.store.effect_payload(concrete) else { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericPatternPayload) }
        let required = try generic_payload(context.types.store, effect, item.span)
        let scalar = gt_scalar(required)
        let taking = context.owns_value(present(ValueType.from_data(context.types.store, concrete)))
        let value = try check_generic_value(context, signature, parameters, mut moved, operand, false, taking, scalar)
        if gt_is_never(value) { return value }
        try require_generic_type(context.types.store, value, required, node(parsed, operand).span)
        return signature.result
    }
    if tail, let GenericType.Store(rtid) = signature.result, let present(slot) = context.types.store.optional_generic_param_slot(rtid) {
        let required = GenericType.Store(context.types.store.find_generic_param(slot).or_panic())
        let value = try check_generic_value(context, signature, parameters, mut moved, operand, false,
            signature.bounds[slot].copyable)
        if gt_is_never(value) { return value }
        try require_generic_type(context.types.store, value, required, node(parsed, operand).span)
        return signature.result
    }
    let value = try check_generic_value(context, signature, parameters, mut moved, operand, false, false)
    if gt_is_never(value) { return value }
    let present(concrete) = concrete_generic_type(context.types.store, value) else { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericPatternPayload) }
    let present(payload) = context.types.store.copy_payload(concrete) else { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericPatternPayload) }
    if context.owns_value(present(ValueType.from_data(context.types.store, concrete))) { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericPatternPayload) }
    GenericType.Store(context.types.store.find_optional_data(payload).or_panic().id())
}

fn check_generic_scalar_match<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode,
    tail: bool, expected: Scalar?, scalar: Scalar): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let before = moved.slots.as_slice().to_vec()
    var joined = before.as_slice().to_vec()
    var result = GenericType.Store(nylon_types.store.records.TypeId.never())
    var exhaustive = false
    var absent: Span? = none
    var true_arm = false
    var false_arm = false
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm = node(parsed, parsed.children[position as usize])
        if arm.children.end - arm.children.begin != 2u32 { throw unsupported_reason(arm.span, CheckReason.UnsupportedGenericPattern) }
        if exhaustive { throw CheckError(CheckPhase.Type, arm.span, "unreachable match arm") }
        let pattern = node(parsed, child(parsed, arm, 0u32))
        moved.slots = before.as_slice().to_vec()
        let mark = moved.locals.len()
        if pattern.kind.is(NodeKind.PatternWildcard) || pattern.kind.is(NodeKind.Name) {
            exhaustive = true
            if pattern.kind.is(NodeKind.Name) {
                try bind_generic_pattern(context, mut moved, child(parsed, arm, 0u32), GenericType.Store(scalar_to_store(scalar)))
            }
        } else {
            if let present(value) = try check_generic_literal_pattern(context.source, pattern, scalar) {
                if (value && true_arm) || (!value && false_arm) {
                    throw CheckError(CheckPhase.Type, arm.span, "unreachable match arm")
                }
                if value { true_arm = true } else { false_arm = true }
                exhaustive = true_arm && false_arm
            }
        }
        let branch = child(parsed, arm, 1u32)
        let branch_node = node(parsed, branch)
        let actual = if branch_node.kind.is(NodeKind.None) {
            absent = present(branch_node.span)
            GenericType.Store(nylon_types.store.records.TypeId.never())
        } else { try check_generic_value(context, signature, parameters, mut moved, branch, tail, false, expected) }
        try moved.require_live_view(actual, signature.parameters.len() + mark, branch_node.span)
        moved.restore(mark)
        if !branch_node.kind.is(NodeKind.None) {
            if gt_is_never(actual) { continue }
            if gt_is_never(result) { result = actual }
            else if let GenericType.BorrowedProduct(product, left) = result,
                let GenericType.BorrowedProduct(other, right) = actual, product.is(other) {
                result = moved.join_borrow(product, left, right)
            } else { try require_generic_type(context.types.store, actual, result, branch_node.span) }
        }
        for index in 0usize..joined.len() { joined[index] = joined[index] || moved.slots[index] }
    }
    if !exhaustive { throw CheckError(CheckPhase.Type, item.span, "non-exhaustive match") }
    if let present(span) = absent {
        if gt_optional(context.types.store, result).is_present() {}
        else if tail && gt_is_never(result) && gt_optional(context.types.store, signature.result).is_present() {
            result = signature.result
        } else { throw CheckError(CheckPhase.Type, span, "none requires an optional result type") }
    }
    moved.slots = take joined
    result
}

fn check_generic_literal_pattern(read source: super.super.super.SourceFile, pattern: SyntaxNode,
    scalar: Scalar): bool? throws CheckError {
    let span = pattern.span
    if !pattern.kind.is(NodeKind.PatternLiteral) { throw unsupported_reason(span, CheckReason.UnsupportedGenericPattern) }
    let bytes = source.bytes.as_slice()
    let spelling = read bytes[span.begin as usize..span.end as usize]
    let token = source.syntax.tokens[pattern.tokens.begin as usize]
    if scalar.is(Scalar.Bool) && (spelling == b"true" || spelling == b"false") {
        return present(spelling == b"true")
    }
    if (scalar.is(Scalar.U8) && token.kind.is(Kind.Byte)) || (scalar.is(Scalar.Char) && token.kind.is(Kind.Character)) {
        var diagnostics = Diagnostics()
        if nylon_syntax.character_value(spelling, scalar.is(Scalar.U8), span, mut diagnostics).is_none() {
            let issue = diagnostics.issues[0usize]
            throw CheckError(CheckPhase.Lex, issue.span, issue.message)
        }
        return none
    }
    let negative = spelling.len() > 0usize && spelling[0usize] == b'-'
    let offset = if negative { 1usize } else { 0usize }
    if scalar.integer_width() == 0u32 || (negative && !scalar.is_signed()) ||
        pattern.tokens.begin + offset as u32 >= pattern.tokens.end ||
        !source.syntax.tokens[pattern.tokens.begin as usize + offset].kind.is(Kind.Integer) {
        throw CheckError(CheckPhase.Type, span, "literal pattern does not match its scrutinee type")
    }
    let (suffix, magnitude) = try integer(read spelling[offset..], span)
    if let present(actual) = suffix, !actual.is(scalar) {
        throw CheckError(CheckPhase.Type, span, "literal pattern does not match its scrutinee type")
    }
    let width = scalar.integer_width() - (scalar.is_signed() as u32)
    if width < 128u32 {
        let limit = 1u128 << width
        if magnitude > limit || (!negative && magnitude == limit) {
            throw CheckError(CheckPhase.Type, span, "integer literal is outside its type's range")
        }
    }
    none
}

pub parent fn check_generic_match<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode,
    tail: bool, expected: Scalar?): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let source = child(parsed, item, 0u32)
    var borrowed_root: usize? = none
    var read_outcome: GenericType? = none
    let expression = node(parsed, ungroup(parsed, source))
    let ordinary_tagged = if item.operation.is_none(), expression.kind.is(NodeKind.Name) {
        let spelling = try name(bytes, parsed, expression)
        if let present(binding_index) = moved.find_local(spelling.as_slice()) {
            let value = moved.locals[binding_index].value
            try moved.require_live_view(value, moved.slots.len(), expression.span)
            if (if let GenericType.Outcome(_, _) | GenericType.CapturedOutcome(_, _) = value { true } else if let GenericType.Store(vtid) = value { context.types.store.optional_generic_param_slot(vtid).is_present() } else { false }) ||
                gt_optional(context.types.store, value).is_present() {
                present(value)
            } else { none }
        } else if let present(parameter) = parameters.get(spelling) {
            let slot = *parameter
            if moved.slots[slot] { throw CheckError(CheckPhase.Ownership, expression.span, "generic binding has already been moved", CheckReason.MovedBinding) }
            let value = signature.parameters[slot]
            if (if let GenericType.Outcome(_, _) | GenericType.CapturedOutcome(_, _) = value { true } else if let GenericType.Store(vtid) = value { context.types.store.optional_generic_param_slot(vtid).is_present() } else { false }) ||
                gt_optional(context.types.store, value).is_present() {
                present(value)
            } else { none }
        } else { none }
    } else { none }
    if item.operation.is_none() && expression.kind.is(NodeKind.Unary) {
        let access = try operator_span(parsed, expression)
        if read bytes[access.begin as usize..access.end as usize] == b"read" {
            let place = node(parsed, ungroup(parsed, child(parsed, expression, 0u32)))
            if place.kind.is(NodeKind.Name) {
                let spelling = try name(bytes, parsed, place)
                if let present(index) = moved.find_local(spelling.as_slice()) {
                    let value = moved.locals[index].value
                    if let GenericType.Outcome(_, _) | GenericType.CapturedOutcome(_, _) = value {
                        let root = signature.parameters.len() + index
                        if moved.slots[root] {
                            throw CheckError(CheckPhase.Ownership, place.span, "generic binding has already been moved", CheckReason.MovedBinding)
                        }
                        borrowed_root = present(root)
                        read_outcome = present(value)
                    }
                }
            }
        }
    }
    let outcome = if let present(token) = item.operation {
        let access = parsed.tokens[token as usize].span
        if read bytes[access.begin as usize..access.end as usize] != b"take" { throw unsupported_reason(access, CheckReason.UnsupportedGenericPattern) }
        let value = try check_generic_value(context, signature, parameters, mut moved, source, false, true)
        if let GenericType.DeferredResult(_) = value {
            let before = moved.slots.as_slice().to_vec()
            var joined = before.as_slice().to_vec()
            var arm_result = GenericType.Store(scalar_to_store(Scalar.Never))
            for position in (item.children.begin + 1u32)..item.children.end {
                let arm = node(parsed, parsed.children[position as usize])
                let pattern = node(parsed, child(parsed, arm, 0u32))
                let body_id = child(parsed, arm, (arm.children.end - arm.children.begin) - 1u32)
                moved.slots = before.as_slice().to_vec()
                let scope = moved.locals.len()
                // Bind single payload identifier for enum variant patterns like `Poll.Ready(value)`.
                if pattern.kind.is(NodeKind.Call) && pattern.children.end - pattern.children.begin == 2u32 {
                    let pargs = node(parsed, child(parsed, pattern, 1u32))
                    if pargs.children.end - pargs.children.begin == 1u32 {
                        let p0 = node(parsed, child(parsed, pargs, 0u32))
                        if p0.kind.is(NodeKind.Name) {
                            let bname = try name(bytes, parsed, p0)
                            if bname.as_slice() != b"_" {
                                let payload_ty = match signature.result {
                                    GenericType.Store(tid) => GenericType.Store(tid),
                                    GenericType.TupleResult(tid) => {
                                        let tnode = node(parsed, tid)
                                        if tnode.children.end > tnode.children.begin,
                                            let success(sc) = capture scalar_type(bytes, node(parsed, child(parsed, tnode, 0u32))) {
                                            GenericType.Store(scalar_to_store(sc))
                                        } else { GenericType.Store(scalar_to_store(Scalar.I32)) }
                                    },
                                    _ => signature.result
                                }
                                moved.bind(take bname, payload_ty)
                            }
                        }
                    }
                }
                let ty = try check_generic_value(context, signature, parameters, mut moved, body_id, tail, false, expected)
                moved.restore(scope)
                for idx in 0usize..joined.len() { joined[idx] = joined[idx] || moved.slots[idx] }
                if let present(Scalar.Never) = gt_scalar(arm_result) { arm_result = ty }
            }
            moved.slots = take joined
            return arm_result
        }
        if let GenericType.Outcome(_, _) | GenericType.CapturedOutcome(_, _) = value {}
        else { throw unsupported_reason(node(parsed, source).span, CheckReason.UnsupportedGenericPattern) }
        value
    } else if let present(value) = read_outcome { value }
    else if let present(value) = ordinary_tagged { value }
    else {
        if let present((operand, unsafe_context, discarded)) = try optional_cell_read(context.source, source, moved.unsafe_context),
            let present((parameter, slot)) = try generic_cell_deref(context, signature, parameters, moved, operand, unsafe_context) {
            if discarded { throw CheckError(CheckPhase.Type, node(parsed, source).span, "optional patterns require an optional scrutinee") }
            GenericType.OptionalRefCell(slot, parameter)
        } else {
            let value = try check_generic_value(context, signature, parameters, mut moved, source, false, false)
            if let present(scalar) = gt_scalar(value) {
                if scalar.is(Scalar.Never) { return value }
                if scalar.integer_width() != 0u32 || scalar.is(Scalar.Bool) || scalar.is(Scalar.Char) {
                    return try check_generic_scalar_match(context, signature, parameters, mut moved, item, tail, expected, scalar)
                }
            }
            if (if let GenericType.Store(vtid) = value { context.types.store.optional_generic_param_slot(vtid).is_present() } else { false }) ||
                gt_optional(context.types.store, value).is_present() ||
                (if let GenericType.Outcome(_, _) | GenericType.CapturedOutcome(_, _) = value { true } else { false }) {
                value
            } else { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericPattern) }
        }
    }
    let before = moved.slots.as_slice().to_vec()
    var joined = before.as_slice().to_vec()
    var succeeded = false
    var failed = false
    var result = GenericType.Store(nylon_types.store.records.TypeId.never())
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm = node(parsed, parsed.children[position as usize])
        let pattern = node(parsed, child(parsed, arm, 0u32))
        let arity = pattern.children.end - pattern.children.begin
        if arm.children.end - arm.children.begin != 2u32 || !pattern.kind.is(NodeKind.PatternVariant) ||
            arity == 0u32 { throw unsupported_reason(pattern.span, CheckReason.UnsupportedGenericPattern) }
        let tag = node(parsed, child(parsed, pattern, 0u32)).span
        let spelling = read bytes[tag.begin as usize..tag.end as usize]
        let alternate = if (if let GenericType.OptionalRefCell(_, _) = outcome { true } else if let GenericType.Store(otid) = outcome { context.types.store.optional_generic_param_slot(otid).is_present() } else { false }) ||
            gt_optional(context.types.store, outcome).is_present() {
            try optional_pattern(spelling, arity, pattern.span)
        } else {
            if arity != 2u32 || (spelling != b"success" && spelling != b"failure") { throw unsupported_reason(pattern.span, CheckReason.UnsupportedGenericPattern) }
            spelling == b"failure"
        }
        if (alternate && failed) || (!alternate && succeeded) {
            throw CheckError(CheckPhase.Type, arm.span, "unreachable match arm")
        }
        if alternate { failed = true } else { succeeded = true }
        moved.slots = before.as_slice().to_vec()
        let mark = moved.locals.len()
        if arity == 2u32 {
            let binding_id = child(parsed, pattern, 1u32)
            let binding = node(parsed, binding_id)
            if !binding.kind.is(NodeKind.PatternWildcard) {
                let ty = if let present(payload) = gt_optional(context.types.store, outcome) {
                    let present(effect) = context.types.store.effect_payload(context.types.store.copy_value_type(payload)) else { throw unsupported_reason(binding.span, CheckReason.UnsupportedGenericPatternPayload) }
                    try generic_payload(context.types.store, effect, binding.span)
                } else {
                    match outcome {
                        GenericType.OptionalRefCell(slot, source) => GenericType.ReadRefCell(slot, source),
                        GenericType.Store(otid) => {
                            let present(slot) = context.types.store.optional_generic_param_slot(otid) else {
                                panic("checked match input is not tagged")
                            }
                            GenericType.Store(context.types.store.find_generic_param(slot).or_panic())
                        },
                        GenericType.Outcome(slot, err) =>
                            if alternate { try generic_payload(context.types.store, err, binding.span) } else { GenericType.Store(context.types.store.find_generic_param(slot).or_panic()) },
                        GenericType.CapturedOutcome(ok, err) => match if alternate { err } else { ok } {
                            GenericPayload.Parameter(slot) => GenericType.Store(context.types.store.find_generic_param(slot).or_panic()),
                            GenericPayload.Concrete(payload) => try generic_payload(context.types.store, payload, binding.span)
                        },
                        _ => { panic("checked match input is not tagged") }
                    }
                }
                let payload = if let present(root) = borrowed_root {
                    if let present(product) = gt_product(context.types.store, ty) {
                        let origin = moved.borrow_origin(root)
                        GenericType.BorrowedProduct(product, origin)
                    } else if gt_scalar(ty).is_present() { ty }
                    else { throw unsupported_reason(binding.span, CheckReason.UnsupportedGenericPatternPayload) }
                } else if ordinary_tagged.is_present() {
                    if let present(product) = gt_product(context.types.store, ty) {
                        if context.declarations[product.module_index].products[product.index].copyable { ty }
                        else { GenericType.Store(context.types.store.place(Pointee.Product(product), PointerAccess.Read).id()) }
                    } else { ty }
                } else { ty }
                try bind_generic_pattern(context, mut moved, binding_id, payload)
            }
        }
        let branch = child(parsed, arm, 1u32)
        let actual = try check_generic_value(context, signature, parameters, mut moved, branch, tail, false, expected)
        try moved.require_live_view(actual, signature.parameters.len() + mark, node(parsed, branch).span)
        moved.restore(mark)
        if gt_is_never(actual) { continue }
        if gt_is_never(result) { result = actual }
        else if let GenericType.BorrowedProduct(product, left) = result,
            let GenericType.BorrowedProduct(other, right) = actual, product.is(other) {
            result = moved.join_borrow(product, left, right)
        } else { try require_generic_type(context.types.store, actual, result, node(parsed, branch).span) }
        for index in 0usize..joined.len() { joined[index] = joined[index] || moved.slots[index] }
    }
    if !succeeded || !failed { throw CheckError(CheckPhase.Type, item.span, "non-exhaustive match") }
    moved.slots = take joined
    result
}
