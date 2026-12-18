import alloc.hash_map.Map
import alloc.vec.List
import core.text.Text
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, EnumId, Pointee, Scalar, TypeIdentity }
import super.super.super.{ Binding, CheckError, CheckPhase, CheckReason, ConstantType, Context, Body, Fact, FunctionId, InherentOwner, IntegerMethod, MutArgument, NominalType, ProductDemand, ValueType, checked_fact, checked_place, child, constant_target, consuming_operand, declared_module, enumeration, expression, field_value_base, inherent_instance_target, inherent_method_declaration, loan_place, module_target, name, node, operator_span, raw_witness_call, record_read_wrappers, scalar_witness_method, source_file, specialize_typed_call, take_owned_place, ungroup, unsupported_reason }
import super.super.patterns.branch_joining.{ coerce_placeholder_value }
import super.super.patterns.arm_bindings.{ enum_owner }
import super.super.loans.LoanMode
import super.super.erasure.{ erased_call, erased_local, store_erased_shape }
import super.super.store_support.{ copy_payload_to_store_id, identity_to_value_type, require_value_type, store_enum_id, store_is_text, store_product_id, store_scalar, store_unwrap_view, value_is_owned, value_scalar }
import super.super.super.interface_solving.interfaces
import super.super.super.types.nominal_types.{ product_pointee, signature_type }
import super.super.super.generics.materialization.extension_members.{ has_generic_enum_extension_member }
import super.super.super.generics.materialization.structural_members.{ has_generic_scalar_member }
import super.{ ReceiverCall }
import super.deref_support.{ enum_witness_method_any }
import super.intrinsic_receivers.{ check_intrinsic_receiver }
import super.nominal_receivers.{ check_nominal_receiver }
import super.non_nominal_receivers.{ check_non_nominal_receiver }
import super.scalar_receivers.{ constant_float_receiver, float_method_opcode }
import super.structural_receivers.{ blanket_into_call, native_text_pattern, scalar_atomic_mask_op, structural_extension_call, structural_receiver_owner }

internal fn partition_predicate<region r>(read context: Context<region r>, arguments: SyntaxNode,
    element: Pointee): (NodeId, NodeId) throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    if arguments.children.end - arguments.children.begin != 1u32 {
        throw CheckError(CheckPhase.Type, arguments.span, "partition_point requires one predicate")
    }
    let closure = node(parsed, ungroup(parsed, child(parsed, arguments, 0u32)))
    if !closure.kind.is(NodeKind.Closure) || closure.children.end - closure.children.begin != 3u32 {
        throw unsupported_reason(closure.span, CheckReason.UnsupportedPartitionPredicate)
    }
    let inputs = node(parsed, child(parsed, closure, 0u32))
    if inputs.children.end - inputs.children.begin != 1u32 { throw unsupported_reason(inputs.span, CheckReason.UnsupportedPartitionPredicate) }
    let parameter = node(parsed, child(parsed, inputs, 0u32))
    let present(operation) = parameter.operation else { throw unsupported_reason(parameter.span, CheckReason.UnsupportedPartitionPredicate) }
    let mode = parsed.tokens[operation as usize].span
    if read bytes[mode.begin as usize..mode.end as usize] != b"read" ||
        parameter.children.end - parameter.children.begin != 2u32 { throw unsupported_reason(parameter.span, CheckReason.UnsupportedPartitionPredicate) }
    let annotation = node(parsed, child(parsed, parameter, 1u32))
    let matches = if annotation.kind.is(NodeKind.TypeTuple), let Pointee.Product(product) = element {
        let header = read context.declarations[product.module_index].products[product.index]
        let fields = read context.layouts[product.module_index][product.index].fields
        if !header.members.kind.is(NodeKind.TypeTuple) && !header.members.kind.is(NodeKind.Tuple) { false }
        else if fields.len() != (annotation.children.end - annotation.children.begin) as usize { false }
        else {
            var matches = true
            for index in 0usize..fields.len() {
                let field = node(parsed, child(parsed, annotation, index as u32))
                let actual = try product_pointee(context.sources, context.declarations, context.mounts,
                    context.libraries, context.owner.module_index, none, field)
                let id = fields[index].field_type.id()
                let store = read context.types.store
                let expected = if let present(scalar) = DataType.Store(id).scalar() {
                    Pointee.Scalar(scalar)
                } else if let present(pid) = store.product_of(DataType.Store(id)) {
                    Pointee.Product(pid)
                } else if let present(eid) = store.enumeration_of(DataType.Store(id)) {
                    Pointee.Enumeration(eid)
                } else if !store.is_byte_tail_field(fields[index].field_type) &&
                    !store.is_mutable_region_bytes_field(fields[index].field_type) &&
                    store.field_region_product_of(fields[index].field_type).is_none() &&
                    store.field_erased_mut_write_of(fields[index].field_type).is_none() &&
                    store.field_erased_pointer_of(fields[index].field_type).is_none() &&
                    store.field_slice_of(fields[index].field_type).is_none() &&
                    store.array_of(DataType.Store(id)).is_none() &&
                    store.optional_payload_of(DataType.Store(id)).is_none() &&
                    store.outcome_of(DataType.Store(id)).is_none() &&
                    store.byte_slice_pointer_of(DataType.Store(id)).is_none() &&
                    !store.is_text_data(DataType.Store(id)) && !store.is_callable(id) {
                    Pointee.Store(id)
                } else { throw unsupported_reason(field.span, CheckReason.UnsupportedPatternType) }
                matches = matches && actual.identity_key() == expected.identity_key()
            }
            matches
        }
    } else {
        let actual = try product_pointee(context.sources, context.declarations, context.mounts,
            context.libraries, context.owner.module_index, none, annotation)
        actual.identity_key() == element.identity_key()
    }
    if !matches {
        throw CheckError(CheckPhase.Type, annotation.span, "predicate parameter must match the slice element")
    }
    let result = node(parsed, child(parsed, closure, 1u32))
    if read bytes[result.span.begin as usize..result.span.end as usize] != b"bool" {
        throw CheckError(CheckPhase.Type, result.span, "partition_point predicate must return bool")
    }
    let block = node(parsed, child(parsed, closure, 2u32))
    if !block.kind.is(NodeKind.Block) || block.children.end - block.children.begin != 1u32 {
        throw unsupported_reason(block.span, CheckReason.UnsupportedPartitionPredicate)
    }
    let predicate = child(parsed, block, 0u32)
    var pending = alloc.vec.from_array([predicate])
    while let present(id) = pending.pop() {
        let part = node(parsed, id)
        if part.semicolon { throw unsupported_reason(part.span, CheckReason.UnsupportedPartitionPredicate) }
        match part.kind {
            NodeKind.Name | NodeKind.Field | NodeKind.Group | NodeKind.Integer | NodeKind.Boolean | NodeKind.Binary => {},
            _ => { throw unsupported_reason(part.span, CheckReason.UnsupportedPartitionPredicate) }
        }
        for position in part.children.begin..part.children.end {
            let nested = parsed.children[position as usize]
            pending.push(nested)
        }
    }
    (child(parsed, parameter, 0u32), predicate)
}

// `Enum<Args>.Variant(...)`: the explicit application, materialized on demand like a unit variant's.
fn applied_enum_owner<region r>(read context: Context<region r>, mut body: Body, base: NodeId, receiver_node: SyntaxNode,
    expected: EnumId?): EnumId? throws CheckError {
    if let present(eid) = context.declarations[context.owner.module_index].enum_applications.get(receiver_node.span.begin) {
        return present(*eid)
    }
    match capture enum_owner(context, body, receiver_node, expected) {
        success(found) => found,
        failure(error) => {
            if let CheckPhase.Feature = error.phase {
                body.product_demand = present(ProductDemand.GenericApplyProduct(context.owner.module_index, base, receiver_node.span))
            }
            throw error
        }
    }
}

// `Enum.Variant(payload)` of a generic enum with no expected application: the enum's type
// arguments are inferred from the payloads whose declared types name a parameter (`T`, `*T`,
// `T?`), and the application is materialized on demand like a multi-generic product's.
fn inferred_enum_owner<region r>(read context: Context<region r>, mut body: Body, receiver_node: SyntaxNode,
    member: SyntaxNode, arguments: SyntaxNode, reachable: bool, span: Span): EnumId? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let present(origin) = try enum_owner(context, body, receiver_node, none, true) else { return none }
    let template = read context.declarations[origin.module_index].enumerations[origin.index]
    let param_count = template.parameters.len()
    if param_count == 0usize || template.application.is_present() { return none }
    let present(ordinal) = template.variant_indices.get(try name(bytes, parsed, member)) else { return none }
    let range = template.variants[*ordinal].fields
    let argc = (arguments.children.end - arguments.children.begin) as usize
    if (range.end - range.begin) as usize != argc { return none }
    let source = source_file(context.sources, origin.module_index)
    var inferred = List<TypeIdentity?>()
    for _ in 0usize..param_count { inferred.push(none) }
    for position in 0usize..argc {
        let ann = node(source.syntax, source.syntax.children[range.begin as usize + position])
        var match_kind = 0u8
        let ann_name = if ann.kind.is(NodeKind.TypeName) && ann.children.end - ann.children.begin == 1u32 {
            match_kind = 1u8
            present(node(source.syntax, child(source.syntax, ann, 0u32)).span)
        } else if ann.kind.is(NodeKind.TypePointer) && ann.children.end - ann.children.begin == 1u32 {
            let inner = node(source.syntax, child(source.syntax, ann, 0u32))
            if inner.kind.is(NodeKind.TypeName) && inner.children.end - inner.children.begin == 1u32 {
                match_kind = 2u8
                present(node(source.syntax, child(source.syntax, inner, 0u32)).span)
            } else { none }
        } else if ann.kind.is(NodeKind.TypeOptional) && ann.children.end - ann.children.begin == 1u32 {
            let inner = node(source.syntax, child(source.syntax, ann, 0u32))
            if inner.kind.is(NodeKind.TypeName) && inner.children.end - inner.children.begin == 1u32 {
                match_kind = 3u8
                present(node(source.syntax, child(source.syntax, inner, 0u32)).span)
            } else { none }
        } else { none }
        let present(nsp) = ann_name else { continue }
        let nbytes = read source.bytes.as_slice()[nsp.begin as usize..nsp.end as usize]
        var matched_slot: usize? = none
        for slot in 0usize..param_count {
            if template.parameters[slot].name.as_slice() == nbytes {
                matched_slot = present(slot)
                break
            }
        }
        let present(slot) = matched_slot else { continue }
        if inferred[slot].is_present() { continue }
        let arg_id = child(parsed, arguments, position as u32)
        if node(parsed, arg_id).kind.is(NodeKind.NamedArgument) { return none }
        let av = try expression(context, mut body, arg_id, reachable, false, false, none, false, false, true)
        let present(actual) = av else { return none }
        let store = read context.types.store
        let ti: TypeIdentity? = if match_kind == 2u8 {
            match actual {
                ValueType.Store(tid) => if let present((pt_tid, _)) = store.pointee_of(tid) {
                    present(TypeIdentity.Store(pt_tid))
                } else { none },
                _ => none
            }
        } else if match_kind == 3u8 {
            match actual {
                ValueType.Optional(cp) => if let present(pt) = copy_payload_to_store_id(store, cp) {
                    present(TypeIdentity.Store(pt))
                } else { none },
                ValueType.Store(tid) => if let present(pay_tid) = store.optional_payload(tid) {
                    present(TypeIdentity.Store(pay_tid))
                } else { none },
                _ => none
            }
        } else {
            match actual {
                ValueType.Product(p) | ValueType.ReadProduct(p) => store.find_identity_named(Pointee.Product(p)),
                ValueType.Enumeration(e) => store.find_identity_named(Pointee.Enumeration(e)),
                ValueType.Concrete(_) | ValueType.Integer(_) =>
                    store.find_identity_named(Pointee.Scalar(body.integers.known(actual).or(Scalar.I32))),
                ValueType.Optional(cp) => store.find_identity_optional(cp),
                ValueType.Store(tid) => present(TypeIdentity.Store(tid)),
                _ => if actual.is_text() { store.find_identity_text() } else { none }
            }
        }
        let present(identity) = ti else { return none }
        if store.identity_is_erased(identity) { return none }
        inferred[slot] = present(identity)
    }
    var wanted = List<TypeIdentity>()
    for slot in 0usize..param_count {
        let present(identity) = inferred[slot] else { return none }
        wanted.push(identity)
    }
    let candidates = read context.declarations[origin.module_index].enumerations
    for ci in 0usize..candidates.len() {
        if let present(app) = candidates[ci].application.as_view(),
            app.origin.is(origin) && app.arguments.len() == param_count {
            var equal = true
            for pi in 0usize..param_count {
                if !app.arguments[pi].same(wanted[pi]) { equal = false; break }
            }
            if equal { return present(EnumId(origin.module_index, ci)) }
        }
    }
    body.product_demand = present(ProductDemand.MultiGenericEnum(context.owner.module_index, origin, take wanted, span))
    throw unsupported_reason(span, CheckReason.GenericApplicationDemand)
}

internal fn check_receiver_call<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    id: NodeId, callee: SyntaxNode, path: SyntaxNode, arguments: SyntaxNode, reachable: bool, 
    capturing: bool, byte_view: bool, expected_value: ValueType?, evaluated: bool = false): ReceiverCall throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    var instance: FunctionId? = none
    var value_receiver = false
    if try raw_witness_call(context, mut body, id, callee, arguments, reachable) {
        return ReceiverCall.Checked(checked_fact(body, id).or_panic().scalar)
    }
    let member = node(parsed, child(parsed, path, 1u32))
    let base = child(parsed, path, 0u32)
    let receiver_node = node(parsed, base)
    if !body.required_constant, let present(shape) = try erased_local(context, body, base) {
        return ReceiverCall.Checked(try erased_call(context, mut body, id, base, member, arguments, reachable, shape))
    }
    let spelling = read bytes[member.span.begin as usize..member.span.end as usize]
    if !body.required_constant && spelling == b"or_insert" && arguments.children.end - arguments.children.begin == 1u32 &&
        receiver_node.kind.is(NodeKind.Call) {
        let inner_callee = node(parsed, child(parsed, receiver_node, 0u32))
        let inner_args = node(parsed, child(parsed, receiver_node, 1u32))
        if inner_callee.kind.is(NodeKind.Field) && inner_args.children.end - inner_args.children.begin == 1u32 {
            let inner_mem = node(parsed, child(parsed, inner_callee, 1u32)).span
            if read bytes[inner_mem.begin as usize..inner_mem.end as usize] == b"entry" {
                let map_id = child(parsed, inner_callee, 0u32)
                let map_val = try expression(context, mut body, map_id, reachable, false, false, none, false, false, true)
                let map_prod_opt = match map_val {
                    present(ValueType.Product(map_prod) | ValueType.ReadProduct(map_prod)) => present(map_prod),
                    present(ValueType.Store(tid)) => store_product_id(context, tid),
                    _ => none
                }
                if let present(map_prod) = map_prod_opt,
                    let present(app) = context.declarations[map_prod.module_index].products[map_prod.index].application.as_view(),
                    context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"Map",
                    app.arguments.len() >= 2usize {
                    let arg1 = app.arguments[1usize]
                    let val_expected = if context.types.store.identity_is_erased(arg1) || context.types.store.identity_slice_element(arg1).is_present() {
                        none
                    } else {
                        identity_to_value_type(context, arg1)
                    }
                    let key_id = child(parsed, inner_args, 0u32)
                    let val_id = child(parsed, arguments, 0u32)
                    let kv = try expression(context, mut body, key_id, reachable)
                    let vv = try expression(context, mut body, val_id, reachable && kv.is_present(), false, false, val_expected)
                    let target_opt = if let present(d) = context.declarations[map_prod.module_index].inherent_methods.get((0u8, map_prod.index, b"or_insert".to_vec())),
                        let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                        present(FunctionId(d.module_index, fi))
                    } else {
                        body.product_demand = present(ProductDemand.GenericMethod(map_prod, b"or_insert".to_vec(), callee.span))
                        throw unsupported_reason(callee.span, CheckReason.GenericMethodDemand)
                    }
                    let res = if vv.is_present() {
                        if let present(t) = target_opt {
                            present(ValueType.from_result(context.types.store, context.declarations[t.module_index].functions[t.index].result))
                        } else if val_expected.is_present() { val_expected } else { vv }
                    } else { none }
                    let bind = if let present(t) = target_opt { present(Binding.Function(t)) } else { none }
                    body.record(id, Fact(res, bind, none))
                    return ReceiverCall.Checked(res)
                }
            }
        }
    }
    let integer_method = if spelling == b"trailing_zeros" { present(IntegerMethod.TrailingZeros) }
        else if spelling == b"wrapping_add" { present(IntegerMethod.WrappingAdd) }
        else if spelling == b"wrapping_sub" { present(IntegerMethod.WrappingSub) }
        else if spelling == b"wrapping_mul" { present(IntegerMethod.WrappingMul) }
        else if spelling == b"rotate_right" { present(IntegerMethod.RotateRight) } else { none }
    let empty = spelling == b"is_empty"
    let view_measure = !body.required_constant && (spelling == b"len" || empty)
    let integer_bytes = !body.required_constant && spelling == b"to_be_bytes"
    let is_local_receiver = try field_value_base(context, body, receiver_node)
    let atomic_method = spelling == b"load" || spelling == b"store" || spelling == b"swap" ||
        spelling == b"fetch_add" || spelling == b"fetch_sub" || spelling == b"fetch_not" || spelling == b"as_ptr" ||
        spelling == b"compare_exchange" || spelling == b"compare_exchange_weak" || scalar_atomic_mask_op(spelling).is_present()
    let static_receiver = if !is_local_receiver && (spelling == b"load" || spelling == b"store" || spelling == b"swap" ||
        spelling == b"compare_exchange" || spelling == b"compare_exchange_weak" || scalar_atomic_mask_op(spelling).is_present()) && receiver_node.kind.is(NodeKind.Name) {
        if let present(constant) = try constant_target(context, context.owner.module_index,
            try name(bytes, parsed, receiver_node), receiver_node.span),
            let ConstantType.StaticAtomic(_, _) = context.constants[constant].ty { true } else { false }
    } else { false }
    let enum_receiver = if !is_local_receiver && !body.required_constant && receiver_node.kind.is(NodeKind.Field),
        let present(enumeration) = try enum_owner(context, body, node(parsed, child(parsed, receiver_node, 0u32))) {
        let variant = node(parsed, child(parsed, receiver_node, 1u32))
        let variants = read context.declarations[enumeration.module_index].enumerations[enumeration.index].variant_indices
        variants.contains_key(try name(bytes, parsed, variant))
    } else { false }
    let is_value = if static_receiver || is_local_receiver || enum_receiver { true }
        else if integer_method.is_present() || integer_bytes {
            let qualified = receiver_node.kind.is(NodeKind.Field)
            let scope = if qualified {
                try module_target(context, body, node(parsed, child(parsed, receiver_node, 0u32)), receiver_node.span)
            } else { context.owner.module_index }
            let identifier = if qualified { node(parsed, child(parsed, receiver_node, 1u32)) } else { receiver_node }
            (try constant_target(context, scope, try name(bytes, parsed, identifier), receiver_node.span)).is_present()
        } else { false }
    let expected_enum = match expected_value {
        present(ValueType.Enumeration(id)) => present(id),
        present(ValueType.Store(tid)) => store_enum_id(context, tid),
        _ => none
    }
    let receiver_enum = if is_value || body.required_constant { none }
        else if receiver_node.kind.is(NodeKind.GenericApply) {
            try applied_enum_owner(context, mut body, base, receiver_node, expected_enum)
        } else {
            match capture enum_owner(context, body, receiver_node, expected_enum) {
                success(found) => found,
                failure(error) => {
                    let feature = if let CheckPhase.Feature = error.phase { true } else { false }
                    if !feature { throw error }
                    let inferred = try inferred_enum_owner(context, mut body, receiver_node, member, arguments, reachable, callee.span)
                    let present(owner) = inferred else { throw error }
                    present(owner)
                }
            }
        }
    if let present(owner) = receiver_enum,
        context.declarations[owner.module_index].enumerations[owner.index].variant_indices.contains_key(try name(bytes, parsed, member)) {
        let enumeration = read context.declarations[owner.module_index].enumerations[owner.index]
        if !enumeration.has_payloads || (!enumeration.copyable && !enumeration.value_eligible && enumeration.payload_layout.is_none()) {
            throw unsupported_reason(callee.span, CheckReason.UnsupportedReceiverShape)
        }
        let present(ordinal) = enumeration.variant_indices.get(try name(bytes, parsed, member)) else {
            throw CheckError(CheckPhase.Name, member.span, "unknown enum variant")
        }
        let variant = read enumeration.variants[*ordinal]
        let fields = read variant.types
        if fields.len() != (arguments.children.end - arguments.children.begin) as usize {
            throw CheckError(CheckPhase.Type, arguments.span, "enum constructor has the wrong number of payload arguments")
        }
        var any_named = false
        for index in 0usize..fields.len() {
            if node(parsed, child(parsed, arguments, index as u32)).kind.is(NodeKind.NamedArgument) {
                any_named = true
                break
            }
        }
        var field_names = List<List<u8>>()
        if any_named {
            let esrc = source_file(context.sources, owner.module_index)
            let eparsed = read esrc.syntax
            let ebytes = esrc.bytes.as_slice()
            for fpos in variant.fields.begin..variant.fields.end {
                let entry = node(eparsed, eparsed.children[fpos as usize])
                if entry.kind.is(NodeKind.Members) {
                    for mpos in entry.children.begin..entry.children.end {
                        let member = node(eparsed, eparsed.children[mpos as usize])
                        let fname_node = node(eparsed, child(eparsed, member, 0u32))
                        field_names.push(try name(ebytes, eparsed, fname_node))
                    }
                }
            }
        }
        var seen_fields = List<bool>()
        if any_named { seen_fields.resize(fields.len(), false) }
        var completes = true
        for index in 0usize..fields.len() {
            let raw_arg = child(parsed, arguments, index as u32)
            let raw_node = node(parsed, raw_arg)
            let (field_idx, argument) = if raw_node.kind.is(NodeKind.NamedArgument) {
                let lbl = try name(bytes, parsed, node(parsed, child(parsed, raw_node, 0u32)))
                var matched: usize? = none
                for fi in 0usize..field_names.len() {
                    if field_names[fi].as_slice() == lbl.as_slice() {
                        matched = present(fi)
                        break
                    }
                }
                let present(fi) = matched else {
                    throw CheckError(CheckPhase.Name, raw_node.span, "unknown enum variant field")
                }
                if seen_fields[fi] {
                    throw CheckError(CheckPhase.Name, raw_node.span, "duplicate enum variant field")
                }
                seen_fields[fi] = true
                (fi, child(parsed, raw_node, 1u32))
            } else {
                (index, raw_arg)
            }
            let expected = ValueType.from_data(context.types.store, fields[field_idx])
            let actual = if value_is_owned(context, present(expected)) {
                try consuming_operand(context, mut body, argument, reachable && completes, present(expected))
            } else {
                try expression(context, mut body, argument, reachable && completes, false, false, present(expected))
            }
            if !coerce_placeholder_value(context, mut body, argument, actual, expected) {
                try require_value_type(context, mut body, actual, expected, node(parsed, argument).span)
            }
            completes = completes && actual.is_present()
        }
        let result = if completes { present(ValueType.Enumeration(owner)) } else { none }
        body.record(id, Fact(result, present(Binding.ConstructVariant(*ordinal)), none))
        return ReceiverCall.Checked(result)
    }
    // A float method on a float literal or constant is checked in a required constant; constant
    // evaluation computes `clamp` and rejects the methods it cannot evaluate.
    let constant_float = if body.required_constant && integer_method.is_none() && float_method_opcode(spelling).is_present() {
        try constant_float_receiver(context, body, base)
    } else { false }
    if is_value && (!body.required_constant || integer_method.is_present() || constant_float) {
        var operand = ungroup(parsed, base)
        let outer = node(parsed, operand)
        let explicit = if outer.kind.is(NodeKind.Unary) {
            let operation = try operator_span(parsed, outer)
            let spelling = read bytes[operation.begin as usize..operation.end as usize]
            if spelling == b"mut" { present(LoanMode.Exclusive) }
            else if spelling == b"read" {
                let input = node(parsed, ungroup(parsed, child(parsed, outer, 0u32)))
                let dereference = if input.kind.is(NodeKind.Unary) {
                    let at = try operator_span(parsed, input)
                    read bytes[at.begin as usize..at.end as usize] == b"*"
                } else { false }
                if dereference { none } else { present(LoanMode.Shared) }
            } else { none }
        } else { none }
        if explicit.is_present() { operand = ungroup(parsed, child(parsed, outer, 0u32)) }
        let receiver_id = if explicit.is_present() { operand } else { base }
        // `evaluated`: the caller already checked the base expression; reuse its fact.
        let placed = if evaluated { none } else { try checked_place(context, mut body, receiver_id) }
        let input = if evaluated {
                if let present(fact) = checked_fact(body, base) { fact.scalar } else { none }
            }
            else if let present(place) = placed.as_view() { place.target.scalar }
            else if receiver_node.kind.is(NodeKind.Name),
                let present(found) = context.resolve(body, try name(bytes, parsed, receiver_node)),
                context.format_parameter(found.binding) {
                body.record(receiver_id, Fact(found.scalar, present(found.binding), none))
                found.scalar
            }
            else { try expression(context, mut body, receiver_id, reachable, false, false, none, false, false, true) }
        if !body.required_constant && placed.is_none() {
            let erased_shape = match input {
                present(ValueType.Erased(shape)) => present(shape),
                present(ValueType.Store(tid)) => store_erased_shape(context, store_unwrap_view(context, tid).0),
                _ => none
            }
            if let present(shape) = erased_shape {
                return ReceiverCall.Checked(try erased_call(context, mut body, id, receiver_id, member, arguments, reachable, shape, true))
            }
        }
        if let present(ValueType.VaList) = input {
            let arg_count = arguments.children.end - arguments.children.begin
            if let present(place) = placed.as_view() {
                if let Binding.Local(slot) = place.target.binding {
                    if body.taken_places.contains((false, slot)) {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "value may have been moved")
                    }
                    if spelling == b"end" {
                        if arg_count != 0u32 { throw CheckError(CheckPhase.Type, arguments.span, "invalid primitive operation or operand types") }
                        let _ = body.taken_places.insert((false, slot))
                        let unit = present(ValueType.Concrete(Scalar.Unit))
                        body.record(id, Fact(unit, present(Binding.Ext(53u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                        return ReceiverCall.Checked(unit)
                    }
                }
            }
            if spelling == b"copy" || spelling == b"clone" {
                if arg_count != 0u32 { throw CheckError(CheckPhase.Type, arguments.span, "invalid primitive operation or operand types") }
                let res = present(ValueType.VaList)
                body.record(id, Fact(res, present(Binding.Ext(52u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                return ReceiverCall.Checked(res)
            }
            if spelling == b"arg" || spelling == b"next_arg" {
                if !body.unsafe_context {
                    throw CheckError(CheckPhase.Unsafe, item.span, "operation requires an unsafe block or unsafe function")
                }
                if let present(place) = placed.as_view(), !place.target.writable {
                    throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
                }
                if arg_count != 0u32 || !callee.kind.is(NodeKind.GenericApply) {
                    throw CheckError(CheckPhase.Type, item.span, "invalid primitive operation or operand types")
                }
                let gargs = node(parsed, child(parsed, callee, 1u32))
                if gargs.children.end - gargs.children.begin != 1u32 {
                    throw CheckError(CheckPhase.Type, item.span, "invalid primitive operation or operand types")
                }
                let targ = try super.super.super.generic_type_argument(parsed, child(parsed, gargs, 0u32))
                let dt_res = capture super.super.super.types.nominal_types.signature_type(context.types.store, context.sources, context.declarations, context.layouts,
                    context.mounts, context.libraries, context.owner.module_index, targ, true, true, false, false)
                let success(dt) = dt_res else {
                    throw CheckError(CheckPhase.Type, item.span, "invalid primitive operation or operand types")
                }
                let valid = if let present(_) = context.types.store.pointer_of(dt) { true } else if context.types.store.byte_slice_pointer_of(dt).is_present() { false } else {
                    let tid = dt.id()
                    if let present(sc) = store_scalar(tid) {
                        !sc.is(Scalar.F32) && !sc.is(Scalar.Bool) && !sc.is(Scalar.Char) &&
                            !sc.is(Scalar.Unit) && !sc.is(Scalar.Never) &&
                            (sc.integer_width() == 0u32 || sc.integer_width() >= 32u32)
                    } else if context.types.store.is_pointer(tid) { true }
                    else if let present(p) = store_product_id(context, tid) {
                        context.declarations[p.module_index].products[p.index].c_layout
                    } else { false }
                }
                if !valid {
                    throw CheckError(CheckPhase.Type, item.span, "invalid primitive operation or operand types")
                }
                let res = present(ValueType.from_data(context.types.store, dt))
                body.record(id, Fact(res, present(Binding.Ext(51u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                return ReceiverCall.Checked(res)
            }
            throw CheckError(CheckPhase.Type, item.span, "invalid primitive operation or operand types")
        }
        if let present(result) = try check_intrinsic_receiver(context, mut body, id, base, operand, placed,
            receiver_id, receiver_node.span, member.span, input, arguments, explicit, atomic_method, reachable) {
            return result
        }
        let is_ptr_builtin = spelling == b"add" || spelling == b"sub" || spelling == b"offset" ||
            spelling == b"wrapping_add" || spelling == b"wrapping_sub" || spelling == b"wrapping_offset" ||
            spelling == b"cast" || spelling == b"cast_const" || spelling == b"cast_mut" ||
            spelling == b"is_null" || spelling == b"addr" || spelling == b"read_unaligned" ||
            spelling == b"read" || spelling == b"`read`" || spelling == b"read_volatile" ||
            spelling == b"write" || spelling == b"`write`" || spelling == b"write_volatile" ||
            spelling == b"replace" || spelling == b"drop_in_place" || spelling == b"write_bytes" ||
            spelling == b"copy_to" || spelling == b"copy_to_nonoverlapping" || spelling == b"swap" ||
            spelling == b"as_ref_unchecked" || spelling == b"as_mut_unchecked"
        let nominal_input = input
        let nominal = match take nominal_input {
            present(ValueType.Product(product)) => present((product, true)),
            present(ValueType.ReadProduct(product)) => present((product, true)),
            present(ValueType.MutReceiverResult(product)) => present((product, true)),
            present(ValueType.RegionProduct(product, _)) => present((product, true)),
            present(ValueType.ReadByteProduct(product)) => present((product, false)),
            present(ValueType.Store(tid)) => {
                let (inner, _, _) = store_unwrap_view(context, tid)
                if let present(product) = store_product_id(context, inner) { present((product, true)) }
                // A region-generic nominal such as `SliceIter<region r, T>` returned by value.
                else if let present((product, _)) = context.types.store.region_product_of(DataType.Store(inner)) { present((product, true)) }
                else if !is_ptr_builtin, let present((pt_tid, _)) = context.types.store.pointee_of(inner),
                    let present(product) = store_product_id(context, pt_tid) { present((product, true)) }
                else { none }
            },
            _ => none
        }
        let enum_input = match input {
            present(ValueType.Enumeration(e)) => present(e),
            present(ValueType.Store(tid)) => store_enum_id(context, store_unwrap_view(context, tid).0),
            _ => none
        }
        let text_input = match input {
            present(ValueType.Store(tid)) => store_is_text(context, store_unwrap_view(context, tid).0),
            present(value) => value.is_text(),
            none => false
        }
        if let present((product, sized)) = nominal,
            let present(converted) = try blanket_into_call(context, mut body, member, base, receiver_node,
                placed, input, explicit, arguments, Pointee.Product(product), expected_value, reachable) {
            return converted
        }
        if let present((product, sized)) = nominal {
            return try check_nominal_receiver(context, mut body, id, callee, arguments, member,
                base, receiver_node, receiver_id, operand, placed, input, product, sized,
                explicit, reachable, capturing, byte_view)
        } else if let present(enumeration) = enum_input,
            let present(target) = try enum_witness_method_any(context, enumeration, placed, member) {
            let base_idx = base.index
            if let present(place) = placed.as_view() {
                try loan_place(mut body, place, NodeId(base_idx), operand, receiver_node.span, reachable, LoanMode.Shared, false)
            } else {
                let _ = body.mutable_arguments.insert(base_idx + 0u32, MutArgument.Temporary(receiver_id))
            }
            record_read_wrappers(mut body, parsed, NodeId(base_idx), receiver_id, input)
            value_receiver = true
            instance = present(target)
        } else if let present(enumeration) = enum_input,
            let present(target) = try inherent_instance_target(context, InherentOwner.Enumeration(enumeration), member) {
            let scope = read context.declarations[target.module_index]
            let header = read scope.function_headers[scope.parameter_owners[target.index]]
            let taking = if let present(method) = header.method_receiver,
                let super.super.super.interfaces.Receiver.Take = method.access { true } else { false }
            if let present(LoanMode.Exclusive) = explicit {
                throw CheckError(CheckPhase.Ownership, receiver_node.span, "enum method requires shared access")
            }
            if taking && explicit.is_present() {
                throw CheckError(CheckPhase.Ownership, receiver_node.span, "consuming enum method requires an owned receiver")
            }
            if taking && value_is_owned(context, input) && placed.is_present() {
                let moved = try take_owned_place(context, mut body, base, base, reachable, true)
                if moved.is_none() { throw unsupported_reason(receiver_node.span, CheckReason.UnsupportedReceiverMove) }
            } else if let present(place) = placed.as_view() {
                try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared, false)
            }
            record_read_wrappers(mut body, parsed, base, receiver_id, input)
            value_receiver = true
            instance = present(target)
        } else if let present(enumeration) = enum_input, !body.required_constant,
            has_generic_enum_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                context.libraries, enumeration, try name(bytes, parsed, member)) {
            let target = try inherent_method_declaration(context, InherentOwner.Enumeration(enumeration), member, true)
            if let present(declaration) = target,
                let present(generic) = context.declarations[declaration.module_index].function_headers[declaration.index].generics.as_view() {
                if let present(method) = context.declarations[declaration.module_index].function_headers[declaration.index].method_receiver,
                    let interfaces.Receiver.Take = method.access {
                    if explicit.is_present() { throw CheckError(CheckPhase.Ownership, receiver_node.span, "consuming enum method requires an owned receiver") }
                    if value_is_owned(context, input) && placed.is_present() {
                        let moved = try take_owned_place(context, mut body, base, base, reachable, true)
                        if moved.is_none() { throw unsupported_reason(receiver_node.span, CheckReason.UnsupportedReceiverMove) }
                    }
                } else if let present(place) = placed.as_view() {
                    try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared, false)
                }
                record_read_wrappers(mut body, parsed, base, receiver_id, input)
                let types = if callee.kind.is(NodeKind.GenericApply) { present(node(parsed, child(parsed, callee, 1u32))) } else { none }
                let value = try specialize_typed_call(context, mut body, id, declaration, generic, types, arguments, reachable, capturing, false, none)
                body.record(id, Fact(value, none, none))
                return ReceiverCall.Checked(value)
            }
            if target.is_none() && has_generic_enum_extension_member(context.types.store, context.sources, context.declarations,
                context.package_mounts, context.libraries, enumeration, try name(bytes, parsed, member)) {
                body.product_demand = present(ProductDemand.GenericEnumMethod(enumeration, try name(bytes, parsed, member), callee.span))
                throw unsupported_reason(callee.span, CheckReason.GenericMethodDemand)
            }
        } else if !body.required_constant && spelling == b"cmp" && arguments.children.end - arguments.children.begin == 1u32,
            let present(enumeration) = enum_input,
            !context.declarations[enumeration.module_index].enumerations[enumeration.index].has_payloads {
            if let present(place) = placed.as_view() {
                try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared, false)
            }
            let raw_arg0 = child(parsed, arguments, 0u32)
            let arg0_inner = ungroup(parsed, raw_arg0)
            let arg0_node = node(parsed, arg0_inner)
            let arg0 = if arg0_node.kind.is(NodeKind.Unary) {
                let op_span = try operator_span(parsed, arg0_node)
                if read bytes[op_span.begin as usize..op_span.end as usize] == b"read" {
                    child(parsed, arg0_node, 0u32)
                } else { raw_arg0 }
            } else { raw_arg0 }
            let av = try expression(context, mut body, arg0, reachable, false, false, present(ValueType.Enumeration(enumeration)))
            try require_value_type(context, mut body, av, ValueType.Enumeration(enumeration), node(parsed, arg0).span)
            if let present(core_root) = context.libraries.get(b"core".to_vec()),
                let present(cmp_mod) = declared_module(context.sources, *core_root, b"cmp".to_vec()),
                let present(found) = context.declarations[cmp_mod.index].type_names.get(b"Ordering".to_vec()),
                let NominalType.Enumeration(ord_id) = *found {
                let res = if av.is_present() { present(ValueType.Enumeration(ord_id)) } else { none }
                body.record(id, Fact(res, present(Binding.Ext(37u8, 2u8, receiver_id, arg0, NodeId(0u32))), none))
                return ReceiverCall.Checked(res)
            }
        } else if !body.required_constant && !view_measure && !integer_bytes && integer_method.is_none(),
            let present(value) = input, let present(scalar) = value_scalar(context, mut body, value),
            let present(target) = try scalar_witness_method(context, scalar, placed, member) {
            if let present(place) = placed.as_view() {
                try loan_place(mut body, place, base, operand, receiver_node.span, reachable, explicit.or(LoanMode.Shared))
            } else {
                if let present(LoanMode.Exclusive) = explicit {
                    throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
                }
                let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
            }
            instance = present(target)
        } else if !body.required_constant && !view_measure && !integer_bytes && integer_method.is_none(),
            text_input,
            spelling != b"lines" && spelling != b"split_ascii_whitespace" && spelling != b"split" && spelling != b"split_once",
            let present(target) = try inherent_instance_target(context, InherentOwner.Text, member) {
            value_receiver = true
            instance = present(target)
        } else if !body.required_constant && !view_measure && !integer_bytes && integer_method.is_none(), text_input,
            (callee.kind.is(NodeKind.GenericApply) || !native_text_pattern(context, body, arguments, spelling)),
            let present(declaration) = try inherent_method_declaration(context, InherentOwner.Text, member, true),
            context.declarations[declaration.module_index].definition_ids[declaration.index].is_none(),
            let present(signature) = context.declarations[declaration.module_index].function_headers[declaration.index].generics.as_view() {
            // A text method with its own generic parameters (`trim_matches<P: Pattern>`): the text
            // view is the instance's receiver, and the call specializes like a generic function call.
            if let present(place) = placed.as_view() {
                try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared, false)
            }
            let types = if callee.kind.is(NodeKind.GenericApply) { present(node(parsed, child(parsed, callee, 1u32))) } else { none }
            let value = try specialize_typed_call(context, mut body, NodeId(id.index), declaration, signature, types, arguments,
                reachable, capturing, false, none)
            body.record(id, Fact(value, none, none))
            return ReceiverCall.Checked(value)
        } else if !body.required_constant && !view_measure && !integer_bytes && integer_method.is_none(),
            let present(value) = input, let present(scalar) = value_scalar(context, mut body, value),
            let present(declaration) = try inherent_method_declaration(context, InherentOwner.Scalar(scalar), member, true),
            context.declarations[declaration.module_index].definition_ids[declaration.index].is_none(),
            let present(signature) = context.declarations[declaration.module_index].function_headers[declaration.index].generics.as_view(),
            let present(recv) = context.declarations[declaration.module_index].function_headers[declaration.index].method_receiver {
            // A primitive member with its own generic parameters (`bool.then_present<T>`, `bool.then<T, F>`):
            // the scalar is the instance's receiver, and the call specializes like a generic function call.
            if let interfaces.Receiver.Mut = recv.access {
                let present(place) = placed.as_view() else {
                    throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
                }
                try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Exclusive, false)
            } else if let present(place) = placed.as_view() {
                try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared, false)
            }
            let types = if callee.kind.is(NodeKind.GenericApply) { present(node(parsed, child(parsed, callee, 1u32))) } else { none }
            let value = try specialize_typed_call(context, mut body, NodeId(id.index), declaration, signature, types, arguments,
                reachable, capturing, false, none)
            body.record(id, Fact(value, none, none))
            return ReceiverCall.Checked(value)
        } else if !body.required_constant && !view_measure && !integer_bytes && integer_method.is_none(),
            let present(value) = input, let present(scalar) = value_scalar(context, mut body, value),
            let present(target) = try inherent_instance_target(context, InherentOwner.Scalar(scalar), member) {
            if let present(place) = placed.as_view() {
                try loan_place(mut body, place, base, operand, receiver_node.span, reachable, explicit.or(LoanMode.Shared), false)
            } else {
                let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
            }
            instance = present(target)
        } else if explicit.is_present() {
            throw unsupported_reason(receiver_node.span, CheckReason.UnsupportedReceiverAccess)
        } else {
            let attempt = capture check_non_nominal_receiver(context, mut body, item, id, callee, path, arguments,
                member, receiver_node, receiver_id, operand, placed, input, reachable,
                integer_method, empty, view_measure, integer_bytes)
            match attempt {
                success(checked) => { return checked },
                failure(problem) => {
                    // An optional or outcome receiver reaches the members of its generic library extension.
                    if !body.required_constant, let present(owner) = structural_receiver_owner(context, input),
                        let present(result) = try structural_extension_call(context, mut body, id, callee, member, base, receiver_node,
                            receiver_id, operand, placed, input, explicit, arguments, owner, reachable, capturing) {
                        return result
                    }
                    // A primitive receiver reaches a blanket `extend<T> T` member through its materialization.
                    if !body.required_constant, let present(value) = input, let present(scalar) = value_scalar(context, mut body, value) {
                        let member_name = try name(bytes, parsed, member)
                        if has_generic_scalar_member(context.types.store, context.sources, context.declarations,
                            context.package_mounts, context.libraries, scalar, member_name.as_slice().to_vec()) {
                            body.product_demand = present(ProductDemand.GenericScalarMethod(scalar, member_name, callee.span))
                            throw unsupported_reason(callee.span, CheckReason.GenericMethodDemand)
                        }
                    }
                    throw problem
                }
            }
        }
    }
    ReceiverCall.Resolve(instance, value_receiver)
}
