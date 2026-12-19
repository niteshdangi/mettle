import alloc.hash_map.{ Map }
import alloc.vec.{ List }
import nylon_foundation.{ Span }
import nylon_syntax.{ Kind, NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, EffectPayload, Pointee, PointerAccess, ProductId, Scalar, ScalarArray, SliceBacking, SliceElement }
import super.super.super.{ CheckError, CheckPhase, CheckReason, ConstantType, Context, GenericArgument, GenericCapture, GenericMoves, GenericPayload, GenericSignature, GenericType, child, integer, merge_generic_slots, name, node, owned_product_value, ProductDemand, scalar_type, unsupported_reason }
import super.super.super.declaration.declaration_syntax.{ const_array_count, enumeration, generic_parameter }
import super.super.super.resolution.name_lookup.{ constant_target, function_target, inside_module }
import super.super.super.resolution.intrinsics.{ macro_reference_scope, operator_span }
import super.super.obligations.{ dependent_product_instance }
import super.super.specialization.substitution.{ concrete_generic_type, generic_tuple_component }
import super.super.super.checking.places.{ ungroup }
import super.super.super.checking.body_checking.{ expression }
import super.super.super.checking.store_support.{ scalar_to_store, store_enum_id, store_product_id, store_scalar }
import super.body_helpers.{ check_effect_target, dependent_product_parts, require_generic_type, same_generic_type }
import super.generic_calls.{ check_generic_call }
import super.generic_patterns.{ check_generic_match, check_generic_present }
import super.generic_projection.{ generic_place_root }
import super.generic_statements.{ check_generic_assignment, check_generic_binary, check_generic_binding, check_generic_block, check_generic_condition, check_generic_conditions, check_generic_field, check_generic_for, check_generic_if, check_generic_index, check_generic_while }
import super.signatures.{ gt_any_product, gt_enum, gt_is_bytes, gt_is_never, gt_is_text, gt_mut_product, gt_mut_scalar, gt_optional, gt_product, gt_read_product, gt_scalar }

fn generic_array_element_taking<region r>(read context: Context<region r>, read signature: GenericSignature, value: GenericType): bool {
    if let GenericType.Store(tid) = value {
        if let present(slot) = context.types.store.generic_param_slot(tid) { return !signature.bounds[slot].copyable }
        if let present(product) = gt_product(context.types.store, value) {
            return !context.declarations[product.module_index].products[product.index].copyable
        }
    }
    false
}

internal fn check_generic_value<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, id: NodeId,
    tail: bool, taking: bool, expected: Scalar? = none, projecting: bool = false,
    capturing: Span? = none): GenericType throws CheckError {
    let source = context.source
    let bytes = source.bytes.as_slice()
    let parsed = read source.syntax
    let item = node(parsed, id)
    match item.kind {
        NodeKind.Block => try check_generic_block(context, signature, parameters, mut moved, item, tail, expected),
        NodeKind.Binding => try check_generic_binding(context, signature, parameters, mut moved, item),
        NodeKind.Capture | NodeKind.Try => try check_generic_effect_expression(context, signature, parameters, mut moved, item),
        NodeKind.Unsafe => {
            let outer = moved.unsafe_context
            moved.unsafe_context = true
            let actual = try check_generic_value(context, signature, parameters, mut moved,
                child(parsed, item, 0u32), tail, taking, expected, projecting)
            moved.unsafe_context = outer
            actual
        },
        NodeKind.Group => try check_generic_value(context, signature, parameters, mut moved,
            child(parsed, item, 0u32), tail, taking, expected, projecting),
        NodeKind.Conditions => try check_generic_conditions(context, signature, parameters, mut moved, item),
        NodeKind.Condition => try check_generic_condition(context, signature, parameters, mut moved, item),
        NodeKind.While | NodeKind.Loop => try check_generic_while(context, signature, parameters, mut moved, item),
        NodeKind.For => try check_generic_for(context, signature, parameters, mut moved, item),
        NodeKind.Break | NodeKind.Continue => {
            if item.children.begin != item.children.end { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericControlFlow) }
            try moved.loop_transfer(item.kind.is(NodeKind.Break), item.span)
            GenericType.Store(nylon_types.store.records.TypeId.never())
        },
        NodeKind.Boolean => GenericType.Store(nylon_types.store.records.TypeId.bool()),
        NodeKind.Byte => GenericType.Store(nylon_types.store.records.TypeId.u8()),
        NodeKind.Unit => GenericType.Store(nylon_types.store.records.TypeId.unit()),
        NodeKind.Text => {
            if parsed.tokens[item.tokens.begin as usize].kind.is(Kind.PrefixedText) { return GenericType.Store(context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic().id()) }
            GenericType.Store(context.types.store.find_text_data(SliceBacking.Static).or_panic().id())
        },
        NodeKind.Array => {
            let count = (item.children.end - item.children.begin) as usize
            if count == 0usize {
                return GenericType.Store(context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic().id())
            }
            let first_node = parsed.children[item.children.begin as usize]
            let first = try check_generic_value(context, signature, parameters, mut moved, first_node,
                false, false, expected)
            if gt_is_never(first) { return first }
            if generic_array_element_taking(context, signature, first) && node(parsed, ungroup(parsed, first_node)).kind.is(NodeKind.Name) {
                let _ = try check_generic_value(context, signature, parameters, mut moved, first_node, false, true, expected)
            }
            let elem_scalar = gt_scalar(first)
            for position in (item.children.begin + 1u32)..item.children.end {
                let value = parsed.children[position as usize]
                let resolved = try check_generic_value(context, signature, parameters, mut moved, value,
                    false, false, elem_scalar)
                if gt_is_never(resolved) { return resolved }
                try require_generic_type(context.types.store, resolved, first, node(parsed, value).span)
                if generic_array_element_taking(context, signature, resolved) && node(parsed, ungroup(parsed, value)).kind.is(NodeKind.Name) {
                    let _ = try check_generic_value(context, signature, parameters, mut moved, value, false, true, elem_scalar)
                }
            }
            if let present(sc) = elem_scalar {
                GenericType.FixedArray(nylon_types.ScalarArray(sc, count))
            } else if let present(p) = gt_product(context.types.store, first) {
                let element = context.types.store.product_data(p).id()
                if let present(dt) = context.types.store.find_array_type(element, count as u64) {
                    GenericType.Store(dt.id())
                } else {
                    moved.product_demand = present(ProductDemand.StoredArray(element, count, item.span))
                    throw unsupported_reason(item.span, CheckReason.GenericArrayDemand)
                }
            } else {
                if let GenericType.Store(tid) = first, context.types.store.generic_param_slot(tid).is_present() {
                    throw unsupported_reason(item.span, CheckReason.UnsupportedGenericArray)
                }
                first
            }
        },
        NodeKind.Repeat => {
            let operand = child(parsed, item, 0u32)
            let value = try check_generic_value(context, signature, parameters, mut moved, operand, false, false)
            if gt_is_never(value) { return value }
            if let GenericType.Store(vtid) = value, let present(slot) = context.types.store.generic_param_slot(vtid) {
                if !signature.bounds[slot].copyable {
                    throw CheckError(CheckPhase.Ownership, item.span, "array repetition requires Copy elements")
                }
                throw unsupported_reason(item.span, CheckReason.UnsupportedGenericArray)
            }
            if let present(p) = gt_product(context.types.store, value),
                !context.declarations[p.module_index].products[p.index].copyable {
                throw CheckError(CheckPhase.Ownership, item.span, "array repetition requires Copy elements")
            }
            let extent = node(parsed, child(parsed, item, 1u32))
            let present(scalar) = gt_scalar(value) else {
                if let present(p) = gt_product(context.types.store, value) {
                    let count = try const_array_count(context, context.owner.module_index, extent)
                    let element = context.types.store.product_data(p).id()
                    if let present(dt) = context.types.store.find_array_type(element, count as u64) {
                        return GenericType.Store(dt.id())
                    }
                    moved.product_demand = present(ProductDemand.StoredArray(element, count, item.span))
                    throw unsupported_reason(item.span, CheckReason.GenericArrayDemand)
                }
                throw unsupported_reason(item.span, CheckReason.UnsupportedGenericArray)
            }
            if let present(slot) = try generic_parameter(bytes, parsed, extent, signature.names),
                signature.const_parameters.contains_key(slot) {
                return GenericType.ConstArray(scalar, slot, 0u8)
            }
            let count = try const_array_count(context, context.owner.module_index, extent)
            let array = ScalarArray(scalar, count)
            if array.hosted_layout().is_none() {
                throw CheckError(CheckPhase.Type, extent.span, "array size exceeds target address space")
            }
            if let present(dt) = context.types.store.find_array_data(array) {
                GenericType.Store(dt.id())
            } else {
                GenericType.FixedArray(array)
            }
        },
        NodeKind.None => {
            if tail,
                (if let GenericType.Store(rtid) = signature.result { context.types.store.optional_generic_param_slot(rtid).is_present() } else { false }) ||
                gt_optional(context.types.store, signature.result).is_present() {
                return signature.result
            }
            throw unsupported_reason(item.span, CheckReason.UnsupportedGenericOptional)
        },
        NodeKind.Present => {
            try check_generic_present(context, signature, parameters, mut moved, item, tail)
        },
        NodeKind.Field => try check_generic_field(context, signature, parameters, mut moved, item, projecting),
        NodeKind.Index => try check_generic_index(context, signature, parameters, mut moved, item, projecting),
        NodeKind.Integer => {
            let span = item.span
            let (suffix, magnitude) = try integer(read bytes[span.begin as usize..span.end as usize], span)
            let scalar = if let present(scalar) = suffix { scalar }
                else if let present(scalar) = expected, scalar.integer_width() != 0u32 { scalar }
                else { Scalar.I32 }
            let width = scalar.integer_width() - (scalar.is_signed() as u32)
            if width < 128u32 && magnitude >= (1u128 << width) {
                throw CheckError(CheckPhase.Type, span, "integer literal is outside its type's range")
            }
            GenericType.Store(scalar_to_store(scalar))
        },
        NodeKind.Binary => try check_generic_binary(context, signature, parameters, mut moved, item, expected),
        NodeKind.Cast => {
            let operand = child(parsed, item, 0u32)
            let annotation = node(parsed, child(parsed, item, 1u32))
            let target = try scalar_type(bytes, annotation)
            let value = try check_generic_value(context, signature, parameters, mut moved, operand, false, false)
            if gt_is_never(value) { return value }
            let present(actual) = gt_scalar(value) else { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericCast) }
            if target.integer_width() == 0u32 || actual.integer_width() == 0u32 { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericCast) }
            GenericType.Store(scalar_to_store(target))
        },
        NodeKind.Name => try check_generic_name(context, signature, parameters, mut moved, item, tail, taking),
        NodeKind.Unary => try check_generic_unary(context, signature, parameters, mut moved, item),
        NodeKind.Assign => try check_generic_assignment(context, signature, parameters, mut moved, item),
        NodeKind.Return => {
            let count = item.children.end - item.children.begin
            if count == 0u32 {
                try require_generic_type(context.types.store, GenericType.Store(nylon_types.store.records.TypeId.unit()), signature.result, item.span)
                return GenericType.Store(nylon_types.store.records.TypeId.never())
            }
            if count != 1u32 { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericControlFlow) }
            let actual = try check_generic_value(context, signature, parameters, mut moved,
                child(parsed, item, 0u32), true, false, expected)
            try require_generic_type(context.types.store, actual, signature.result, item.span)
            GenericType.Store(nylon_types.store.records.TypeId.never())
        },
        NodeKind.Throw => {
            let captures = !moved.captures.is_empty()
            let error = if !captures { signature.error }
                else { moved.captures[moved.captures.len() - 1usize].error }
            if !captures && error.is_none() {
                throw CheckError(CheckPhase.Effects, item.span, "throw requires a typed failure result")
            }
            let scalar = if let present(GenericType.Store(etid)) = error { store_scalar(etid) } else { none }
            let operand = child(parsed, item, 0u32)
            let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, false, scalar)
            if gt_is_never(actual) { return actual }
            if captures { try record_generic_effect(signature, mut moved, actual, item.span) }
            else if let present(declared) = signature.error {
                try require_generic_type(context.types.store, actual, declared, node(parsed, operand).span)
            }
            GenericType.Store(nylon_types.store.records.TypeId.never())
        },
        NodeKind.If => try check_generic_if(context, signature, parameters, mut moved, item, tail, expected),
        NodeKind.Match => try check_generic_match(context, signature, parameters, mut moved, item, tail, expected),
        NodeKind.Tuple => try check_generic_tuple(context, signature, parameters, mut moved, item, tail),
        NodeKind.Call => try check_generic_call(context, signature, parameters, mut moved, item, projecting, capturing),
        _ => { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericValue) }
    }
}

fn check_generic_effect_expression<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode): GenericType throws CheckError {
    let source = context.source
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let operand = ungroup(parsed, child(parsed, item, 0u32))
    let call = node(parsed, operand)
    if item.kind.is(NodeKind.Capture) && call.kind.is(NodeKind.Block) && !signature.constant {
        return try check_generic_capture(context, signature, parameters, mut moved, call)
    }
    if signature.constant || !call.kind.is(NodeKind.Call) { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericCapture) }
    let callee = node(parsed, child(parsed, call, 0u32))
    if callee.kind.is(NodeKind.GenericApply) || callee.kind.is(NodeKind.Field) || callee.kind.is(NodeKind.Projection) {
        let outcome = try check_generic_value(context, signature, parameters, mut moved, operand, false, false,
            none, false, present(item.span))
        return try finish_generic_effect(context.types.store, signature, mut moved, item, outcome)
    }
    if !callee.kind.is(NodeKind.Name) {
        throw unsupported_reason(callee.span, CheckReason.UnsupportedGenericCapture)
    }
    let spelling = try name(bytes, parsed, callee)
    if moved.find_local(spelling.as_slice()).is_present() || parameters.contains_key(spelling) {
        throw unsupported_reason(callee.span, CheckReason.UnsupportedGenericCallable)
    }
    let caller_module = context.owner.module_index
    let scope = macro_reference_scope(source, callee.span.begin).or(caller_module)
    let target = try function_target(context, scope, spelling, callee.span)
    let arguments = node(parsed, child(parsed, call, 1u32))
    let outcome = try check_effect_target(context, signature, parameters, mut moved, target, arguments, item.span)
    try finish_generic_effect(context.types.store, signature, mut moved, item, outcome)
}

fn check_generic_name<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode,
    tail: bool, taking: bool): GenericType throws CheckError {
    let source = context.source
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let spelling = try name(bytes, parsed, item)
    for key in 0usize..signature.names.len() {
        let present(parameter) = signature.const_parameters.get(key) else { continue }
        if signature.names[key].as_slice() == spelling.as_slice() &&
            moved.find_local(spelling.as_slice()).is_none() && !parameters.contains_key(spelling) {
            return GenericType.Store(scalar_to_store(parameter.scalar))
        }
    }
    if let present(index) = moved.find_local(spelling.as_slice()) {
        let value = moved.locals[index].value
        let slot = signature.parameters.len() + index
        try moved.require_live_view(value, moved.slots.len(), item.span)
        let param_slot = if let GenericType.Store(vtid) = value { context.types.store.generic_param_slot(vtid) } else { none }
        let returned = if tail && param_slot.is_present() { same_generic_type(value, signature.result) }
            else { false }
        let copyable = if let present(parameter) = param_slot { signature.bounds[parameter].copyable } else { false }
        return try use_generic_binding(context.types.store, mut moved.slots, slot, value, true, taking || returned, copyable, item.span)
    }
    let present(slot) = parameters.get(spelling) else {
        if let present(index) = try constant_target(context, context.owner.module_index, spelling, item.span) {
            return match context.constants[index].ty {
                ConstantType.Scalar(scalar) => GenericType.Store(scalar_to_store(scalar)),
                ConstantType.StaticText(_) => GenericType.Store(context.types.store.find_text_data(SliceBacking.Static).or_panic().id()),
                _ => { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericConstant) }
            }
        }
        throw CheckError(CheckPhase.Name, item.span, "unresolved value in generic function")
    }
    let slot = *slot
    let value_type = signature.parameters[slot]
    if let GenericType.FormatMessage(_) = value_type {
        throw CheckError(CheckPhase.Type, item.span, "a 'format' parameter can only be forwarded to another 'format' parameter or used as a method receiver")
    }
    if let present(scalar) = gt_mut_scalar(context.types.store, value_type) {
        if taking { throw CheckError(CheckPhase.Ownership, item.span, "cannot move out of a viewed place") }
        return GenericType.Store(scalar_to_store(scalar))
    }
    if (if let GenericType.ReadInterface(_) = value_type { true } else if let GenericType.Store(vtid) = value_type { context.types.store.mut_generic_param_slot(vtid).is_present() } else { false }) ||
        gt_mut_product(context.types.store, value_type).is_present() {
        throw unsupported_reason(item.span, CheckReason.UnsupportedGenericView)
    }
    if tail && !taking, let GenericType.Store(tid) = value_type,
        let present(parameter) = context.types.store.read_generic_param_slot(tid),
        signature.bounds[parameter].copyable,
        let GenericType.Store(result) = signature.result,
        let present(result_parameter) = context.types.store.generic_param_slot(result),
        parameter == result_parameter {
        let _ = try use_generic_binding(context.types.store, mut moved.slots, slot, value_type, false, false, true, item.span)
        return signature.result
    }
    let param_slot = if let GenericType.Store(vtid) = value_type { context.types.store.generic_param_slot(vtid) } else { none }
    let returned = if tail && param_slot.is_present() { same_generic_type(value_type, signature.result) }
        else { false }
    let copyable = if let present(parameter) = param_slot { signature.bounds[parameter].copyable } else { false }
    try use_generic_binding(context.types.store, mut moved.slots, slot, value_type, signature.takes[slot], taking || returned, copyable, item.span)
}

fn check_generic_unary<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode): GenericType throws CheckError {
    let source = context.source
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let op = try operator_span(parsed, item)
    if read bytes[op.begin as usize..op.end as usize] == b"!" {
        let actual = try check_generic_value(context, signature, parameters, mut moved,
            child(parsed, item, 0u32), false, false, present(Scalar.Bool))
        try require_generic_type(context.types.store, actual, GenericType.Store(nylon_types.store.records.TypeId.bool()), item.span)
        return actual
    }
    if read bytes[op.begin as usize..op.end as usize] == b"read" {
        let operand = child(parsed, item, 0u32)
        let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, false, none, true)
        if (if let GenericType.ReadRefCell(_, _) | GenericType.BorrowedBytes(_) | GenericType.BorrowedText(_) | GenericType.BorrowedProduct(_, _) = actual { true } else { false }) ||
            gt_is_bytes(context.types.store, actual) || gt_is_text(context.types.store, actual) || gt_is_never(actual) {
            return actual
        }
        if let GenericType.Store(atid) = actual {
            if context.types.store.read_generic_param_slot(atid).is_present() { return actual }
            if let present(gslot) = context.types.store.generic_param_slot(atid) {
                if let present(rtid) = context.types.store.find_read_generic_param(gslot) {
                    return GenericType.Store(rtid)
                }
            } else if let present(gslot) = context.types.store.mut_generic_param_slot(atid) {
                if let present(rtid) = context.types.store.find_read_generic_param(gslot) {
                    return GenericType.Store(rtid)
                }
            }
        }
        if let present(product) = {
            if let present(p) = gt_product(context.types.store, actual) { present(p) }
            else if let present(p) = gt_read_product(context.types.store, actual), gt_any_product(context.types.store, actual).is_present() { present(p) }
            else { none }
        }, let present(root) = try generic_place_root(context, signature, parameters, moved, node(parsed, operand)) {
            let origin = moved.borrow_origin(root)
            return GenericType.BorrowedProduct(product, origin)
        }
        throw unsupported_reason(item.span, CheckReason.UnsupportedGenericView)
    }
    if read bytes[op.begin as usize..op.end as usize] == b"mut" {
        let operand = ungroup(parsed, child(parsed, item, 0u32))
        let target = node(parsed, operand)
        if target.kind.is(NodeKind.Name) {
            let spelling = try name(bytes, parsed, target)
            if let present(index) = moved.find_local(spelling.as_slice()) {
                if !moved.locals[index].writable {
                    throw CheckError(CheckPhase.Ownership, item.span, "mut view requires a mutable place")
                }
                let local_val = moved.locals[index].value
                if let present(p) = gt_product(context.types.store, local_val) {
                    return GenericType.Store(context.types.store.place(Pointee.Product(p), PointerAccess.Mut).id())
                }
                if let present(s) = gt_scalar(local_val) {
                    return GenericType.Store(context.types.store.place(Pointee.Scalar(s), PointerAccess.Mut).id())
                }
                if let GenericType.Store(ltid) = local_val,
                    let present(arr) = context.types.store.array_of(DataType.Store(ltid)),
                    arr.element.is(Scalar.U8) {
                    return GenericType.Store(context.types.store.byte_slice_pointer(PointerAccess.Mut).id())
                }
                return local_val
            }
            if let present(slot) = parameters.get(spelling) {
                let pval = signature.parameters[*slot]
                if gt_mut_product(context.types.store, pval).is_present() || gt_mut_scalar(context.types.store, pval).is_present() {
                    return pval
                }
                if let GenericType.Store(ptid) = pval {
                    if let present(PointerAccess.Mut) = context.types.store.byte_slice_pointer_of(DataType.Store(ptid)) {
                        return pval
                    }
                    if context.types.store.mut_generic_param_slot(ptid).is_present() {
                        return pval
                    }
                }
                throw CheckError(CheckPhase.Ownership, item.span, "mut view requires a mutable place")
            }
        }
        throw unsupported_reason(item.span, CheckReason.UnsupportedGenericView)
    }
    if read bytes[op.begin as usize..op.end as usize] != b"take" {
        throw unsupported_reason(item.span, CheckReason.UnsupportedGenericUnary)
    }
    try check_generic_value(context, signature, parameters, mut moved, child(parsed, item, 0u32), false, true)
}

fn check_generic_tuple<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode, tail: bool): GenericType throws CheckError {
    let parsed = read context.source.syntax
    if let GenericType.TupleResult(result) = signature.result {
        if !tail || signature.constant { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericTuple) }
        let tuple = node(parsed, result)
        let count = tuple.children.end - tuple.children.begin
        if item.children.end - item.children.begin != count {
            throw CheckError(CheckPhase.Type, item.span, "tuple element count does not match its type")
        }
        for index in 0u32..count {
            let component = node(parsed, child(parsed, tuple, index))
            let required = try generic_tuple_component(context, context.owner.module_index, signature, component)
            let scalar = if let present(value) = gt_scalar(required) { present(value) } else { none }
            let operand = child(parsed, item, index)
            let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false,
                false, scalar)
            if gt_is_never(actual) {
                if index + 1u32 != count { throw unsupported_reason(node(parsed, operand).span, CheckReason.UnsupportedGenericControlFlow) }
                return actual
            }
            try require_generic_type(context.types.store, actual, required, node(parsed, operand).span)
        }
        return signature.result
    }
    let present(product) = gt_product(context.types.store, signature.result) else { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericTuple) }
    let members = context.declarations[product.module_index].products[product.index].members.kind
    if !tail || signature.constant || (!members.is(NodeKind.TypeTuple) && !members.is(NodeKind.Tuple)) {
        throw unsupported_reason(item.span, CheckReason.UnsupportedGenericTuple)
    }
    try check_generic_copy_fields(context, signature, parameters, mut moved, product, item, item.span)
    GenericType.Store(context.types.store.product_data(product).id())
}

pub parent fn concrete_product_argument(read store: nylon_types.TypeStore, value: GenericType): GenericArgument? {
    let GenericType.Store(tid) = value else { return none }
    if store_scalar(tid).is_present() || store.product_of(DataType.Store(tid)).is_present() ||
        store.enumeration_of(DataType.Store(tid)).is_present() {
        present(GenericArgument.Store(tid))
    } else { none }
}

pub parent fn concrete_dependent_product<region r>(read context: Context<region r>, mut moved: GenericMoves,
    template: ProductId, argument: GenericArgument, span: Span): GenericType throws CheckError {
    let present(product) = dependent_product_instance(context.declarations, template, argument) else {
        moved.product_demand = present(ProductDemand.UnaryDefault(template, argument, span))
        throw unsupported_reason(span, CheckReason.GenericProductDemand)
    }
    GenericType.Store(context.types.store.product_data(product).id())
}

pub parent fn remap_generic_type<region r>(read context: Context<region r>, mut moved: GenericMoves,
    value: GenericType, read arguments: [GenericType], read regions: [usize],
    unchanged: bool, span: Span): GenericType throws CheckError {
    if let present((template, slot)) = dependent_product_parts(value) {
        if let present(argument) = concrete_product_argument(context.types.store, arguments[slot]) {
            return try concrete_dependent_product(context, mut moved, template, argument, span)
        }
        if unchanged { return value }
        throw unsupported_reason(span, CheckReason.UnsupportedGenericRemap)
    }
    match value {
        GenericType.Store(vtid) => {
            if let present(slot) = context.types.store.generic_param_slot(vtid) {
                arguments[slot]
            } else if let present((slot, region_slot)) = context.types.store.read_slice_generic_param_of(vtid) {
                match arguments[slot] {
                    GenericType.Store(tid) => {
                        if let present(element) = context.types.store.generic_param_slot(tid) {
                            GenericType.Store(context.types.store.find_read_slice_generic_param(element, regions[region_slot]).or_panic())
                        } else if let present(s) = store_scalar(tid) {
                            if s.is(Scalar.U8) {
                                GenericType.Store(context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic().id())
                            } else {
                                GenericType.Store(context.types.store.find_backing_view(SliceBacking.Anonymous, SliceElement.Scalar(s)).or_panic().id())
                            }
                        } else if let present(p) = store_product_id(context, tid) {
                            GenericType.Store(context.types.store.find_backing_view(SliceBacking.Anonymous, SliceElement.Product(p)).or_panic().id())
                        } else if let present(e) = store_enum_id(context, tid) {
                            GenericType.Store(context.types.store.find_backing_view(SliceBacking.Anonymous, SliceElement.Enumeration(e)).or_panic().id())
                        } else { throw unsupported_reason(span, CheckReason.UnsupportedGenericRemap) }
                    },
                    _ => { throw unsupported_reason(span, CheckReason.UnsupportedGenericRemap) }
                }
            } else if context.types.store.is_symbolic_generic_type(vtid) {
                if !unchanged { throw unsupported_reason(span, CheckReason.UnsupportedGenericRemap) }
                value
            } else {
                value
            }
        },
        GenericType.TupleResult(_) => { throw unsupported_reason(span, CheckReason.UnsupportedGenericRemap) },
        _ => {
            if !unchanged { throw unsupported_reason(span, CheckReason.UnsupportedGenericRemap) }
            value
        }
    }
}

pub parent fn generic_capture_payload<region r>(read context: Context<region r>, value: GenericType, span: Span): GenericPayload throws CheckError {
    if let GenericType.Store(vtid) = value, let present(slot) = context.types.store.generic_param_slot(vtid) {
        return GenericPayload.Parameter(slot)
    }
    if let present(product) = gt_product(context.types.store, value) {
        if !context.declarations[product.module_index].products[product.index].copyable ||
            !context.layouts[product.module_index][product.index].value_eligible { throw unsupported_reason(span, CheckReason.UnsupportedGenericEffectPayload) }
    } else if let present(id) = gt_enum(context.types.store, value) {
        let enumeration = read context.declarations[id.module_index].enumerations[id.index]
        if !enumeration.copyable || !enumeration.value_eligible { throw unsupported_reason(span, CheckReason.UnsupportedGenericEffectPayload) }
    }
    let present(ty) = concrete_generic_type(context.types.store, value) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericEffectPayload) }
    let present(payload) = context.types.store.effect_payload(ty) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericEffectPayload) }
    GenericPayload.Concrete(payload)
}

pub parent fn check_generic_copy_fields<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, product: ProductId, arguments: SyntaxNode,
    span: Span): Unit throws CheckError {
    let parsed = read context.source.syntax
    let state = read context.layouts[product.module_index][product.index]
    if !state.value_eligible && !owned_product_value(context.types.store, context.declarations, context.layouts, product) {
        throw unsupported_reason(span, CheckReason.UnsupportedGenericProduct)
    }
    if (arguments.children.end - arguments.children.begin) as usize != state.fields.len() {
        let message = if arguments.kind.is(NodeKind.Tuple) { "tuple element count does not match its type" }
            else { "constructor argument count does not match its fields" }
        throw CheckError(CheckPhase.Type, arguments.span, message)
    }
    let accessible = inside_module(context.sources, context.owner.module_index, product.module_index)
    for index in 0usize..state.fields.len() {
        let field = read state.fields[index]
        if !accessible && !field.exported {
            throw CheckError(CheckPhase.Name, span, "constructor has a private product field")
        }
        let operand = child(parsed, arguments, index as u32)
        let span = node(parsed, operand).span
        let ftid = field.field_type.id()
        let (expected, scalar) = if let present(sc) = DataType.Store(ftid).scalar() {
            (GenericType.Store(scalar_to_store(sc)), present(sc))
        } else if context.types.store.product_of(DataType.Store(ftid)).is_present() ||
            context.types.store.is_pointer(ftid) || context.types.store.is_thin_pointer(DataType.Store(ftid)) ||
            context.types.store.byte_slice_pointer_of(DataType.Store(ftid)).is_present() {
            (GenericType.Store(ftid), none)
        } else { throw unsupported_reason(span, CheckReason.UnsupportedGenericProduct) }
        let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, false, scalar)
        try require_generic_type(context.types.store, actual, expected, span)
    }
}

fn use_generic_binding(read store: nylon_types.TypeStore, mut slots: List<bool>, slot: usize, value: GenericType, owned: bool,
    taking: bool, copyable: bool, span: Span): GenericType throws CheckError {
    if let GenericType.DirectCallback(_, _) = value { throw unsupported_reason(span, CheckReason.UnsupportedGenericCallable) }
    if slots[slot] { throw CheckError(CheckPhase.Ownership, span, "generic binding has already been moved", CheckReason.MovedBinding) }
    if taking {
        if let GenericType.BorrowedProduct(_, _) | GenericType.BorrowedText(_) | GenericType.BorrowedBytes(_) | GenericType.ReadRefCell(_, _) | GenericType.RefCellParameter(_, _) = value {
            throw CheckError(CheckPhase.Ownership, span, "cannot move from a readonly place")
        }
        if let GenericType.Store(tid) = value {
            let dt = DataType.Store(tid)
            if store.read_slice_generic_param_of(tid).is_present() ||
                store.read_product_place(dt).is_present() || store.read_byte_product_of(dt).is_present() ||
                store.tracked_slice_of(dt).is_present() {
                throw CheckError(CheckPhase.Ownership, span, "cannot move from a readonly place")
            }
        }
    }
    if let GenericType.RefCell(_) = value, !taking || !owned {
        throw CheckError(CheckPhase.Ownership, span, "an owned place must be moved with take")
    }
    if let GenericType.DependentProduct(_, _) = value, !taking || !owned {
        throw CheckError(CheckPhase.Ownership, span, "dependent product requires an owned value and a consuming use")
    }
    if let GenericType.DependentProduct2(_, _, _) = value, !taking || !owned {
        throw CheckError(CheckPhase.Ownership, span, "dependent product requires an owned value and a consuming use")
    }
    if let GenericType.Store(tid) = value, store.generic_param_slot(tid).is_present() {
        if !copyable && taking && !owned {
            throw CheckError(CheckPhase.Ownership, span, "cannot move out of a viewed place")
        }
        if !copyable && taking { slots[slot] = true }
        return value
    }
    if let GenericType.Outcome(_, _) | GenericType.CapturedOutcome(_, _) = value, !taking || !owned {
        throw CheckError(CheckPhase.Ownership, span, "cannot move out of a viewed place")
    }
    if taking { slots[slot] = true }
    value
}

internal fn generic_payload(read store: nylon_types.TypeStore, payload: EffectPayload, span: Span): GenericType throws CheckError {
    match payload {
        EffectPayload.Value(inner) => match inner {
            nylon_types.CopyPayload.Scalar(scalar) => GenericType.Store(scalar_to_store(scalar)),
            nylon_types.CopyPayload.Product(id) => GenericType.Store(store.product_data(id).id()),
            nylon_types.CopyPayload.Enumeration(id) => GenericType.Store(store.enumeration_data(id).id()),
            nylon_types.CopyPayload.Store(id) => GenericType.Store(id),
            _ => { throw unsupported_reason(span, CheckReason.UnsupportedGenericEffectPayload) }
        },
        EffectPayload.BorrowedBytes => GenericType.Store(store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic().id()),
        EffectPayload.Optional(payload) => GenericType.Store(store.find_optional_data(payload).or_panic().id()),
        _ => { throw unsupported_reason(span, CheckReason.UnsupportedGenericEffectPayload) }
    }
}

fn check_generic_capture<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, block: SyntaxNode): GenericType throws CheckError {
    let before = moved.slots.as_slice().to_vec()
    moved.captures.push(GenericCapture(none, take before))
    let value = try check_generic_block(context, signature, parameters, mut moved, block, false, none)
    let captured = moved.captures.pop().or_panic()
    let _ = merge_generic_slots(mut moved.slots, captured.slots)
    let ok = if gt_is_never(value) { GenericPayload.Concrete(EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.Unit))) }
        else { try generic_block_payload(context.types.store, value, block.span) }
    let err = try generic_block_payload(context.types.store, captured.error.or(GenericType.Store(nylon_types.store.records.TypeId.unit())), block.span)
    GenericType.CapturedOutcome(ok, err)
}

fn generic_block_payload(read store: nylon_types.TypeStore, value: GenericType, span: Span): GenericPayload throws CheckError {
    if let GenericType.Store(vtid) = value, let present(slot) = store.generic_param_slot(vtid) {
        return GenericPayload.Parameter(slot)
    }
    let present(ty) = concrete_generic_type(store, value) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericEffectPayload) }
    let present(payload) = store.effect_payload(ty) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericEffectPayload) }
    GenericPayload.Concrete(payload)
}

fn record_generic_effect(read signature: GenericSignature, mut moved: GenericMoves, problem: GenericType,
    span: Span): Unit throws CheckError {
    if moved.captures.is_empty() {
        if let present(declared) = signature.error, same_generic_type(problem, declared) { return }
        throw CheckError(CheckPhase.Effects, span, "propagated error must match the declared throws type")
    }
    let index = moved.captures.len() - 1usize
    let prior = moved.captures[index].error
    if let present(error) = prior, !same_generic_type(problem, error) {
        throw CheckError(CheckPhase.Effects, span, "captured effects must have the same error type")
    }
    let count = moved.captures[index].slots.len()
    let slots = moved.slots.as_slice()[..count].to_vec()
    let _ = merge_generic_slots(mut moved.captures[index].slots, slots)
    moved.captures[index].error = present(problem)
}

fn finish_generic_effect(read store: nylon_types.TypeStore, read signature: GenericSignature, mut moved: GenericMoves,
    item: SyntaxNode, outcome: GenericType): GenericType throws CheckError {
    if item.kind.is(NodeKind.Capture) { return outcome }
    if gt_is_never(outcome) { return outcome }
    let (completed, rejected) = match outcome {
        GenericType.CapturedOutcome(ok, err) => (ok, err),
        GenericType.Outcome(slot, err) => (GenericPayload.Parameter(slot), GenericPayload.Concrete(err)),
        _ => { throw CheckError(CheckPhase.Effects, item.span, "try/capture requires a typed throwing expression") }
    }
    let problem = match rejected {
        GenericPayload.Concrete(payload) => try generic_payload(store, payload, item.span),
        GenericPayload.Parameter(slot) => GenericType.Store(store.find_generic_param(slot).or_panic())
    }
    try record_generic_effect(signature, mut moved, problem, item.span)
    match completed {
        GenericPayload.Concrete(payload) => try generic_payload(store, payload, item.span),
        GenericPayload.Parameter(slot) => GenericType.Store(store.find_generic_param(slot).or_panic())
    }
}
