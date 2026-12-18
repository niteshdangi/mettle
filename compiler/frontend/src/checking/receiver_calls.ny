import alloc.hash_map.Map
import alloc.vec.List
import core.text.Text
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, EffectPayload, EnumId, FieldType, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement, TypeId, TypeIdentity }
import super.super.{ Binding, CheckError, CheckPhase, CheckedPlace, ConstantType, Context, Body, Fact, FunctionId, GenericArgument, InherentOwner, IntegerMethod, MutArgument, NominalType, ProductDemand, ValueType, append_usize_decimal, bound_instance_method, check_pointer_method, checked_fact, checked_place, child, constant_target, consuming_operand, copy_payload_from_pointee, declared_module, default_witness_method, dependent_product_instance, encode_hash_type, enum_witness_method, enumeration, expression, field_value_base, finish_expression, has_generic_extension_member, inherent_instance_target, inherent_method_declaration, loan_place, module_target, name, node, operator_span, place_argument, pointer_method, raw_witness_call, record_read_wrappers, ref_cell_payload, require_call_safety, require_type, scalar_witness_method, source_file, specialize_consuming_method, specialize_read_call, specialize_typed_call, take_owned_place, tuple_key_from_values, ungroup, unsupported }
import super.super.resolution.intrinsics.{ pointer_pointee, require_pointer_value_type }
import super.patterns.{ coerce_placeholder_value, enum_owner }
import super.loans.LoanMode
import super.places.{ indexed_loan_base, safe_view_operand }
import super.erasure.{ erased_call, erased_local, erased_method, erased_owner, store_erased_shape }
import super.store_support.{ copy_payload_to_store_id, identity_to_generic_arg, identity_to_value_type, is_mutable_slice_value, require_value_type, slice_element_to_pointee, store_deref_info, store_enum_id, store_generic_arg, store_index_info, store_is_bytes, store_is_text, store_product_id, store_scalar, store_unwrap_view, store_value_type, value_is_non_scalar, value_is_owned, value_scalar }
import super.super.interface_solving.interfaces
import super.super.types.nominal_types.{ product_pointee, read_product_type, signature_type }
import super.super.generics.materialization.{ has_generic_enum_extension_member, has_generic_optional_extension_member, has_generic_outcome_extension_member, has_generic_scalar_member, has_generic_slice_extension_member }
import super.calls.generic_implementation_witness

internal copy enum ReceiverCall { Checked(ValueType?), Resolve(FunctionId?, bool) }

internal fn partition_predicate<region r>(read context: Context<region r>, arguments: SyntaxNode,
    element: Pointee): (NodeId, NodeId) throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    if arguments.children.end - arguments.children.begin != 1u32 {
        throw CheckError(CheckPhase.Type, arguments.span, "partition_point requires one predicate")
    }
    let closure = node(parsed, ungroup(parsed, child(parsed, arguments, 0u32)))
    if !closure.kind.is(NodeKind.Closure) || closure.children.end - closure.children.begin != 3u32 {
        throw unsupported(closure.span)
    }
    let inputs = node(parsed, child(parsed, closure, 0u32))
    if inputs.children.end - inputs.children.begin != 1u32 { throw unsupported(inputs.span) }
    let parameter = node(parsed, child(parsed, inputs, 0u32))
    let present(operation) = parameter.operation else { throw unsupported(parameter.span) }
    let mode = parsed.tokens[operation as usize].span
    if read bytes[mode.begin as usize..mode.end as usize] != b"read" ||
        parameter.children.end - parameter.children.begin != 2u32 { throw unsupported(parameter.span) }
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
                } else { throw unsupported(field.span) }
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
        throw unsupported(block.span)
    }
    let predicate = child(parsed, block, 0u32)
    var pending = alloc.vec.from_array([predicate])
    while let present(id) = pending.pop() {
        let part = node(parsed, id)
        if part.semicolon { throw unsupported(part.span) }
        match part.kind {
            NodeKind.Name | NodeKind.Field | NodeKind.Group | NodeKind.Integer | NodeKind.Boolean | NodeKind.Binary => {},
            _ => { throw unsupported(part.span) }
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
    throw unsupported(span)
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
                        throw unsupported(callee.span)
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
    let static_receiver = if !is_local_receiver && (spelling == b"load" || spelling == b"compare_exchange") && receiver_node.kind.is(NodeKind.Name) {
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
            throw unsupported(callee.span)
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
                if arg_count != 0u32 || !callee.kind.is(NodeKind.GenericApply) {
                    throw CheckError(CheckPhase.Type, item.span, "invalid primitive operation or operand types")
                }
                let gargs = node(parsed, child(parsed, callee, 1u32))
                if gargs.children.end - gargs.children.begin != 1u32 {
                    throw CheckError(CheckPhase.Type, item.span, "invalid primitive operation or operand types")
                }
                let targ = try super.super.generic_type_argument(parsed, child(parsed, gargs, 0u32))
                let dt_res = capture super.super.types.nominal_types.signature_type(context.types.store, context.sources, context.declarations, context.layouts,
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
                let super.super.interfaces.Receiver.Take = method.access { true } else { false }
            if let present(LoanMode.Exclusive) = explicit {
                throw CheckError(CheckPhase.Ownership, receiver_node.span, "enum method requires shared access")
            }
            if taking && explicit.is_present() {
                throw CheckError(CheckPhase.Ownership, receiver_node.span, "consuming enum method requires an owned receiver")
            }
            if taking && value_is_owned(context, input) && placed.is_present() {
                let moved = try take_owned_place(context, mut body, base, base, reachable, true)
                if moved.is_none() { throw unsupported(receiver_node.span) }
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
                        if moved.is_none() { throw unsupported(receiver_node.span) }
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
                throw unsupported(callee.span)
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
            throw unsupported(receiver_node.span)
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
                            throw unsupported(callee.span)
                        }
                    }
                    throw problem
                }
            }
        }
    }
    ReceiverCall.Resolve(instance, value_receiver)
}

// The owner of the generic extension members (`extend<T> T?`, `extend<T, E> (Outcome<T, E>)`) of
// an optional or outcome receiver, by value or through a view.
fn structural_receiver_owner<region r>(read context: Context<region r>, input: ValueType?): InherentOwner? {
    match input {
        present(ValueType.Optional(payload)) => {
            let present(payload_tid) = copy_payload_to_store_id(context.types.store, payload) else { return none }
            present(InherentOwner.Optional(payload_tid))
        },
        present(ValueType.Outcome(outcome)) => {
            let present(outcome_data) = context.types.store.find_outcome_data(outcome) else { return none }
            let outcome_tid = outcome_data.id()
            if context.types.store.outcome_parts(outcome_tid).is_none() { return none }
            present(InherentOwner.Outcome(outcome_tid))
        },
        present(ValueType.Store(tid)) => {
            let inner = store_unwrap_view(context, tid).0
            if let present(payload_tid) = context.types.store.optional_payload(inner) { return present(InherentOwner.Optional(payload_tid)) }
            if context.types.store.outcome_parts(inner).is_present() { return present(InherentOwner.Outcome(inner)) }
            none
        },
        _ => none
    }
}

// Text views and chars have native pattern lowering; do not infer the unsized Text identity
// as a by-value generic argument when the native operation already checks these patterns.
fn native_text_pattern<region r>(read context: Context<region r>, read body: Body, arguments: SyntaxNode, read spelling: [u8]): bool {
    if arguments.children.end - arguments.children.begin != 1u32 { return false }
    let search = read spelling == b"starts_with" || read spelling == b"ends_with" || read spelling == b"contains" ||
        read spelling == b"find" || read spelling == b"rfind" || read spelling == b"strip_prefix" ||
        read spelling == b"split"
    let trim = read spelling == b"trim_matches"
    if !search && !trim { return false }
    let parsed = read context.source.syntax
    var argument = ungroup(parsed, child(parsed, arguments, 0u32))
    while node(parsed, argument).kind.is(NodeKind.Unary) {
        let item = node(parsed, argument)
        let present(operation) = item.operation else { break }
        let span = parsed.tokens[operation as usize].span
        if read context.source.bytes[span.begin as usize..span.end as usize] != b"read" { break }
        argument = ungroup(parsed, child(parsed, item, 0u32))
    }
    let item = node(parsed, argument)
    let value = if item.kind.is(NodeKind.Text) {
        present(ValueType.Text(SliceBacking.Static))
    } else if item.kind.is(NodeKind.Character) {
        present(ValueType.Concrete(Scalar.Char))
    } else if item.kind.is(NodeKind.Name),
        let success(identifier) = capture name(context.source.bytes.as_slice(), parsed, item),
        let present(found) = context.resolve(body, identifier) {
        found.scalar
    } else if let present(fact) = checked_fact(body, argument) { fact.scalar } else { none }
    if let present(ValueType.Concrete(Scalar.Char)) = value { return true }
    if search, let present(actual) = value {
        if actual.is_text() { return true }
        if let ValueType.Store(tid) = actual { return store_is_text(context, tid) }
    }
    false
}

// A call of a member of `extend<T> T?` or `extend<T, E> (Outcome<T, E>)` (`value.map(f)`,
// `value.is_present_and(test)`): the receiver
// is moved, copied or lent as the member's receiver asks, and a member with its own generic
// parameters is specialized like a generic function call. A member not materialized yet is
// recorded as a demand for the checking loop.
fn structural_extension_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId, callee: SyntaxNode,
    member: SyntaxNode, base: NodeId, receiver_node: SyntaxNode, receiver_id: NodeId, operand: NodeId,
    read placed: CheckedPlace?, input: ValueType?, explicit: LoanMode?, arguments: SyntaxNode, owner: InherentOwner,
    reachable: bool, capturing: bool): ReceiverCall? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let member_name = try name(bytes, parsed, member)
    let present(declaration) = try inherent_method_declaration(context, owner, member, true) else {
        match owner {
            InherentOwner.Optional(payload) => {
                if has_generic_optional_extension_member(context.types.store, context.sources, context.declarations, payload, member_name) {
                    body.product_demand = present(ProductDemand.GenericOptionalMethod(payload, member_name, callee.span))
                    throw unsupported(callee.span)
                }
            },
            InherentOwner.Outcome(outcome) => {
                if has_generic_outcome_extension_member(context.types.store, context.sources, context.declarations, outcome, member_name) {
                    body.product_demand = present(ProductDemand.GenericOutcomeMethod(outcome, member_name, callee.span))
                    throw unsupported(callee.span)
                }
            },
            _ => {}
        }
        return none
    }
    let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
    let present(recv) = header.method_receiver else { return none }
    var value_receiver = false
    match recv.access {
        interfaces.Receiver.Take => {
            if explicit.is_present() {
                throw CheckError(CheckPhase.Ownership, receiver_node.span, "consuming method requires an owned receiver")
            }
            if value_is_owned(context, input) && placed.is_present() {
                let moved = try take_owned_place(context, mut body, base, base, reachable, true)
                if moved.is_none() { throw unsupported(receiver_node.span) }
            }
            value_receiver = true
        },
        interfaces.Receiver.Mut => {
            if let present(LoanMode.Shared) = explicit {
                throw CheckError(CheckPhase.Ownership, receiver_node.span, "mutable place required for mutable borrow or receiver")
            }
            let present(place) = placed.as_view() else {
                throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
            }
            try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Exclusive)
        },
        _ => {
            if let present(place) = placed.as_view() {
                try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared)
            } else {
                let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
            }
        }
    }
    if let present(signature) = header.generics.as_view() {
        let types = if callee.kind.is(NodeKind.GenericApply) { present(node(parsed, child(parsed, callee, 1u32))) } else { none }
        let value = try specialize_typed_call(context, mut body, NodeId(id.index), declaration, signature, types, arguments,
            reachable, capturing, false, none)
        body.record(id, Fact(value, none, none))
        return present(ReceiverCall.Checked(value))
    }
    let present(index) = context.declarations[declaration.module_index].definition_ids[declaration.index] else { return none }
    present(ReceiverCall.Resolve(present(FunctionId(declaration.module_index, index)), value_receiver))
}

// `value.into()` with no `into` of its own stands for the target's `From` witness (`extend<T, U: From<T>> T
// implements Into<U>`): the expected type names the target, and the receiver is moved into `from`.
fn blanket_into_call<region r>(read context: Context<region r>, mut body: Body, member: SyntaxNode, base: NodeId,
    receiver_node: SyntaxNode, read placed: CheckedPlace?, input: ValueType?,
    explicit: LoanMode?, arguments: SyntaxNode, source: Pointee, expected_value: ValueType?,
    reachable: bool): ReceiverCall? throws CheckError {
    if arguments.children.begin != arguments.children.end { return none }
    let bytes = context.source.bytes.as_slice()
    if read bytes[member.span.begin as usize..member.span.end as usize] != b"into" { return none }
    let target = match expected_value {
        present(ValueType.Product(p)) => interfaces.Target.Product(p),
        present(ValueType.Enumeration(e)) => interfaces.Target.Enumeration(e),
        present(ValueType.Concrete(s)) => interfaces.Target.Scalar(s),
        _ => { return none }
    }
    if let Pointee.Product(product) = source {
        if (try inherent_method_declaration(context, InherentOwner.Product(product), member, true)).is_present() { return none }
        if let interfaces.Target.Product(p) = target, p.is(product) { return none }
    }
    let present(core_root) = context.libraries.get(b"core".to_vec()) else { return none }
    let present(convert) = declared_module(context.sources, *core_root, b"convert".to_vec()) else { return none }
    let present(from_name) = context.declarations[convert.index].type_names.get(b"From".to_vec()) else { return none }
    let NominalType.Interface(contract) = *from_name else { return none }
    // Read before `supplied.push(source)`: the push moves the source for later ownership checks.
    let source_product = if let Pointee.Product(product) = source { present(product) } else { none }
    let source_enumeration = if let Pointee.Enumeration(enumeration) = source { present(enumeration) } else { none }
    var supplied = List<Pointee>()
    supplied.push(source)
    let table = read context.declarations[contract.module_index].interfaces
    let function = match capture table.select(contract.index, target, take supplied, b"from".to_vec(), member.span) {
        success(found) => found,
        failure(_) => {
            let present(found) = try generic_implementation_witness(context, mut body, target, b"from".to_vec(), member.span) else { return none }
            // The inherent `from` must take this source; another `From` implementation is not this conversion.
            let parameters = read context.declarations[found.module_index].functions[found.index].parameters
            if parameters.len() != 1usize { return none }
            let takes_source = if let present(product) = source_product {
                if let present(p) = context.types.store.product_of(parameters[0usize]) { p.is(product) } else { false }
            } else if let present(enumeration) = source_enumeration {
                if let present(e) = context.types.store.enumeration_of(parameters[0usize]) { e.is(enumeration) } else { false }
            } else { false }
            if !takes_source { return none }
            found
        }
    }
    if explicit.is_present() {
        throw CheckError(CheckPhase.Ownership, receiver_node.span, "consuming method requires an owned receiver")
    }
    if value_is_owned(context, input) && placed.is_present() {
        let moved = try take_owned_place(context, mut body, base, base, reachable, true)
        if moved.is_none() { throw unsupported(receiver_node.span) }
    }
    present(ReceiverCall.Resolve(present(function), true))
}

// `end.offset_from(start)` and its byte and unsigned forms: the distance between two pointers into one
// allocation, in elements of the pointee (or bytes). The element form requires the same pointer type.
fn pointer_distance_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId, callee: SyntaxNode,
    arguments: SyntaxNode, receiver_id: NodeId, input: ValueType?, read spelling: [u8], reachable: bool): ReceiverCall? throws CheckError {
    let parsed = read context.source.syntax
    try require_call_safety(true, body.unsafe_context, callee.span)
    let bytes_form = spelling.len() > 5usize && read spelling[0usize..5usize] == b"byte_"
    let unsigned = spelling.len() > 9usize && read spelling[spelling.len() - 9usize..spelling.len()] == b"_unsigned"
    let origin_id = child(parsed, arguments, 0u32)
    let origin = try expression(context, mut body, origin_id, reachable, false, false, input)
    if !bytes_form, let present(recv) = input {
        try require_value_type(context, mut body, origin, recv, node(parsed, origin_id).span)
    }
    let result = if origin.is_present() && input.is_present() {
        present(ValueType.Concrete(if unsigned { Scalar.Usize } else { Scalar.Isize }))
    } else { none }
    let flags: u8 = (if bytes_form { 1u8 } else { 0u8 }) | (if unsigned { 2u8 } else { 0u8 })
    body.record(id, Fact(result, present(Binding.Ext(56u8, flags, receiver_id, origin_id, NodeId(0u32))), none))
    present(ReceiverCall.Checked(result))
}

// The element type of a slice receiver value, for members of `extend<T> [T]`.
fn slice_receiver_element<region r>(read context: Context<region r>, actual: ValueType): TypeId? {
    match actual {
        ValueType.Array(array) => {
            let present(identity) = context.types.store.find_identity_named(Pointee.Scalar(array.element)) else { return none }
            present(identity.id())
        },
        ValueType.TrackedSlice(element, _) => {
            let present(pointee) = slice_element_to_pointee(element) else { return none }
            let present(identity) = context.types.store.find_identity_named(pointee) else { return none }
            present(identity.id())
        },
        ValueType.MutableBytes(_) => {
            let present(identity) = context.types.store.find_identity_named(Pointee.Scalar(Scalar.U8)) else { return none }
            present(identity.id())
        },
        ValueType.Store(tid) => {
            let (inner, viewed, _) = store_unwrap_view(context, tid)
            // An array unsizes to its slice, as each receiver step of the seed does.
            if let present((element, _)) = context.types.store.array_parts(inner) { return present(element) }
            // An unsized slice place such as `list[..]` is no view the call could pass.
            if !viewed { return none }
            context.types.store.slice_element(inner)
        },
        _ => none
    }
}

// The materialized member of `extend<T> [T]` named by `member` for slices of `element`. When the
// member exists but is not materialized yet, records the demand so the checking loop materializes it.
fn generic_slice_target<region r>(read context: Context<region r>, mut body: Body, callee: SyntaxNode, member: SyntaxNode,
    receiver_node: SyntaxNode, receiver_id: NodeId, value: ValueType, element: TypeId): FunctionId? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let member_name = try name(bytes, parsed, member)
    let present(method) = try inherent_method_declaration(context, InherentOwner.Slice(element), member, true) else {
        if has_generic_slice_extension_member(context.types.store, context.sources, context.declarations, element, member_name) {
            body.product_demand = present(ProductDemand.GenericSliceMethod(element, member_name, callee.span))
            throw unsupported(callee.span)
        }
        return none
    }
    let header = read context.declarations[method.module_index].function_headers[method.index]
    let present(receiver_access) = header.method_receiver else { return none }
    let writes = if let interfaces.Receiver.Mut = receiver_access.access { true } else { false }
    // A writable array binding lends a `mut [T]` view of itself.
    let writable_array = writes && (if let ValueType.Array(_) = value { true } else { false }) &&
        (if let present(place) = try checked_place(context, mut body, receiver_id) { place.target.writable } else { false })
    if writes && !writable_array && !is_mutable_slice_value(context, body, receiver_id, value) {
        throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
    }
    let present(index) = context.declarations[method.module_index].definition_ids[method.index] else { return none }
    present(FunctionId(method.module_index, index))
}

// The `Ext` 55 flag of a bitwise or ordering atomic read-modify-write.
fn scalar_atomic_mask_op(read spelling: [u8]): u8? {
    if read spelling == b"fetch_and" { present(10u8) } else if read spelling == b"fetch_or" { present(11u8) }
    else if read spelling == b"fetch_xor" { present(12u8) } else if read spelling == b"fetch_nand" { present(13u8) }
    else if read spelling == b"fetch_max" { present(14u8) } else if read spelling == b"fetch_min" { present(15u8) }
    else { none }
}

fn check_intrinsic_receiver<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    base: NodeId, operand: NodeId, read placed: CheckedPlace?, 
    receiver_id: NodeId, receiver_span: Span, member_span: Span, input: ValueType?,
    arguments: SyntaxNode, explicit: LoanMode?, atomic_method: bool, reachable: bool): ReceiverCall? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let spelling = read bytes[member_span.begin as usize..member_span.end as usize]
    if let present(ValueType.AtomicPlace(pointee)) = input {
        // Pointer mask operations take a usize mask and an ordering; their operands are checked
        // before the missing lowering is reported.
        if spelling == b"fetch_and" || spelling == b"fetch_or" || spelling == b"fetch_xor" {
            if let present(LoanMode.Exclusive) = explicit {
                throw CheckError(CheckPhase.Ownership, receiver_span, "atomic storage requires shared access")
            }
            if arguments.children.end - arguments.children.begin != 2u32 {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            let mask_id = child(parsed, arguments, 0u32)
            let mask = try expression(context, mut body, mask_id, reachable, false, false, present(ValueType.Concrete(Scalar.Usize)))
            try require_type(context.types.store, mut body, mask, ValueType.Concrete(Scalar.Usize), node(parsed, mask_id).span)
            let order_id = child(parsed, arguments, 1u32)
            let order = try expression(context, mut body, order_id, reachable && mask.is_present(), false, false, present(ValueType.AtomicOrdering))
            try require_type(context.types.store, mut body, order, ValueType.AtomicOrdering, node(parsed, order_id).span)
            throw unsupported(member_span)
        }
        if spelling != b"load" && spelling != b"compare_exchange" { throw unsupported(member_span) }
        if let present(LoanMode.Exclusive) = explicit {
            throw CheckError(CheckPhase.Ownership, receiver_span, "atomic storage requires shared access")
        }
        let exchange = spelling == b"compare_exchange"
        let count = if exchange { 4u32 } else { 1u32 }
        if arguments.children.end - arguments.children.begin != count {
            throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
        }
        let pointer = nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(pointee))
        var completes = true
        for index in 0u32..count {
            let operand = child(parsed, arguments, index)
            let span = node(parsed, operand).span
            let expected = if exchange && index < 2u32 { ValueType.Store(context.types.store.thin_pointer_id(pointer)) } else { ValueType.AtomicOrdering }
            let actual = try expression(context, mut body, operand, reachable && completes, false, false, present(expected))
            try require_type(context.types.store, mut body, actual, expected, span)
            if (!exchange || index == 3u32), let present(fact) = checked_fact(body, ungroup(parsed, operand)),
                let present(Binding.AtomicOrder(nylon_types.AtomicOrdering.Release | nylon_types.AtomicOrdering.AcqRel)) = fact.binding {
                let message = if exchange { "invalid failure ordering for compare-exchange" } else { "invalid ordering for atomic load" }
                throw CheckError(CheckPhase.Type, span, message)
            }
            completes = completes && actual.is_present()
        }
        let result = if completes {
            if exchange {
                let payload = context.types.store.effect_thin_pointer(pointer)
                present(ValueType.Outcome(OutcomeType(payload, payload)))
            } else { present(ValueType.Store(context.types.store.thin_pointer_id(pointer))) }
        } else { none }
        let operand = ungroup(parsed, receiver_id)
        let binding = if exchange { Binding.AtomicCompareExchange(operand) } else { Binding.AtomicLoad(operand) }
        body.record(id, Fact(result, present(binding), none))
        return present(ReceiverCall.Checked(result))
    }
    let atomic_sc: Scalar? = if atomic_method, let present(in_val) = input {
        if let present(sc) = value_scalar(context, mut body, in_val),
            (sc.is(Scalar.Bool) || (sc.integer_width() != 0u32 && sc.integer_width() <= 64u32)) {
            present(sc)
        } else {
            let atomic_prod = match in_val {
                ValueType.Product(p) | ValueType.ReadProduct(p) => present(p),
                ValueType.Store(tid) => store_product_id(context, store_unwrap_view(context, tid).0),
                _ => none
            }
            if let present(p) = atomic_prod,
                let present(core_root) = context.libraries.get(b"core".to_vec()),
                let present(sync_mod) = declared_module(context.sources, *core_root, b"sync".to_vec()),
                let present(atomic_mod) = declared_module(context.sources, sync_mod.index, b"atomic".to_vec()),
                p.module_index == atomic_mod.index {
                let pname = context.declarations[p.module_index].products[p.index].name.as_slice()
                if pname == b"AtomicBool" { present(Scalar.Bool) }
                else if pname == b"AtomicI8" { present(Scalar.I8) }
                else if pname == b"AtomicU8" { present(Scalar.U8) }
                else if pname == b"AtomicI16" { present(Scalar.I16) }
                else if pname == b"AtomicU16" { present(Scalar.U16) }
                else if pname == b"AtomicI32" { present(Scalar.I32) }
                else if pname == b"AtomicU32" { present(Scalar.U32) }
                else if pname == b"AtomicI64" { present(Scalar.I64) }
                else if pname == b"AtomicU64" { present(Scalar.U64) }
                else if pname == b"AtomicIsize" { present(Scalar.Isize) }
                else if pname == b"AtomicUsize" { present(Scalar.Usize) }
                else { none }
            } else { none }
        }
    } else { none }
    if let present(sc) = atomic_sc {
        let arg_count = arguments.children.end - arguments.children.begin
        let operand = ungroup(parsed, receiver_id)
        if let present(place) = placed.as_view() {
            if place.path.root.parameter {
                let _ = body.addressed_parameters.insert(place.path.root.index + 0usize)
            } else {
                let _ = body.addressed_locals.insert(place.path.root.index + 0usize)
            }
        } else if let present(rf) = checked_fact(body, operand) {
            match rf.binding {
                present(Binding.Local(slot)) => { let _ = body.addressed_locals.insert(slot + 0usize) },
                present(Binding.Parameter(idx)) => { let _ = body.addressed_parameters.insert(idx + 0usize) },
                _ => {}
            }
        }
        // Only a boolean atomic has a logical complement.
        if spelling == b"fetch_not" && !sc.is(Scalar.Bool) {
            throw CheckError(CheckPhase.Type, node(parsed, id).span, "invalid primitive operation or operand types")
        }
        if spelling == b"as_ptr" && arg_count == 0u32 {
            let pointer = nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(sc))
            let result = present(ValueType.Store(context.types.store.thin_pointer_id(pointer)))
            body.record(id, Fact(result, present(Binding.Ext(55u8, 17u8, operand, NodeId(0u32), NodeId(0u32))), none))
            return present(ReceiverCall.Checked(result))
        }
        if spelling == b"fetch_not" {
            if arg_count != 1u32 {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            let order_id = child(parsed, arguments, 0u32)
            let order_val = try expression(context, mut body, order_id, reachable, false, false, present(ValueType.AtomicOrdering))
            try require_type(context.types.store, mut body, order_val, ValueType.AtomicOrdering, node(parsed, order_id).span)
            let result = if order_val.is_present() { present(ValueType.Concrete(Scalar.Bool)) } else { none }
            body.record(id, Fact(result, present(Binding.Ext(55u8, 16u8, operand, order_id, NodeId(0u32))), none))
            return present(ReceiverCall.Checked(result))
        }
        if spelling == b"load" {
            if arg_count != 1u32 {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            let order_id = child(parsed, arguments, 0u32)
            let order_val = try expression(context, mut body, order_id, reachable, false, false, present(ValueType.AtomicOrdering))
            try require_type(context.types.store, mut body, order_val, ValueType.AtomicOrdering, node(parsed, order_id).span)
            if let present(of) = checked_fact(body, ungroup(parsed, order_id)),
                let present(Binding.AtomicOrder(nylon_types.AtomicOrdering.Release | nylon_types.AtomicOrdering.AcqRel)) = of.binding {
                throw CheckError(CheckPhase.Type, node(parsed, order_id).span, "invalid ordering for atomic load")
            }
            let result = if order_val.is_present() { present(ValueType.Concrete(sc)) } else { none }
            body.record(id, Fact(result, present(Binding.Ext(55u8, 0u8, operand, order_id, NodeId(0u32))), none))
            return present(ReceiverCall.Checked(result))
        }
        if spelling == b"store" || spelling == b"fetch_add" || spelling == b"fetch_sub" || spelling == b"swap" ||
            scalar_atomic_mask_op(spelling).is_present() {
            if arg_count != 2u32 {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            let val_id = child(parsed, arguments, 0u32)
            let order_id = child(parsed, arguments, 1u32)
            let val_actual = try expression(context, mut body, val_id, reachable, false, false, present(ValueType.Concrete(sc)))
            try require_value_type(context, mut body, val_actual, ValueType.Concrete(sc), node(parsed, val_id).span)
            let order_val = try expression(context, mut body, order_id, reachable && val_actual.is_present(), false, false, present(ValueType.AtomicOrdering))
            try require_value_type(context, mut body, order_val, ValueType.AtomicOrdering, node(parsed, order_id).span)
            if spelling == b"store", let present(of) = checked_fact(body, ungroup(parsed, order_id)),
                let present(Binding.AtomicOrder(nylon_types.AtomicOrdering.Acquire | nylon_types.AtomicOrdering.AcqRel)) = of.binding {
                throw CheckError(CheckPhase.Type, node(parsed, order_id).span, "invalid ordering for atomic store")
            }
            let op_flag: u8 = if spelling == b"store" { 1u8 }
                else if spelling == b"fetch_add" { 2u8 }
                else if spelling == b"fetch_sub" { 3u8 }
                else if let present(op) = scalar_atomic_mask_op(spelling) { op }
                else { 4u8 }
            let result = if val_actual.is_present() && order_val.is_present() {
                present(ValueType.Concrete(if op_flag == 1u8 { Scalar.Unit } else { sc }))
            } else { none }
            body.record(id, Fact(result, present(Binding.Ext(55u8, op_flag, operand, val_id, order_id)), none))
            return present(ReceiverCall.Checked(result))
        }
        if spelling == b"compare_exchange" || spelling == b"compare_exchange_weak" {
            if arg_count != 4u32 {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            var completes = true
            for index in 0u32..4u32 {
                let arg_id = child(parsed, arguments, index)
                let arg_span = node(parsed, arg_id).span
                let expected = if index < 2u32 { ValueType.Concrete(sc) } else { ValueType.AtomicOrdering }
                let actual = try expression(context, mut body, arg_id, reachable && completes, false, false, present(expected))
                try require_type(context.types.store, mut body, actual, expected, arg_span)
                if index == 3u32, let present(of) = checked_fact(body, ungroup(parsed, arg_id)),
                    let present(Binding.AtomicOrder(nylon_types.AtomicOrdering.Release | nylon_types.AtomicOrdering.AcqRel)) = of.binding {
                    throw CheckError(CheckPhase.Type, arg_span, "invalid failure ordering for compare-exchange")
                }
                completes = completes && actual.is_present()
            }
            let result = if completes {
                let payload = EffectPayload.Value(nylon_types.CopyPayload.Scalar(sc))
                present(ValueType.Outcome(OutcomeType(payload, payload)))
            } else { none }
            body.record(id, Fact(result, present(Binding.Ext(55u8, 5u8, operand, NodeId(0u32), NodeId(0u32))), none))
            return present(ReceiverCall.Checked(result))
        }
    }
    // `or_panic("message")` unwraps like `or_panic()`; the message only names the failure.
    if spelling == b"or_panic" && arguments.children.end - arguments.children.begin == 1u32 {
        let unwrap_payload: (ValueType, bool)? = match input {
            present(ValueType.Optional(payload)) =>
                present((ValueType.from_data(context.types.store, context.types.store.copy_value_type(payload)), true)),
            present(ValueType.Outcome(outcome)) =>
                present((ValueType.from_data(context.types.store, context.types.store.effect_value_type(outcome.ok)), false)),
            present(ValueType.Store(tid)) => {
                let (inner_tid, _, _) = store_unwrap_view(context, tid)
                if let present(pay_tid) = context.types.store.optional_payload(inner_tid) {
                    present((store_value_type(context, pay_tid), true))
                } else if let present((ok_tid, _)) = context.types.store.outcome_parts(inner_tid) {
                    present((store_value_type(context, ok_tid), false))
                } else { none }
            },
            _ => none
        }
        if let present((unwrapped, is_optional)) = unwrap_payload {
            let message_id = child(parsed, arguments, 0u32)
            let message = try expression(context, mut body, message_id, reachable, false, false, none)
            let result = if message.is_present() { present(unwrapped) } else { none }
            let unwrap = if is_optional { Binding.OptionalUnwrap(receiver_id) } else { Binding.OutcomeUnwrap(receiver_id) }
            body.record(id, Fact(result, present(unwrap), none))
            return present(ReceiverCall.Checked(result))
        }
    }
    if let present(ValueType.Optional(payload)) = input {
        if arguments.children.begin == arguments.children.end {
            if spelling == b"is_present" || spelling == b"is_none" {
                let result = present(ValueType.Concrete(Scalar.Bool))
                let rnode = node(parsed, ungroup(parsed, receiver_id))
                let check_bind = if rnode.kind.is(NodeKind.Field),
                    let nylon_types.CopyPayload.Product(pp) = payload,
                    !context.declarations[pp.module_index].products[pp.index].copyable,
                    let present(rf) = checked_fact(body, ungroup(parsed, receiver_id)),
                    let present(Binding.Project(_, member) | Binding.ProjectPlace(_, member) | Binding.LoadField(_, member)) = rf.binding {
                    present(Binding.Ext(28u8, (spelling == b"is_present") as u8, child(parsed, rnode, 0u32), receiver_id, NodeId(member as u32)))
                } else {
                    // Testing the tag of an owned optional field reads it in place, as `read x.field` does.
                    if rnode.kind.is(NodeKind.Field) && value_is_owned(context, input) {
                        let _ = try expression(context, mut body, receiver_id, reachable, false, false, none, false, false, true)
                    }
                    present(Binding.OptionalCheck(receiver_id, spelling == b"is_present"))
                }
                body.record(id, Fact(result, check_bind, none))
                return present(ReceiverCall.Checked(result))
            }
            if spelling == b"clone" {
                if !value_is_owned(context, input) {
                    body.record(id, Fact(input, present(Binding.Ext(3u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                    return present(ReceiverCall.Checked(input))
                }
                if let nylon_types.CopyPayload.Product(pp) = payload {
                    if let present(d) = context.declarations[pp.module_index].inherent_methods.get((0u8, pp.index, b"clone".to_vec())),
                        let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                        let clone_fn = FunctionId(d.module_index, fi)
                        body.record(id, Fact(input, present(Binding.OptionalClone(receiver_id, clone_fn)), none))
                        return present(ReceiverCall.Checked(input))
                    } else if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                        context.libraries, pp, b"clone".to_vec(), false) {
                        body.product_demand = present(ProductDemand.GenericMethod(pp, b"clone".to_vec(), receiver_span))
                        throw unsupported(receiver_span)
                    }
                }
            }
            if spelling == b"or_panic" {
                let result = present(ValueType.from_data(context.types.store, context.types.store.copy_value_type(payload)))
                body.record(id, Fact(result, present(Binding.OptionalUnwrap(receiver_id)), none))
                return present(ReceiverCall.Checked(result))
            }
            if spelling == b"`take`" || spelling == b"take" || spelling == b"take_value" {
                if let present(place) = placed.as_view() {
                    if !place.path.root.parameter && place.path.fields.is_empty() && !place.target.writable {
                        throw CheckError(CheckPhase.Ownership, receiver_span, "mut view requires a mutable place")
                    }
                    try loan_place(mut body, place, base, operand, receiver_span, reachable, LoanMode.Exclusive, false)
                }
                let result = present(ValueType.Optional(payload))
                body.record(id, Fact(result, present(Binding.Ext(15u8, 6u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                return present(ReceiverCall.Checked(result))
            }
            if spelling == b"as_view" || spelling == b"as_mut" {
                if spelling == b"as_mut" {
                    if let nylon_types.CopyPayload.ReadProduct(_) | nylon_types.CopyPayload.ReadEnumeration(_) = payload {
                        throw CheckError(CheckPhase.Ownership, receiver_span, "mut view requires a mutable place")
                    }
                    if let present(place) = placed.as_view() {
                        try loan_place(mut body, place, base, operand, receiver_span, reachable, LoanMode.Exclusive, false)
                    } else {
                        var cur = ungroup(parsed, receiver_id)
                        while node(parsed, cur).kind.is(NodeKind.Field) || node(parsed, cur).kind.is(NodeKind.Group) {
                            cur = child(parsed, node(parsed, cur), 0u32)
                        }
                        let cn = node(parsed, cur)
                        if cn.kind.is(NodeKind.Index) {
                            let lender = indexed_loan_base(parsed, cur)
                            if let present(cplace) = try checked_place(context, mut body, lender) {
                                try loan_place(mut body, cplace, base, lender, receiver_span, reachable, LoanMode.Exclusive, false)
                            }
                        } else if !cn.kind.is(NodeKind.Unary) {
                            throw CheckError(CheckPhase.Ownership, receiver_span, "mut view requires a mutable place")
                        }
                    }
                }
                let view = if spelling == b"as_view" && context.owns_value(input), let nylon_types.CopyPayload.Product(product) = payload {
                    present(product)
                } else { none }
                let rnode = node(parsed, ungroup(parsed, receiver_id))
                // An owned optional enum in a list element is viewed in place.
                let enum_view = if spelling == b"as_view" && context.owns_value(input),
                    let nylon_types.CopyPayload.Enumeration(enumeration) = payload,
                    rnode.kind.is(NodeKind.Index) { present(enumeration) } else { none }
                let result = present(ValueType.Optional(if let present(product) = view {
                    nylon_types.CopyPayload.ReadProduct(product)
                } else if let present(enumeration) = enum_view {
                    nylon_types.CopyPayload.ReadEnumeration(enumeration)
                } else { payload }))
                let bind = if enum_view.is_present() {
                    present(Binding.Ext(27u8, 1u8, ungroup(parsed, receiver_id), NodeId(0u32), NodeId(0u32)))
                } else if rnode.kind.is(NodeKind.Field),
                    let nylon_types.CopyPayload.Product(_) = payload,
                    let present(rf) = checked_fact(body, ungroup(parsed, receiver_id)),
                    let present(Binding.Project(_, member) | Binding.ProjectPlace(_, member) | Binding.LoadField(_, member)) = rf.binding {
                    present(Binding.OptionalFieldCell(member, child(parsed, rnode, 0u32), receiver_id))
                } else if rnode.kind.is(NodeKind.Index),
                    let nylon_types.CopyPayload.Product(_) = payload {
                    present(Binding.Ext(27u8, 0u8, ungroup(parsed, receiver_id), NodeId(0u32), NodeId(0u32)))
                } else if view.is_present() {
                    present(Binding.Ext(15u8, 5u8, receiver_id, NodeId(0u32), NodeId(0u32)))
                } else {
                    present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32)))
                }
                body.record(id, Fact(result, bind, none))
                return present(ReceiverCall.Checked(result))
            }
        }
        if spelling == b"or" && arguments.children.end - arguments.children.begin == 1u32 {
            let expected_val = ValueType.from_data(context.types.store, context.types.store.copy_value_type(payload))
            let default_id = child(parsed, arguments, 0u32)
            let arg = try expression(context, mut body, default_id, reachable, false, false, present(expected_val))
            try require_value_type(context, mut body, arg, expected_val, node(parsed, default_id).span)
            let result = if arg.is_present() { present(expected_val) } else { none }
            body.record(id, Fact(result, present(Binding.OptionalOr(receiver_id, default_id)), none))
            return present(ReceiverCall.Checked(result))
        }
    }
    if let present(ValueType.Store(tid)) = input {
        let (inner_tid, is_view, is_mut_view) = store_unwrap_view(context, tid)
        if let present(pay_tid) = context.types.store.optional_payload(inner_tid) {
            let pay_val = store_value_type(context, pay_tid)
            if arguments.children.begin == arguments.children.end {
                if spelling == b"is_present" || spelling == b"is_none" {
                    let result = present(ValueType.Concrete(Scalar.Bool))
                    body.record(id, Fact(result, present(Binding.OptionalCheck(receiver_id, spelling == b"is_present")), none))
                    return present(ReceiverCall.Checked(result))
                }
                if spelling == b"clone" {
                    if !value_is_owned(context, present(ValueType.Store(inner_tid))) {
                        let res = present(ValueType.Store(inner_tid))
                        body.record(id, Fact(res, present(Binding.Ext(3u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                        return present(ReceiverCall.Checked(res))
                    }
                    if let present(pp) = store_product_id(context, pay_tid) {
                        if let present(d) = context.declarations[pp.module_index].inherent_methods.get((0u8, pp.index, b"clone".to_vec())),
                            let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                            let clone_fn = FunctionId(d.module_index, fi)
                            let res = present(ValueType.Store(inner_tid))
                            body.record(id, Fact(res, present(Binding.OptionalClone(receiver_id, clone_fn)), none))
                            return present(ReceiverCall.Checked(res))
                        } else if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                            context.libraries, pp, b"clone".to_vec(), false) {
                            body.product_demand = present(ProductDemand.GenericMethod(pp, b"clone".to_vec(), receiver_span))
                            throw unsupported(receiver_span)
                        }
                    }
                }
                if spelling == b"or_panic" {
                    let result = present(pay_val)
                    body.record(id, Fact(result, present(Binding.OptionalUnwrap(receiver_id)), none))
                    return present(ReceiverCall.Checked(result))
                }
                if spelling == b"`take`" || spelling == b"take" || spelling == b"take_value" {
                    if is_view && !is_mut_view {
                        throw CheckError(CheckPhase.Ownership, receiver_span, "mut view requires a mutable place")
                    }
                    if let present(place) = placed.as_view() {
                        if !place.path.root.parameter && place.path.fields.is_empty() && !place.target.writable {
                            throw CheckError(CheckPhase.Ownership, receiver_span, "mut view requires a mutable place")
                        }
                        try loan_place(mut body, place, base, operand, receiver_span, reachable, LoanMode.Exclusive, false)
                    }
                    let result = present(ValueType.Store(inner_tid))
                    body.record(id, Fact(result, present(Binding.Ext(15u8, 6u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                    return present(ReceiverCall.Checked(result))
                }
                if spelling == b"as_view" || spelling == b"as_mut" {
                    if spelling == b"as_mut" {
                        if is_view && !is_mut_view {
                            throw CheckError(CheckPhase.Ownership, receiver_span, "mut view requires a mutable place")
                        }
                        if let present(place) = placed.as_view() {
                            try loan_place(mut body, place, base, operand, receiver_span, reachable, LoanMode.Exclusive, false)
                        }
                    }
                    let result = present(ValueType.Store(inner_tid))
                    body.record(id, Fact(result, present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                    return present(ReceiverCall.Checked(result))
                }
            }
            if spelling == b"or" && arguments.children.end - arguments.children.begin == 1u32 {
                let default_id = child(parsed, arguments, 0u32)
                let arg = try expression(context, mut body, default_id, reachable, false, false, present(pay_val))
                try require_value_type(context, mut body, arg, pay_val, node(parsed, default_id).span)
                let result = if arg.is_present() { present(pay_val) } else { none }
                body.record(id, Fact(result, present(Binding.OptionalOr(receiver_id, default_id)), none))
                return present(ReceiverCall.Checked(result))
            }
        } else if let present((ok_tid, _)) = context.types.store.outcome_parts(inner_tid),
            arguments.children.begin == arguments.children.end {
            if spelling == b"or_panic" {
                let result = present(store_value_type(context, ok_tid))
                body.record(id, Fact(result, present(Binding.OutcomeUnwrap(receiver_id)), none))
                return present(ReceiverCall.Checked(result))
            }
            if spelling == b"is_success" || spelling == b"is_failure" {
                let result = present(ValueType.Concrete(Scalar.Bool))
                body.record(id, Fact(result, present(Binding.OutcomeCheck(receiver_id, spelling == b"is_success")), none))
                return present(ReceiverCall.Checked(result))
            }
        }
    }
    if let present(ValueType.ByteSlicePointer(bsp_acc)) = input,
        arguments.children.begin == arguments.children.end {
        if spelling == b"is_present" || spelling == b"is_none" {
            let result = present(ValueType.Concrete(Scalar.Bool))
            body.record(id, Fact(result, present(Binding.OptionalCheck(receiver_id, spelling == b"is_present")), none))
            return present(ReceiverCall.Checked(result))
        }
        if spelling == b"or_panic" {
            let result = present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous))
            body.record(id, Fact(result, present(Binding.OptionalUnwrap(receiver_id)), none))
            return present(ReceiverCall.Checked(result))
        }
        if spelling == b"`take`" || spelling == b"take" || spelling == b"take_value" {
            if let present(place) = placed.as_view() {
                if !place.path.root.parameter && place.path.fields.is_empty() && !place.target.writable {
                    throw CheckError(CheckPhase.Ownership, receiver_span, "mut view requires a mutable place")
                }
                try loan_place(mut body, place, base, operand, receiver_span, reachable, LoanMode.Exclusive, false)
            }
            body.record(id, Fact(input, present(Binding.Ext(15u8, 6u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return present(ReceiverCall.Checked(input))
        }
        if spelling == b"as_view" || spelling == b"as_mut" {
            if spelling == b"as_mut" {
                if let PointerAccess.Read = bsp_acc {
                    throw CheckError(CheckPhase.Ownership, receiver_span, "mut view requires a mutable place")
                }
                if let present(place) = placed.as_view() {
                    try loan_place(mut body, place, base, operand, receiver_span, reachable, LoanMode.Exclusive, false)
                }
            }
            body.record(id, Fact(input, present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return present(ReceiverCall.Checked(input))
        }
    }
    if let present(ValueType.Outcome(outcome)) = input,
        arguments.children.begin == arguments.children.end {
        if spelling == b"or_panic" {
            let result = present(ValueType.from_data(context.types.store, context.types.store.effect_value_type(outcome.ok)))
            body.record(id, Fact(result, present(Binding.OutcomeUnwrap(receiver_id)), none))
            return present(ReceiverCall.Checked(result))
        }
        if spelling == b"is_success" || spelling == b"is_failure" {
            let result = present(ValueType.Concrete(Scalar.Bool))
            body.record(id, Fact(result, present(Binding.OutcomeCheck(receiver_id, spelling == b"is_success")), none))
            return present(ReceiverCall.Checked(result))
        }
    }
    none
}

fn can_inline_sort_closure<region r>(read context: Context<region r>, closure_arg: NodeId, by_key: bool): bool {
    let parsed = read context.source.syntax
    let closure = node(parsed, ungroup(parsed, closure_arg))
    if !closure.kind.is(NodeKind.Closure) || closure.children.end - closure.children.begin != 3u32 { return false }
    if node(parsed, child(parsed, closure, 1u32)).kind.is(NodeKind.TypeEffect) { return false }
    let inputs = node(parsed, child(parsed, closure, 0u32))
    let expected_params = if by_key { 1u32 } else { 2u32 }
    if inputs.children.end - inputs.children.begin != expected_params { return false }
    let p0 = node(parsed, child(parsed, inputs, 0u32))
    if p0.children.end - p0.children.begin != 2u32 { return false }
    if !by_key {
        let p1 = node(parsed, child(parsed, inputs, 1u32))
        if p1.children.end - p1.children.begin != 2u32 { return false }
    }
    if by_key {
        let ret_ann = node(parsed, child(parsed, closure, 1u32))
        let success(Pointee.Scalar(key_scalar)) = capture product_pointee(context.sources, context.declarations, context.mounts, context.libraries, context.owner.module_index, none, ret_ann) else {
            return false
        }
        match key_scalar {
            Scalar.F32 | Scalar.F64 | Scalar.Never => { return false },
            _ => {}
        }
    }
    true
}

fn validate_sort_param_annotation<region r>(read context: Context<region r>, param: SyntaxNode, expected: Pointee): Unit throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    if let present(op) = param.operation {
        let sp = parsed.tokens[op as usize].span
        let mode = read bytes[sp.begin as usize..sp.end as usize]
        if mode == b"mut" || mode == b"take" {
            throw CheckError(CheckPhase.Type, param.span, "sort comparator parameter cannot be mutable")
        }
    }
    if param.children.end - param.children.begin != 2u32 { return }
    let ann = node(parsed, child(parsed, param, 1u32))
    let raw = if ann.kind.is(NodeKind.TypeBorrow) && ann.children.end - ann.children.begin >= 1u32 {
        if let present(op) = ann.operation {
            let sp = parsed.tokens[op as usize].span
            if read bytes[sp.begin as usize..sp.end as usize] == b"mut" {
                throw CheckError(CheckPhase.Type, ann.span, "sort comparator parameter cannot be mutable")
            }
        }
        node(parsed, child(parsed, ann, 0u32))
    } else { ann }
    if let success(actual_pt) = capture product_pointee(context.sources, context.declarations, context.mounts, context.libraries, context.owner.module_index, none, raw) {
        if actual_pt.identity_key() != expected.identity_key() {
            throw CheckError(CheckPhase.Type, ann.span, "sort comparator parameter type does not match slice element type")
        }
        return
    }
    let actual_dt = if let success(GenericArgument.Store(tid)) = capture super.super.generics.specialization.generic_call_argument(context, raw) {
        DataType.Store(tid)
    } else {
        try signature_type(context.types.store, context.sources, context.declarations, context.layouts,
            context.mounts, context.libraries, context.owner.module_index, raw, true, false, false, true)
    }
    let matches = match expected {
        Pointee.Scalar(s) => if let present(sc) = store_scalar(actual_dt.id()) { sc.is(s) } else { false },
        Pointee.Product(p) => if let present(ap) = context.types.store.product_of(actual_dt) { p.is(ap) } else { false },
        Pointee.Enumeration(e) => if let present(ae) = context.types.store.enumeration_of(actual_dt) { e.is(ae) } else { false },
        Pointee.Store(tid) => actual_dt.id().same(tid),
        _ => false
    }
    if !matches {
        throw CheckError(CheckPhase.Type, ann.span, "sort comparator parameter type does not match slice element type")
    }
}

internal fn check_sort_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    closure_arg: NodeId, known_elem: Pointee?, list: ProductId?, by_key: bool, stable: bool, reachable: bool,
    cached: bool = false): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let closure = node(parsed, ungroup(parsed, closure_arg))
    if !closure.kind.is(NodeKind.Closure) || closure.children.end - closure.children.begin != 3u32 ||
        node(parsed, child(parsed, closure, 1u32)).kind.is(NodeKind.TypeEffect) {
        let _ = try expression(context, mut body, closure_arg, reachable, false, false, none, false, false, true)
        throw CheckError(CheckPhase.Type, closure.span, "sort comparator must be a closure")
    }
    let inputs = node(parsed, child(parsed, closure, 0u32))
    let expected_params = if by_key { 1u32 } else { 2u32 }
    if inputs.children.end - inputs.children.begin != expected_params { throw unsupported(inputs.span) }
    let p0 = node(parsed, child(parsed, inputs, 0u32))
    if p0.children.end - p0.children.begin != 2u32 { throw unsupported(p0.span) }
    let elem_pt = if let present(pt) = known_elem {
        try validate_sort_param_annotation(context, p0, pt)
        pt
    } else {
        let ann0 = node(parsed, child(parsed, p0, 1u32))
        let raw0 = if ann0.kind.is(NodeKind.TypeBorrow) && ann0.children.end - ann0.children.begin >= 1u32 {
            node(parsed, child(parsed, ann0, 0u32))
        } else { ann0 }
        let pt = try product_pointee(context.sources, context.declarations, context.mounts, context.libraries, context.owner.module_index, none, raw0)
        try validate_sort_param_annotation(context, p0, pt)
        pt
    }
    let elem_vt = match elem_pt {
        Pointee.Scalar(s) => ValueType.Concrete(s),
        Pointee.Product(p) => ValueType.ReadProduct(p),
        Pointee.Enumeration(e) => ValueType.Enumeration(e),
        Pointee.Store(tid) => store_value_type(context, tid),
        _ => throw unsupported(closure.span)
    }
    let closure_body = child(parsed, closure, 2u32)
    let mark = body.shadows.len()
    let slot_a = body.local_count
    body.local_count += if by_key { 1usize } else { 2usize }
    let id0 = try name(bytes, parsed, node(parsed, child(parsed, p0, 0u32)))
    body.bind_local(take id0, super.super.Local(present(elem_vt), Binding.Local(slot_a), false))
    if !by_key {
        let p1 = node(parsed, child(parsed, inputs, 1u32))
        if p1.children.end - p1.children.begin != 2u32 { throw unsupported(p1.span) }
        try validate_sort_param_annotation(context, p1, elem_pt)
        let id1 = try name(bytes, parsed, node(parsed, child(parsed, p1, 0u32)))
        body.bind_local(take id1, super.super.Local(present(elem_vt), Binding.Local(slot_a + 1usize), false))
    }
    var key_scalar: Scalar? = none
    if by_key {
        let ret_ann = node(parsed, child(parsed, closure, 1u32))
        let key_pt = try product_pointee(context.sources, context.declarations, context.mounts, context.libraries, context.owner.module_index, none, ret_ann)
        let Pointee.Scalar(key_sc) = key_pt else { throw unsupported(ret_ann.span) }
        if cached { key_scalar = present(key_sc) }
        let exp_key = ValueType.Concrete(key_sc)
        let res_k = try expression(context, mut body, closure_body, reachable, false, false, present(exp_key))
        try require_value_type(context, mut body, res_k, exp_key, node(parsed, closure_body).span)
    } else {
        let present(core_root) = context.libraries.get(b"core".to_vec()) else { throw unsupported(closure.span) }
        let present(cmp_mod) = declared_module(context.sources, *core_root, b"cmp".to_vec()) else { throw unsupported(closure.span) }
        let present(found_ord) = context.declarations[cmp_mod.index].type_names.get(b"Ordering".to_vec()) else { throw unsupported(closure.span) }
        let NominalType.Enumeration(ord_id) = *found_ord else { throw unsupported(closure.span) }
        let ret_ann = node(parsed, child(parsed, closure, 1u32))
        let ret_matches = match capture product_pointee(context.sources, context.declarations, context.mounts, context.libraries, context.owner.module_index, none, ret_ann) {
            success(Pointee.Enumeration(ret_enum)) => ret_enum.is(ord_id),
            success(_) => false,
            failure(_) => match capture signature_type(context.types.store, context.sources, context.declarations, context.layouts,
                context.mounts, context.libraries, context.owner.module_index, ret_ann, true, false, false, true) {
                success(ret_dt) => if let present(ret_enum) = context.types.store.enumeration_of(ret_dt) { ret_enum.is(ord_id) } else { false },
                failure(err) => {
                    match err.phase {
                        CheckPhase.Feature => false,
                        _ => { throw err }
                    }
                }
            }
        }
        if !ret_matches {
            throw CheckError(CheckPhase.Type, ret_ann.span, "sort comparator must return Ordering")
        }
        let exp_ord = ValueType.Enumeration(ord_id)
        let res_o = try expression(context, mut body, closure_body, reachable, false, false, present(exp_ord))
        try require_value_type(context, mut body, res_o, exp_ord, node(parsed, closure_body).span)
    }
    body.restore_scope(mark)
    let res = present(ValueType.Concrete(Scalar.Unit))
    let (target_pt, is_list) = if let present(lp) = list { (Pointee.Product(lp), true) } else { (elem_pt, false) }
    body.record(id, Fact(res, present(Binding.SortSlice(closure_body, slot_a, target_pt, by_key, is_list, stable, key_scalar)), none))
    res
}

fn check_retain_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    closure_arg: NodeId, elem_pt: Pointee, product: ProductId, is_mut: bool, is_deque: bool,
    reachable: bool): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let closure = node(parsed, ungroup(parsed, closure_arg))
    if !closure.kind.is(NodeKind.Closure) || closure.children.end - closure.children.begin != 3u32 {
        let _ = try expression(context, mut body, closure_arg, reachable, false, false, none, false, false, true)
        throw CheckError(CheckPhase.Type, closure.span, "retain predicate must be a closure")
    }
    let inputs = node(parsed, child(parsed, closure, 0u32))
    if inputs.children.end - inputs.children.begin != 1u32 { throw unsupported(inputs.span) }
    let p0 = node(parsed, child(parsed, inputs, 0u32))
    if p0.children.begin == p0.children.end { throw unsupported(p0.span) }
    let elem_vt = match elem_pt {
        Pointee.Scalar(s) => ValueType.Concrete(s),
        Pointee.Product(p) => if is_mut { ValueType.Product(p) } else { ValueType.ReadProduct(p) },
        Pointee.Enumeration(e) => ValueType.Enumeration(e),
        Pointee.Store(tid) => store_value_type(context, tid),
        _ => throw unsupported(closure.span)
    }
    let closure_body = child(parsed, closure, 2u32)
    let mark = body.shadows.len()
    let slot_a = body.local_count
    body.local_count += 1usize
    let id0 = try name(bytes, parsed, node(parsed, child(parsed, p0, 0u32)))
    body.bind_local(take id0, super.super.Local(present(elem_vt), Binding.Local(slot_a), is_mut))
    let exp_bool = ValueType.Concrete(Scalar.Bool)
    let res_b = try expression(context, mut body, closure_body, reachable, false, false, present(exp_bool))
    try require_value_type(context, mut body, res_b, exp_bool, node(parsed, closure_body).span)
    body.restore_scope(mark)
    let res = present(ValueType.Concrete(Scalar.Unit))
    body.record(id, Fact(res, present(Binding.RetainCollection(closure_body, slot_a, Pointee.Product(product), is_mut, is_deque)), none))
    res
}

fn check_resize_with_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    callee_span: Span, n_arg: NodeId, closure_arg: NodeId, elem_pt: Pointee, product: ProductId,
    reachable: bool): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let n_val = try expression(context, mut body, n_arg, reachable, false, false, present(ValueType.Concrete(Scalar.Usize)))
    try require_value_type(context, mut body, n_val, ValueType.Concrete(Scalar.Usize), node(parsed, n_arg).span)
    let closure = node(parsed, ungroup(parsed, closure_arg))
    if !closure.kind.is(NodeKind.Closure) || closure.children.end - closure.children.begin != 3u32 {
        let _ = try expression(context, mut body, closure_arg, reachable, false, false, none, false, false, true)
        throw CheckError(CheckPhase.Type, closure.span, "resize_with generator must be a closure")
    }
    let inputs = node(parsed, child(parsed, closure, 0u32))
    if inputs.children.begin != inputs.children.end { throw unsupported(inputs.span) }
    let present(push_decl) = context.declarations[product.module_index].inherent_methods.get((0u8, product.index, b"push".to_vec())) else {
        body.product_demand = present(ProductDemand.GenericMethod(product, b"push".to_vec(), callee_span))
        throw unsupported(callee_span)
    }
    let present(push_idx) = context.declarations[push_decl.module_index].definition_ids[push_decl.index] else {
        body.product_demand = present(ProductDemand.GenericMethod(product, b"push".to_vec(), callee_span))
        throw unsupported(callee_span)
    }
    let push_fn = FunctionId(push_decl.module_index, push_idx)
    let elem_vt = ValueType.from_data(context.types.store, context.types.store.pointee_value_type(elem_pt))
    let closure_body = child(parsed, closure, 2u32)
    let res_v = try expression(context, mut body, closure_body, reachable, false, false, present(elem_vt))
    try require_value_type(context, mut body, res_v, elem_vt, node(parsed, closure_body).span)
    let res = present(ValueType.Concrete(Scalar.Unit))
    body.record(id, Fact(res, present(Binding.ResizeWith(n_arg, closure_body, product, elem_pt, push_fn)), none))
    res
}

fn check_partition_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    arguments: SyntaxNode, element: SliceElement, list: ProductId?, reachable: bool): ReceiverCall throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let (pointee, value) = match element {
        SliceElement.Byte => (Pointee.Scalar(Scalar.U8), ValueType.Concrete(Scalar.U8)),
        SliceElement.Scalar(scalar) => (Pointee.Scalar(scalar), ValueType.Concrete(scalar)),
        SliceElement.Product(product) => (Pointee.Product(product), ValueType.ReadProduct(product)),
        SliceElement.Enumeration(id) => (Pointee.Enumeration(id), ValueType.Enumeration(id)),
        SliceElement.Store(tid) => (Pointee.Store(tid), store_value_type(context, tid)),
        _ => { throw unsupported(arguments.span) }
    }
    let (parameter, predicate) = try partition_predicate(context, arguments, pointee)
    let mark = body.shadows.len()
    let slot = body.local_count
    body.local_count += 1usize
    let identifier = try name(bytes, parsed, node(parsed, parameter))
    body.bind_local(take identifier, super.super.Local(present(value), Binding.Local(slot), false))
    let result = try expression(context, mut body, predicate, reachable, false, false, present(ValueType.Concrete(Scalar.Bool)))
    try require_type(context.types.store, mut body, result, ValueType.Concrete(Scalar.Bool), node(parsed, predicate).span)
    body.restore_scope(mark)
    let res = present(ValueType.Concrete(Scalar.Usize))
    body.record(id, Fact(res, present(Binding.PartitionPoint(predicate, slot, list)), none))
    return ReceiverCall.Checked(res)
}

fn check_nominal_receiver<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    callee: SyntaxNode, arguments: SyntaxNode, member: SyntaxNode, base: NodeId,
    receiver_node: SyntaxNode, receiver_id: NodeId, operand: NodeId, read placed: CheckedPlace?,
    input: ValueType?, product: ProductId, sized: bool, explicit: LoanMode?, reachable: bool,
    capturing: bool, byte_view: bool): ReceiverCall throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let spelling = read bytes[member.span.begin as usize..member.span.end as usize]
    if spelling == b"partition_point",
        let present(application) = context.declarations[product.module_index].products[product.index].application.as_view(),
        !application.arguments.is_empty(), let present(pointee) = context.types.store.identity_pointee(application.arguments[0usize]),
        let present(element) = SliceElement.from_pointee(pointee),
        let present(alloc_root) = context.libraries.get(b"alloc".to_vec()),
        let present(vector) = declared_module(context.sources, *alloc_root, b"vec".to_vec()),
        vector.index == application.origin.module_index,
        context.declarations[vector.index].products[application.origin.index].name.as_slice() == b"List" {
        if let present(place) = placed.as_view() {
            try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared)
        } else {
            let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
        }
        let part_res = try check_partition_call(context, mut body, id, arguments, element, present(product), reachable)
        return part_res
    }
    if (spelling == b"sort_by" || spelling == b"sort_by_key" || spelling == b"sort_by_cached_key" || spelling == b"sort_unstable_by" || spelling == b"sort_unstable_by_key") && arguments.children.end - arguments.children.begin == 1u32,
        can_inline_sort_closure(context, child(parsed, arguments, 0u32), spelling == b"sort_by_key" || spelling == b"sort_by_cached_key" || spelling == b"sort_unstable_by_key"),
        let present(application) = context.declarations[product.module_index].products[product.index].application.as_view(),
        !application.arguments.is_empty(), let present(pointee) = context.types.store.identity_pointee(application.arguments[0usize]),
        let present(alloc_root) = context.libraries.get(b"alloc".to_vec()),
        let present(vector) = declared_module(context.sources, *alloc_root, b"vec".to_vec()),
        vector.index == application.origin.module_index,
        context.declarations[vector.index].products[application.origin.index].name.as_slice() == b"List" {
        if let present(place) = placed.as_view() {
            try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Exclusive)
        } else {
            let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
        }
        let sort_res = try check_sort_call(context, mut body, id, child(parsed, arguments, 0u32), present(pointee), present(product),
            spelling == b"sort_by_key" || spelling == b"sort_by_cached_key" || spelling == b"sort_unstable_by_key",
            spelling == b"sort_by" || spelling == b"sort_by_key" || spelling == b"sort_by_cached_key", reachable,
            spelling == b"sort_by_cached_key")
        return ReceiverCall.Checked(sort_res)
    }
    if (spelling == b"retain" || spelling == b"retain_mut") && arguments.children.end - arguments.children.begin == 1u32,
        let present(application) = context.declarations[product.module_index].products[product.index].application.as_view(),
        !application.arguments.is_empty(), let present(pointee) = context.types.store.identity_pointee(application.arguments[0usize]),
        let present(alloc_root) = context.libraries.get(b"alloc".to_vec()),
        let present(vec_mod) = declared_module(context.sources, *alloc_root, b"vec".to_vec()),
        let present(deq_mod) = declared_module(context.sources, *alloc_root, b"vec_deque".to_vec()),
        (vec_mod.index == application.origin.module_index &&
            context.declarations[vec_mod.index].products[application.origin.index].name.as_slice() == b"List") ||
        (deq_mod.index == application.origin.module_index &&
            context.declarations[deq_mod.index].products[application.origin.index].name.as_slice() == b"Deque") {
        let is_deque = deq_mod.index == application.origin.module_index
        if let present(place) = placed.as_view() {
            try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Exclusive)
        } else {
            let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
        }
        let ret_res = try check_retain_call(context, mut body, id, child(parsed, arguments, 0u32), pointee, product,
            spelling == b"retain_mut", is_deque, reachable)
        return ReceiverCall.Checked(ret_res)
    }
    if spelling == b"resize_with" && arguments.children.end - arguments.children.begin == 2u32,
        let present(application) = context.declarations[product.module_index].products[product.index].application.as_view(),
        !application.arguments.is_empty(), let present(pointee) = context.types.store.identity_pointee(application.arguments[0usize]),
        let present(alloc_root) = context.libraries.get(b"alloc".to_vec()),
        let present(vec_mod) = declared_module(context.sources, *alloc_root, b"vec".to_vec()),
        vec_mod.index == application.origin.module_index,
        context.declarations[vec_mod.index].products[application.origin.index].name.as_slice() == b"List" {
        if let present(place) = placed.as_view() {
            try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Exclusive)
        } else {
            let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
        }
        let rw_res = try check_resize_with_call(context, mut body, id, callee.span,
            child(parsed, arguments, 0u32), child(parsed, arguments, 1u32), pointee, product, reachable)
        return ReceiverCall.Checked(rw_res)
    }
    if spelling == b"as_mut_slice" && arguments.children.begin == arguments.children.end,
        let present(application) = context.declarations[product.module_index].products[product.index].application.as_view(),
        !application.arguments.is_empty(), let present(pointee) = context.types.store.identity_pointee(application.arguments[0usize]),
        let present(element) = SliceElement.from_pointee(pointee),
        !(if let SliceElement.Byte = element { true } else { false }),
        let present(alloc_root) = context.libraries.get(b"alloc".to_vec()),
        let present(vector) = declared_module(context.sources, *alloc_root, b"vec".to_vec()),
        vector.index == application.origin.module_index,
        context.owner.module_index != vector.index,
        context.declarations[vector.index].products[application.origin.index].name.as_slice() == b"List" {
        if let present(place) = placed.as_view() {
            try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Exclusive)
        } else {
            let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
        }
        let res = present(ValueType.TrackedSlice(element, SliceBacking.Anonymous))
        let _ = body.mut_slice_nodes.insert(id.index + 0u32)
        body.record(id, Fact(res, present(Binding.Ext(39u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
        return ReceiverCall.Checked(res)
    }
    var value_receiver = false
    if let present(place) = placed.as_view(), place.path.root.parameter && place.path.root.index == 0usize &&
        place.path.fields.is_empty(),
        let present(binding) = context.declarations[context.owner.module_index].interface_defaults.get(context.owner.index) {
        let definition = binding.0
        let witness = binding.1
        let inherent_target = try inherent_instance_target(context, InherentOwner.Product(product), member)
        let no_inherent = inherent_target.is_none()
        if context.declarations[definition.module_index].interfaces.abstract_methods(definition.index).contains_key(spelling.to_vec()) &&
            context.declarations[definition.module_index].interfaces.witness_method(witness, spelling.to_vec()).is_none() &&
            no_inherent &&
            has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                context.libraries, product, spelling.to_vec(), false) {
            body.product_demand = present(ProductDemand.GenericMethod(product, spelling.to_vec(), callee.span))
            throw unsupported(callee.span)
        }
    }
    let bound = if let present(place) = placed.as_view() {
        if let present(target) = try default_witness_method(context, place, member) { present(target) }
        else { try bound_instance_method(context, place, product, member) }
    } else { none }
    let returned_view = if let present(place) = placed.as_view() {
        !place.path.root.parameter && body.receiver_loan_locals.contains(place.path.root.index)
    } else { false }
    let inherent = if bound.is_none() {
        if let present(info) = context.declarations[product.module_index].coroutines.get(product.index),
            spelling == b"poll" {
            present(info.0)
        } else if spelling == b"iter" && arguments.children.begin == arguments.children.end && callee.kind.is(NodeKind.Field),
            let present(view) = try list_iter_as_slice(context, mut body, product, callee.span) {
            present(view)
        } else if spelling == b"hash_one" && arguments.children.end - arguments.children.begin == 1u32,
            let present(mangled) = take {
                let a0 = child(parsed, arguments, 0u32)
                let a0n = node(parsed, a0)
                if a0n.kind.is(NodeKind.Name),
                    let success(a0sp) = take capture name(bytes, parsed, a0n),
                    let present(a0res) = context.resolve(body, a0sp),
                    let present(a0vt) = a0res.scalar {
                    encode_hash_type(a0vt)
                } else if !context.type_arguments.is_empty() {
                    let ga0 = context.type_arguments[0usize]
                    let vt0 = if let GenericArgument.Store(tid) = ga0 {
                        identity_to_value_type(context, TypeIdentity.Store(tid))
                    } else { none }
                    if let present(v) = vt0 { encode_hash_type(v) } else { none }
                } else { none }
            } {
            if let present(d) = context.declarations[product.module_index].inherent_methods.get((0u8, product.index, mangled.as_slice().to_vec())),
                let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                present(FunctionId(d.module_index, fi))
            } else {
                body.product_demand = present(ProductDemand.GenericMethod(product, mangled.as_slice().to_vec(), callee.span))
                throw unsupported(callee.span)
            }
        } else if spelling == b"hash" && arguments.children.end - arguments.children.begin == 1u32,
            let a0 = child(parsed, arguments, 0u32),
            let a0_inner = if node(parsed, a0).kind.is(NodeKind.Unary) { child(parsed, node(parsed, a0), 0u32) } else { a0 },
            let a0n = node(parsed, a0_inner), a0n.kind.is(NodeKind.Name),
            let success(a0sp) = take capture name(bytes, parsed, a0n),
            let present(a0res) = context.resolve(body, a0sp),
            let present(h_prod) = match a0res.scalar {
                present(ValueType.Product(p)) => present(p),
                present(ValueType.ReadProduct(p)) => present(p),
                present(ValueType.Store(tid)) => store_product_id(context, store_unwrap_view(context, tid).0),
                _ => none
            } {
            var hm = b"hash$p$".to_vec()
            append_usize_decimal(mut hm, h_prod.module_index)
            hm.push(b'_')
            append_usize_decimal(mut hm, h_prod.index)
            if let present(d) = context.declarations[product.module_index].inherent_methods.get((0u8, product.index, hm.as_slice().to_vec())),
                let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                present(FunctionId(d.module_index, fi))
            } else if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                context.libraries, product, b"hash".to_vec(), false) {
                body.product_demand = present(ProductDemand.GenericMethod(product, take hm, callee.span))
                throw unsupported(callee.span)
            } else {
                // Structural hashing feeds every field through `write(bytes)` so each
                // scalar keeps its own width, exactly as the library `Hash` impls do.
                let wname = b"write".to_vec()
                let hash_mod = if let present(core_root) = context.libraries.get(b"core".to_vec()),
                    let present(hm_mod) = declared_module(context.sources, *core_root, b"hash".to_vec()) { present(hm_mod.index) } else { none }
                let wf = if let present(d) = context.declarations[h_prod.module_index].inherent_methods.get((0u8, h_prod.index, wname.as_slice().to_vec())),
                    let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                    present(FunctionId(d.module_index, fi))
                } else if let success(present(interfaces.InstanceMethod.Concrete(t))) = capture context.declarations[context.owner.module_index].interfaces.safe_instance_method(h_prod, wname.as_slice().to_vec(), member.span, true) {
                    present(t)
                } else if let present(hmi) = hash_mod,
                    let success(present(interfaces.InstanceMethod.Concrete(t))) = capture context.declarations[hmi].interfaces.safe_instance_method(h_prod, wname.as_slice().to_vec(), member.span, true) {
                    present(t)
                } else if let success(present(interfaces.InstanceMethod.Concrete(t))) = capture context.declarations[h_prod.module_index].interfaces.safe_instance_method(h_prod, wname.as_slice().to_vec(), member.span, true) {
                    present(t)
                } else { none }
                if let present(target_fn) = wf {
                    let _ = try place_argument(context, mut body, a0, reachable, false)
                    let res = present(ValueType.Concrete(Scalar.Unit))
                    body.record(id, Fact(res, present(Binding.HashWrite(target_fn, receiver_id, a0_inner)), none))
                    return ReceiverCall.Checked(res)
                }
                try inherent_instance_target(context, InherentOwner.Product(product), member)
            }
        } else if spelling == b"write_to" && arguments.children.end - arguments.children.begin == 1u32,
            let a0 = ungroup(parsed, child(parsed, arguments, 0u32)),
            let a0_inner = if node(parsed, a0).kind.is(NodeKind.Unary) { child(parsed, node(parsed, a0), 0u32) } else { a0 },
            let present(w_prod) = {
                let a0n = node(parsed, ungroup(parsed, a0_inner))
                let w_val = if a0n.kind.is(NodeKind.Name),
                    let success(a0sp) = take capture name(bytes, parsed, a0n),
                    let present(a0res) = context.resolve(body, a0sp) {
                    a0res.scalar
                } else if let success(present(pl)) = take capture checked_place(context, mut body, a0_inner) {
                    pl.target.scalar
                } else { none }
                match w_val {
                    present(ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.RegionProduct(p, _)) => present(p),
                    present(ValueType.Store(tid)) => {
                        let (inner, _, _) = store_unwrap_view(context, tid)
                        if let present(p) = store_product_id(context, inner) { present(p) }
                        else if let present((pt_tid, _)) = context.types.store.pointee_of(inner) { store_product_id(context, pt_tid) }
                        else { none }
                    },
                    _ => none
                }
            } {
            var wm = b"write_to$p$".to_vec()
            append_usize_decimal(mut wm, w_prod.module_index)
            wm.push(b'_')
            append_usize_decimal(mut wm, w_prod.index)
            if let present(d) = context.declarations[product.module_index].inherent_methods.get((0u8, product.index, wm.as_slice().to_vec())),
                let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                present(FunctionId(d.module_index, fi))
            } else if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                context.libraries, product, b"write_to".to_vec(), false) {
                body.product_demand = present(ProductDemand.GenericMethod(product, take wm, callee.span))
                throw unsupported(callee.span)
            } else {
                try inherent_instance_target(context, InherentOwner.Product(product), member)
            }
        } else { try inherent_instance_target(context, InherentOwner.Product(product), member) }
    } else { bound }
    let regional_witness = if inherent.is_none() &&
        (spelling == b"fill_buf" && context.declarations[product.module_index].products[product.index].name.as_slice() == b"SliceReader" ||
        spelling == b"next" &&
        context.declarations[product.module_index].products[product.index].name.as_slice() == b"TextParts"),
        let present(root) = context.libraries.get(if spelling == b"next" { b"core".to_vec() } else { b"std".to_vec() }),
        let present(defining_module) = declared_module(context.sources, *root, if spelling == b"next" { b"iter".to_vec() } else { b"io".to_vec() }),
        let present(nominal) = context.declarations[defining_module.index].type_names.get(if spelling == b"next" { b"Iterator".to_vec() } else { b"BufRead".to_vec() }),
        let NominalType.Interface(contract) = *nominal {
        let table = read context.declarations[contract.module_index].interfaces
        let success(instance) = capture table.read_instance(contract.index, product, callee.span) else {
            body.product_demand = present(ProductDemand.RegionalWitness(contract, product, callee.span))
            throw unsupported(callee.span)
        }
        let present(next) = table.witness_method(instance, spelling.to_vec()) else { throw unsupported(callee.span) }
        present(interfaces.InstanceMethod.Concrete(next))
    } else { none }
    let witness: (usize, interfaces.InstanceMethod)? = if let present(rw) = regional_witness {
        present((context.owner.module_index, rw))
    } else if inherent.is_none() {
        let mname = try name(bytes, parsed, member)
        let w0 = try context.declarations[context.owner.module_index].interfaces.safe_instance_method(
            product, mname.as_slice().to_vec(), member.span, !returned_view)
        if let present(w0_m) = w0 { present((context.owner.module_index, w0_m)) }
        else if product.module_index != context.owner.module_index,
            let present(w1) = try context.declarations[product.module_index].interfaces.safe_instance_method(
                product, mname.as_slice().to_vec(), member.span, !returned_view) {
            present((product.module_index, w1))
        } else {
            var found_w: (usize, interfaces.InstanceMethod)? = none
            for mod_i in 0usize..context.declarations.len() {
                if mod_i == context.owner.module_index || mod_i == product.module_index { continue }
                if let present(wm) = try context.declarations[mod_i].interfaces.safe_instance_method(
                    product, mname.as_slice().to_vec(), member.span, !returned_view) {
                    if found_w.is_present() {
                        throw CheckError(CheckPhase.Type, member.span, "receiver method is ambiguous across interfaces")
                    }
                    found_w = present((mod_i, wm))
                }
            }
            found_w
        }
    } else { none }
    if let present((witness_mod, interfaces.InstanceMethod.Generic(declaration, definition, instance_index))) = witness {
        if explicit.is_present() { throw unsupported(receiver_node.span) }
        let result = try specialize_consuming_method(context, mut body, id, declaration,
            interfaces.InterfaceId(witness_mod, definition), instance_index,
            product, base, placed.is_none(), arguments, reachable)
        return ReceiverCall.Checked(finish_expression(mut body, id, result, none, byte_view))
    }
    let selected = if let present((_, interfaces.InstanceMethod.Concrete(target))) = witness {
        present(target)
    } else { inherent }
    let present(target) = selected else {
        if let present(decl) = try inherent_method_declaration(context, InherentOwner.Product(product), member, true),
            let present(gen) = context.declarations[decl.module_index].function_headers[decl.index].generics.as_view(),
            gen.implicit_read, !body.required_constant {
            let reads = if let present(mr) = context.declarations[decl.module_index].function_headers[decl.index].method_receiver {
                match mr.access { interfaces.Receiver.Mut => false, _ => true }
            } else { true }
            let mode = explicit.or(if reads { LoanMode.Shared } else { LoanMode.Reserved })
            if let present(place) = placed.as_view() {
                try loan_place(mut body, place, base, operand, receiver_node.span, reachable, mode)
            } else {
                let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
            }
            let value = try specialize_read_call(context, mut body, NodeId(id.index), decl, gen,
                arguments, reachable, capturing)
            body.record(id, Fact(value, none, none))
            return ReceiverCall.Checked(value)
        }
        if !body.required_constant,
            let present(decl) = try inherent_method_declaration(context, InherentOwner.Product(product), member, true),
            context.declarations[decl.module_index].definition_ids[decl.index].is_none(),
            let present(gen) = context.declarations[decl.module_index].function_headers[decl.index].generics.as_view(),
            !gen.implicit_read,
            let present(mr) = context.declarations[decl.module_index].function_headers[decl.index].method_receiver {
            // A method with its own generic parameters (`Builder.spawn<T, F>`): bind the receiver as the
            // instance's `self` parameter, then specialize the call as a generic function call.
            let self_type = match mr.access {
                interfaces.Receiver.Mut => context.types.store.place(Pointee.Product(product), PointerAccess.Mut),
                interfaces.Receiver.Take => context.types.store.product_data(product),
                _ => read_product_type(context.types.store, product, context.layouts[product.module_index][product.index])
            }
            let _ = try bind_method_receiver(context, mut body, base, receiver_node, receiver_id, operand, placed, input, sized,
                explicit, reachable, self_type)
            let types = if callee.kind.is(NodeKind.GenericApply) { present(node(parsed, child(parsed, callee, 1u32))) } else { none }
            let value = try specialize_typed_call(context, mut body, NodeId(id.index), decl, gen, types, arguments,
                reachable, capturing, false, none)
            body.record(id, Fact(value, none, none))
            return ReceiverCall.Checked(value)
        }
        if spelling == b"drop" && context.declarations[product.module_index].products[product.index].destructor.is_present() {
            throw CheckError(CheckPhase.Ownership, callee.span, "cannot invoke a destructor directly")
        }
        if arguments.children.begin == arguments.children.end &&
            ref_cell_payload(context.types.store, context.declarations, context.layouts, product).is_present() {
            if spelling == b"try_borrow_unguarded" {
                try super.super.require_call_safety(true, body.unsafe_context, callee.span)
            } else if spelling == b"get_mut", let present(place) = placed.as_view(), !place.target.writable {
                throw CheckError(CheckPhase.Ownership, callee.span, "mut view requires a mutable place")
            }
        }
        // `RefCell.get_mut` reaches the payload through an exclusive loan of the cell itself, so
        // it conflicts with every live guard; the lowering projects the payload like `RefMut.get_mut`.
        if spelling == b"get_mut" && arguments.children.begin == arguments.children.end,
            !has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                context.libraries, product, spelling.to_vec(), false),
            let present(cell_pt) = ref_cell_payload(context.types.store, context.declarations, context.layouts, product) {
            let cell_res = match cell_pt {
                Pointee.Product(p) => present(ValueType.Product(p)),
                Pointee.Scalar(s) => present(ValueType.ScalarView(s, true)),
                Pointee.Enumeration(e) => present(ValueType.Enumeration(e)),
                _ => none
            }
            if cell_res.is_present() {
                if let present(place) = placed.as_view() {
                    try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Exclusive)
                } else {
                    let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
                }
                body.record(id, Fact(cell_res, present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                return ReceiverCall.Checked(cell_res)
            }
        }
        if (spelling == b"borrow_mut" || spelling == b"borrow" || spelling == b"try_borrow_mut" || spelling == b"try_borrow") &&
            arguments.children.begin == arguments.children.end,
            let present(pt) = ref_cell_payload(context.types.store, context.declarations, context.layouts, product),
            let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(cell_mod) = declared_module(context.sources, *core_root, b"cell".to_vec()) {
            let is_try = spelling == b"try_borrow_mut" || spelling == b"try_borrow"
            let is_mut = spelling == b"borrow_mut" || spelling == b"try_borrow_mut"
            let guard_name = if is_mut { b"RefMut".to_vec() } else { b"Ref".to_vec() }
            if let present(found_guard) = context.declarations[cell_mod.index].type_names.get(guard_name),
                let NominalType.Product(guard_origin) = *found_guard,
                let present(guard_id) = context.types.store.find_identity_named(pt) {
                let elem_ga = GenericArgument.Store(guard_id.id())
                let present(guard_prod) = dependent_product_instance(context.declarations, guard_origin, elem_ga) else {
                    body.product_demand = present(ProductDemand.UnaryDefault(guard_origin, elem_ga, callee.span))
                    throw unsupported(callee.span)
                }
                if is_try {
                    let err_name = if is_mut { b"BorrowMutError".to_vec() } else { b"BorrowError".to_vec() }
                    if let present(found_err) = context.declarations[cell_mod.index].type_names.get(err_name),
                        let NominalType.Product(err_prod) = *found_err {
                        if let present(place) = placed.as_view() {
                            try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared)
                        }
                        let outcome = OutcomeType(EffectPayload.Value(nylon_types.CopyPayload.Product(guard_prod)), EffectPayload.Value(nylon_types.CopyPayload.Product(err_prod)))
                        let res = present(ValueType.Outcome(outcome))
                        body.record(id, Fact(res, present(Binding.Ext(36u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                        return ReceiverCall.Checked(res)
                    }
                } else {
                    if let present(place) = placed.as_view() {
                        try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared)
                    }
                    let res = present(ValueType.Product(guard_prod))
                    body.record(id, Fact(res, present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                    return ReceiverCall.Checked(res)
                }
            }
        }
        if (spelling == b"get" && arguments.children.begin == arguments.children.end ||
            (spelling == b"set" || spelling == b"replace") && arguments.children.end - arguments.children.begin == 1u32),
            let present(app) = context.declarations[product.module_index].products[product.index].application.as_view(),
            !app.arguments.is_empty(),
            let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(cell_mod) = declared_module(context.sources, *core_root, b"cell".to_vec()),
            app.origin.module_index == cell_mod.index,
            context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"Cell" {
            let arg0 = app.arguments[0usize]
            let store = read context.types.store
            let elem_vt_opt: ValueType? = if let present(cp) = store.identity_optional_payload(arg0) {
                present(ValueType.Optional(cp))
            } else if let present(pt) = store.identity_pointee(arg0) {
                match pt {
                    Pointee.Scalar(s) => present(ValueType.Concrete(s)),
                    Pointee.Product(p) =>
                        if spelling != b"get" || context.declarations[p.module_index].products[p.index].copyable {
                            present(ValueType.Product(p))
                        } else { none },
                    Pointee.Enumeration(e) =>
                        if spelling != b"get" || context.declarations[e.module_index].enumerations[e.index].copyable {
                            present(ValueType.Enumeration(e))
                        } else { none },
                    Pointee.Store(tid) =>
                        if spelling != b"get" || store.is_copy(tid) {
                            present(store_value_type(context, tid))
                        } else { none },
                    _ => none
                }
            } else { none }
            // `Cell.get` copies the payload out, so it exists only for `Copy` payloads.
            if elem_vt_opt.is_none() && spelling == b"get",
                let present(pt) = store.identity_pointee(arg0) {
                let owned_payload = match pt {
                    Pointee.Product(_) | Pointee.Enumeration(_) => true,
                    _ => false
                }
                if owned_payload {
                    throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
                }
            }
            if let present(elem_vt) = elem_vt_opt {
                if let present(place) = placed.as_view() {
                    try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared)
                } else {
                    let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
                }
                if spelling == b"get" {
                    body.record(id, Fact(present(elem_vt), present(Binding.Ext(15u8, 7u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                    return ReceiverCall.Checked(present(elem_vt))
                }
                let val_arg = child(parsed, arguments, 0u32)
                let av = try consuming_operand(context, mut body, val_arg, reachable, present(elem_vt))
                try require_value_type(context, mut body, av, elem_vt, node(parsed, val_arg).span)
                let flag = if spelling == b"set" { 8u8 } else { 9u8 }
                let res = if spelling == b"set" { present(ValueType.Concrete(Scalar.Unit)) } else { present(elem_vt) }
                body.record(id, Fact(res, present(Binding.Ext(15u8, flag, receiver_id, val_arg, NodeId(0u32))), none))
                return ReceiverCall.Checked(res)
            }
        }
        // `MaybeUninit<T>.write(value)` initializes the payload and lends it mutably.
        if spelling == b"write" && arguments.children.end - arguments.children.begin == 1u32,
            let present(app) = context.declarations[product.module_index].products[product.index].application.as_view(),
            app.arguments.len() == 1usize,
            let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(mem_mod) = declared_module(context.sources, *core_root, b"mem".to_vec()),
            app.origin.module_index == mem_mod.index,
            context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"MaybeUninit",
            let present(payload) = context.types.store.identity_pointee(app.arguments[0usize]) {
            let slot_type: ValueType? = match payload {
                Pointee.Scalar(sc) => present(ValueType.Concrete(sc)),
                Pointee.Product(p) => present(ValueType.Product(p)),
                Pointee.Enumeration(e) => present(ValueType.Enumeration(e)),
                _ => none
            }
            let view: ValueType? = match payload {
                Pointee.Scalar(sc) => present(ValueType.ScalarView(sc, true)),
                Pointee.Product(p) => present(ValueType.Product(p)),
                _ => none
            }
            if let present(expected_slot) = slot_type, let present(res) = view {
                if let present(place) = placed.as_view() {
                    if !place.target.writable || place.read_only {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
                    }
                    try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Exclusive)
                } else {
                    let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
                }
                let val_arg = child(parsed, arguments, 0u32)
                let av = try consuming_operand(context, mut body, val_arg, reachable, present(expected_slot))
                try require_value_type(context, mut body, av, expected_slot, node(parsed, val_arg).span)
                body.record(id, Fact(present(res), present(Binding.Ext(15u8, 10u8, receiver_id, val_arg, NodeId(0u32))), none))
                return ReceiverCall.Checked(present(res))
            }
        }
        if (spelling == b"as_ptr" || spelling == b"as_mut_ptr" || spelling == b"assume_init" || spelling == b"assume_init_read") &&
            arguments.children.begin == arguments.children.end,
            let present(app) = context.declarations[product.module_index].products[product.index].application.as_view(),
            !app.arguments.is_empty(),
            let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(mem_mod) = declared_module(context.sources, *core_root, b"mem".to_vec()),
            app.origin.module_index == mem_mod.index,
            context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"MaybeUninit" {
            let arg0 = app.arguments[0usize]
            if spelling == b"as_ptr" || spelling == b"as_mut_ptr" {
                if let present(pt) = context.types.store.identity_pointee(arg0) {
                    let is_mut = spelling == b"as_mut_ptr"
                    if let present(place) = placed.as_view() {
                        if is_mut && (!place.target.writable || place.read_only) {
                            throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
                        }
                        try loan_place(mut body, place, base, operand, receiver_node.span, reachable,
                            if is_mut { LoanMode.Exclusive } else { LoanMode.Shared })
                    } else {
                        let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
                    }
                    let acc = if is_mut { PointerAccess.Mut } else { PointerAccess.Read }
                    let res = present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(acc, pt))))
                    body.record(id, Fact(res, present(Binding.Ext(18u8, 1u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                    return ReceiverCall.Checked(res)
                }
            } else {
                if !body.unsafe_context {
                    throw CheckError(CheckPhase.Unsafe, callee.span, "operation requires an unsafe block or unsafe function")
                }
                let store = read context.types.store
                let elem_vt_opt: ValueType? = if let present(cp) = store.identity_optional_payload(arg0) {
                    present(ValueType.Optional(cp))
                } else if let present(pt) = store.identity_pointee(arg0) {
                    match pt {
                        Pointee.Scalar(s) => present(ValueType.Concrete(s)),
                        Pointee.Product(p) =>
                            if context.declarations[p.module_index].products[p.index].copyable { present(ValueType.Product(p)) } else { none },
                        Pointee.Enumeration(e) =>
                            if context.declarations[e.module_index].enumerations[e.index].copyable { present(ValueType.Enumeration(e)) } else { none },
                        Pointee.Store(tid) =>
                            if store.is_copy(tid) { present(store_value_type(context, tid)) } else { none },
                        _ => none
                    }
                } else { none }
                if let present(elem_vt) = elem_vt_opt {
                    if let present(place) = placed.as_view() {
                        try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared)
                    } else {
                        let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
                    }
                    body.record(id, Fact(present(elem_vt), present(Binding.Ext(15u8, 7u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                    return ReceiverCall.Checked(present(elem_vt))
                }
            }
        }
        // `UnsafeCell.get_ref` forms an ordinary shared view of the shared-mutable payload: unsafe.
        // `get_mut` borrows the cell itself exclusively, so its view of the payload is safe.
        if spelling == b"get_ref" && arguments.children.begin == arguments.children.end,
            let present(app) = context.declarations[product.module_index].products[product.index].application.as_view(),
            let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(cell_mod) = declared_module(context.sources, *core_root, b"cell".to_vec()),
            app.origin.module_index == cell_mod.index,
            context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"UnsafeCell" {
            try super.super.require_call_safety(true, body.unsafe_context, callee.span)
        }
        // `UnsafeCell.get` and `Cell.as_ptr` both address the offset-zero payload as `ptr<mut T>`.
        if (spelling == b"get" || spelling == b"as_ptr") && arguments.children.begin == arguments.children.end,
            let present(app) = context.declarations[product.module_index].products[product.index].application.as_view(),
            !app.arguments.is_empty(),
            let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(cell_mod) = declared_module(context.sources, *core_root, b"cell".to_vec()),
            app.origin.module_index == cell_mod.index,
            (spelling == b"get" && context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"UnsafeCell" ||
                spelling == b"as_ptr" && context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"Cell") {
            if let present(pt) = context.types.store.identity_pointee(app.arguments[0usize]) {
                if let present(place) = placed.as_view() {
                    try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared)
                } else {
                    let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
                }
                let res = present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(PointerAccess.Mut, pt))))
                body.record(id, Fact(res, present(Binding.Ext(18u8, 1u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                return ReceiverCall.Checked(res)
            }
        }
        if (spelling == b"borrow_mut" || spelling == b"borrow" || spelling == b"try_borrow_mut" || spelling == b"try_borrow" ||
            spelling == b"get_mut" || spelling == b"get_ref") &&
            arguments.children.begin == arguments.children.end,
            let present(app) = context.declarations[product.module_index].products[product.index].application.as_view(),
            !app.arguments.is_empty(),
            let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(cell_mod) = declared_module(context.sources, *core_root, b"cell".to_vec()),
            app.origin.module_index == cell_mod.index {
            let origin_name = context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice()
            let arg0 = app.arguments[0usize]
            if origin_name == b"RefCell" &&
                (spelling == b"borrow_mut" || spelling == b"borrow" || spelling == b"try_borrow_mut" || spelling == b"try_borrow") {
                let is_try = spelling == b"try_borrow_mut" || spelling == b"try_borrow"
                let is_mut = spelling == b"borrow_mut" || spelling == b"try_borrow_mut"
                let guard_name = if is_mut { b"RefMut".to_vec() } else { b"Ref".to_vec() }
                if let present(found_guard) = context.declarations[cell_mod.index].type_names.get(guard_name),
                    let NominalType.Product(guard_origin) = *found_guard {
                    let ga = if context.types.store.identity_erased_shape(arg0).is_present() { none } else {
                        identity_to_generic_arg(context, arg0)
                    }
                    if let present(elem_ga) = ga {
                        let present(guard_prod) = dependent_product_instance(context.declarations, guard_origin, elem_ga) else {
                            body.product_demand = present(ProductDemand.UnaryDefault(guard_origin, elem_ga, callee.span))
                            throw unsupported(callee.span)
                        }
                        if is_try {
                            let err_name = if is_mut { b"BorrowMutError".to_vec() } else { b"BorrowError".to_vec() }
                            if let present(found_err) = context.declarations[cell_mod.index].type_names.get(err_name),
                                let NominalType.Product(err_prod) = *found_err {
                                if let present(place) = placed.as_view() {
                                    try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared)
                                }
                                let outcome = OutcomeType(EffectPayload.Value(nylon_types.CopyPayload.Product(guard_prod)), EffectPayload.Value(nylon_types.CopyPayload.Product(err_prod)))
                                let res = present(ValueType.Outcome(outcome))
                                body.record(id, Fact(res, present(Binding.Ext(36u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                                return ReceiverCall.Checked(res)
                            }
                        } else {
                            if let present(place) = placed.as_view() {
                                try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared)
                            }
                            let res = present(ValueType.Product(guard_prod))
                            body.record(id, Fact(res, present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                            return ReceiverCall.Checked(res)
                        }
                    }
                }
            }
            if (origin_name == b"RefMut" || origin_name == b"Ref") && (spelling == b"get_mut" || spelling == b"get_ref") {
                if origin_name == b"Ref" && spelling == b"get_mut" {
                    throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
                }
                let is_mut = spelling == b"get_mut"
                if let present(place) = placed.as_view() {
                    if is_mut && !place.target.writable {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
                    }
                    try loan_place(mut body, place, base, operand, receiver_node.span, reachable,
                        if is_mut { LoanMode.Exclusive } else { LoanMode.Shared })
                }
                let inner_res = if let present(pt) = context.types.store.identity_pointee(arg0) {
                    match pt {
                        Pointee.Product(p) =>
                            present(if is_mut { ValueType.Product(p) } else { ValueType.ReadProduct(p) }),
                        Pointee.Scalar(s) => present(ValueType.ScalarView(s, is_mut)),
                        Pointee.Enumeration(e) => present(ValueType.Enumeration(e)),
                        Pointee.Store(tid) => present(store_value_type(context, tid)),
                        _ => none
                    }
                } else { none }
                if inner_res.is_present() {
                    body.record(id, Fact(inner_res, present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                    return ReceiverCall.Checked(inner_res)
                }
            }
        }
        if spelling == b"as_mut" && arguments.children.begin == arguments.children.end {
            if let present(place) = placed.as_view() {
                if !place.target.writable {
                    throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
                }
                try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Exclusive)
            }
            let res = present(ValueType.Product(product))
            body.record(id, Fact(res, present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if spelling == b"get_unchecked_mut" && arguments.children.begin == arguments.children.end {
            try super.super.require_call_safety(true, body.unsafe_context, callee.span)
            if let present(place) = placed.as_view() {
                if !place.target.writable && !place.path.root.parameter {
                    throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
                }
                if place.target.writable {
                    try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Exclusive, false)
                }
            }
            let res = present(ValueType.Product(product))
            body.record(id, Fact(res, present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        // `ManuallyDrop<T>` shares `T`'s storage: its views are views of the payload.
        if (spelling == b"get_mut" || spelling == b"get_ref") && arguments.children.begin == arguments.children.end,
            let present(app) = context.declarations[product.module_index].products[product.index].application.as_view(),
            app.arguments.len() == 1usize,
            let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(mem_mod) = declared_module(context.sources, *core_root, b"mem".to_vec()),
            app.origin.module_index == mem_mod.index,
            context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"ManuallyDrop",
            let present(payload) = context.types.store.identity_pointee(app.arguments[0usize]) {
            let is_mut = spelling == b"get_mut"
            let view: ValueType? = match payload {
                Pointee.Product(p) => present(if is_mut { ValueType.Product(p) } else { ValueType.ReadProduct(p) }),
                Pointee.Scalar(sc) => present(ValueType.ScalarView(sc, is_mut)),
                _ => none
            }
            if let present(res) = view {
                if let present(place) = placed.as_view() {
                    if is_mut && !place.target.writable {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
                    }
                    try loan_place(mut body, place, base, operand, receiver_node.span, reachable,
                        if is_mut { LoanMode.Exclusive } else { LoanMode.Shared })
                }
                body.record(id, Fact(present(res), present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
                return ReceiverCall.Checked(present(res))
            }
        }
        // A pinned owner (`core.pin.pin`) is natively its payload: `get_ref` views the payload and
        // `get_mut` lends it mutably, which only an Unpin payload permits.
        if (spelling == b"get_mut" || spelling == b"get_ref") && arguments.children.begin == arguments.children.end &&
            !has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                context.libraries, product, spelling.to_vec(), false) {
            let is_mut = spelling == b"get_mut"
            if is_mut && super.super.generics.obligations.unpin_denied_product(context, product) {
                throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
            }
            if is_mut && super.super.generics.obligations.unpin_condition_unsatisfied(context, product, 0usize) {
                throw CheckError(CheckPhase.Type, callee.span, "unsatisfied Unpin condition")
            }
            if let present(place) = placed.as_view() {
                if is_mut && !place.target.writable {
                    throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
                }
                try loan_place(mut body, place, base, operand, receiver_node.span, reachable,
                    if is_mut { LoanMode.Exclusive } else { LoanMode.Shared })
            }
            let res = present(if is_mut { ValueType.Product(product) } else { ValueType.ReadProduct(product) })
            body.record(id, Fact(res, present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if (spelling == b"last" || spelling == b"first") && arguments.children.begin == arguments.children.end,
            let present(app) = context.declarations[product.module_index].products[product.index].application.as_view(),
            !app.arguments.is_empty() {
            let opt_cp = if let present(pt) = context.types.store.identity_pointee(app.arguments[0usize]) {
                match pt {
                    Pointee.Scalar(s) => present(nylon_types.CopyPayload.Scalar(s)),
                    Pointee.Product(p) =>
                        present(if context.declarations[p.module_index].products[p.index].copyable {
                            nylon_types.CopyPayload.Product(p)
                        } else {
                            nylon_types.CopyPayload.ReadProduct(p)
                        }),
                    Pointee.Enumeration(e) =>
                        present(if context.declarations[e.module_index].enumerations[e.index].copyable {
                            nylon_types.CopyPayload.Enumeration(e)
                        } else {
                            nylon_types.CopyPayload.ReadEnumeration(e)
                        }),
                    Pointee.Store(tid) => present(nylon_types.CopyPayload.Store(tid)),
                    _ => none
                }
            } else { none }
            if let present(cp) = opt_cp {
                if let present(place) = placed.as_view() {
                    try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared)
                } else {
                    let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
                }
                let res = present(ValueType.Optional(cp))
                body.record(id, Fact(res, none, none))
                return ReceiverCall.Checked(res)
            }
        }
        // A generic `implements Ord` extension (e.g. `List<T>: Ord`) is materialized below; the
        // structural compare is only for products without a `cmp` of their own.
        if spelling == b"cmp" && arguments.children.end - arguments.children.begin == 1u32 &&
            (!sized || !has_generic_extension_member(context.types.store, context.sources, context.declarations,
                context.package_mounts, context.libraries, product, b"cmp".to_vec(), false)) {
            let arg0 = child(parsed, arguments, 0u32)
            let exp_arg = if !sized { ValueType.ReadByteProduct(product) } else { ValueType.ReadProduct(product) }
            let av = try expression(context, mut body, arg0, reachable, false, false, present(exp_arg))
            if let present(core_root) = context.libraries.get(b"core".to_vec()),
                let present(cmp_mod) = declared_module(context.sources, *core_root, b"cmp".to_vec()),
                let present(found) = context.declarations[cmp_mod.index].type_names.get(b"Ordering".to_vec()),
                let NominalType.Enumeration(ord_id) = *found {
                let res = if av.is_present() { present(ValueType.Enumeration(ord_id)) } else { none }
                let cmp_flag = if !sized { 1u8 } else { 2u8 }
                body.record(id, Fact(res, present(Binding.Ext(37u8, cmp_flag, receiver_id, arg0, NodeId(0u32))), none))
                return ReceiverCall.Checked(res)
            }
        }
        if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
            context.libraries, product, try name(bytes, parsed, member), false) {
            let method_name = try name(bytes, parsed, member)
            body.product_demand = present(ProductDemand.GenericMethod(product, take method_name, callee.span))
            throw unsupported(callee.span)
        }
        if (spelling == b"drop" || spelling == b"`drop`") &&
            context.declarations[product.module_index].products[product.index].destructor.is_present() {
            throw CheckError(CheckPhase.Ownership, callee.span, "cannot invoke a destructor directly")
        }
        if let present(decl) = try inherent_method_declaration(context, InherentOwner.Product(product), member, false),
            context.declarations[decl.module_index].function_headers[decl.index].method_receiver.is_none() {
            throw CheckError(CheckPhase.Type, callee.span, "static associated function requires a type-qualified call")
        }
        if !body.required_constant && !returned_view && erased_owner(context, product),
            let present(application) = context.declarations[product.module_index].products[product.index].application.as_view(),
            let present(shape) = context.types.store.identity_erased_shape(application.arguments[0usize]),
            let present((owner, slot, _)) = erased_method(context, shape, try name(bytes, parsed, member)) {
            let mutable = context.declarations[0usize].erased_shapes[owner].methods[slot].mutable
            let method_name = if mutable { b"deref_mut".to_vec() } else { b"deref".to_vec() }
            let present(projector) = try deref_projector(context, mut body, product, method_name, member.span) else {
                if mutable { throw CheckError(CheckPhase.Ownership, callee.span, "selected mutable receiver requires matching DerefMut") }
                throw unsupported(callee.span)
            }
            if context.declarations[projector.module_index].functions[projector.index].parameters.is_empty() { throw unsupported(callee.span) }
            let projector_self = context.declarations[projector.module_index].functions[projector.index].parameters[0usize]
            let _ = try bind_method_receiver(context, mut body, base, receiver_node, receiver_id, operand, placed, input, sized,
                explicit, reachable, projector_self)
            let projected = ValueType.from_result(context.types.store, context.declarations[projector.module_index].functions[projector.index].result)
            body.record(child(parsed, callee, 1u32), Fact(present(projected), present(Binding.Function(projector)), none))
            return ReceiverCall.Checked(try erased_call(context, mut body, id, base, member, arguments, reachable, shape, true))
        }
        if !returned_view,
            let present(projected) = try deref_receiver_target(context, mut body, callee, member, base, receiver_node,
                receiver_id, operand, placed, input, product, sized, explicit, reachable) {
            return ReceiverCall.Resolve(present(projected), false)
        }
        throw unsupported(callee.span)
    }
    let function = read context.declarations[target.module_index].functions[target.index]
    if returned_view && (function.result_source.is_present() || context.types.store.is_receiver_borrow(function.result) ||
        context.types.store.region_parameter_of(function.result).is_present() ||
        (if let present((SliceElement.Byte, SliceBacking.Anonymous)) = context.types.store.tracked_slice_of(function.result) { true } else { false })) {
        throw unsupported(callee.span)
    }
    let input_type = function.parameters[0usize]
    if try bind_method_receiver(context, mut body, base, receiver_node, receiver_id, operand, placed, input, sized,
        explicit, reachable, input_type) {
        value_receiver = true
    }
    ReceiverCall.Resolve(present(target), value_receiver)
}

// The concrete method that a product's interface implementation supplies under this name
// (`deref`, `deref_mut`), searched in every module's interface table as receiver witnesses are.
internal fn deref_witness<region r>(read context: Context<region r>, product: ProductId, read method: List<u8>,
    span: Span): FunctionId? throws CheckError {
    for module_index in 0usize..context.declarations.len() {
        if let present(interfaces.InstanceMethod.Concrete(found)) = try context.declarations[module_index].interfaces.safe_instance_method(
            product, method, span, true) {
            return present(found)
        }
    }
    none
}

// The `deref` or `deref_mut` that a call through `Deref` projects with: the interface witness, or
// the member of a generic extension (`extend<region r> Bytes<region r> implements Deref`), whose
// specialization is demanded on first use and found among the product's methods afterwards.
fn deref_projector<region r>(read context: Context<region r>, mut body: Body, product: ProductId,
    read method: List<u8>, span: Span): FunctionId? throws CheckError {
    if let present(found) = try deref_witness(context, product, method, span) { return present(found) }
    if let present(d) = context.declarations[product.module_index].inherent_methods.get((0u8, product.index, method.as_slice().to_vec())),
        let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
        return present(FunctionId(d.module_index, fi))
    }
    if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
        context.libraries, product, method.as_slice().to_vec(), false) {
        body.product_demand = present(ProductDemand.GenericMethod(product, method.as_slice().to_vec(), span))
        throw unsupported(span)
    }
    none
}

// Writing an index of a product that reaches its target only through `Deref` needs `DerefMut`.
// A regional product (`Bytes<region r>`) implements `Deref` through a generic extension whose
// witness is only materialized on demand, so that extension's members count as well.
internal fn require_index_deref_mut<region r>(read context: Context<region r>, product: ProductId, span: Span): Unit throws CheckError {
    let read_witness = try deref_witness(context, product, b"deref".to_vec(), span)
    let reads = read_witness.is_present() || has_generic_extension_member(context.types.store, context.sources,
        context.declarations, context.package_mounts, context.libraries, product, b"deref".to_vec(), false)
    if !reads { return }
    let write_witness = try deref_witness(context, product, b"deref_mut".to_vec(), span)
    let writes = write_witness.is_present() || has_generic_extension_member(context.types.store, context.sources,
        context.declarations, context.package_mounts, context.libraries, product, b"deref_mut".to_vec(), false)
    if !writes {
        throw CheckError(CheckPhase.Ownership, span, "selected mutable receiver requires matching DerefMut")
    }
}

// Whether a function is declared `const`; none when its declaration is not a function node.
fn declared_const<region r>(read context: Context<region r>, function: FunctionId): bool? {
    if function.module_index >= context.declarations.len() || function.module_index >= context.sources.len() { return none }
    let scope = read context.declarations[function.module_index]
    // The function's own declaration: an interface implementation method (`deref`) has no
    // header of its own, so its parameter owner does not index the function headers.
    if function.index >= scope.functions.len() { return none }
    let declaration_id = scope.functions[function.index].declaration
    let source = source_file(context.sources, function.module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    if declaration_id.index as usize >= parsed.nodes.len() { return none }
    let declaration = node(parsed, declaration_id)
    if !declaration.kind.is(NodeKind.Function) { return none }
    for position in declaration.children.begin..declaration.children.end {
        let part = node(parsed, parsed.children[position as usize])
        if part.kind.is(NodeKind.Attribute) || part.kind.is(NodeKind.Visibility) { continue }
        if !part.kind.is(NodeKind.Modifier) { break }
        if read bytes[part.span.begin as usize..part.span.end as usize] == b"const" { return present(true) }
    }
    present(false)
}

// `list.iter()` on an `alloc.vec.List` reads as `list.as_slice()`. A slice's `.iter()` stands for the slice
// itself in this checker (see the `iter` case of `check_non_nominal_receiver`), so `List.iter`, whose body is
// `self.as_slice().iter()`, cannot check against its declared `SliceIter` result; its `as_slice` gives the
// same items. `alloc.vec` itself keeps its own definitions.
fn list_iter_as_slice<region r>(read context: Context<region r>, mut body: Body, product: ProductId,
    span: Span): FunctionId? throws CheckError {
    let present(application) = context.declarations[product.module_index].products[product.index].application.as_view() else { return none }
    let present(alloc_root) = context.libraries.get(b"alloc".to_vec()) else { return none }
    let present(vector) = declared_module(context.sources, *alloc_root, b"vec".to_vec()) else { return none }
    if vector.index != application.origin.module_index || context.owner.module_index == vector.index ||
        context.declarations[vector.index].products[application.origin.index].name.as_slice() != b"List" {
        return none
    }
    if let present(d) = context.declarations[product.module_index].inherent_methods.get((0u8, product.index, b"as_slice".to_vec())),
        let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
        return present(FunctionId(d.module_index, fi))
    }
    body.product_demand = present(ProductDemand.GenericMethod(product, b"as_slice".to_vec(), span))
    throw unsupported(span)
}

// A method that only the `Deref` target of the receiver's product declares: the receiver is
// loaned to `deref` (or `deref_mut` for a mutable method) as that call's `self`, the member node
// records the projecting call for lowering, and the method is resolved on the target product.
fn deref_receiver_target<region r>(read context: Context<region r>, mut body: Body, callee: SyntaxNode,
    member: SyntaxNode, base: NodeId, receiver_node: SyntaxNode, receiver_id: NodeId, operand: NodeId,
    read placed: CheckedPlace?, input: ValueType?, product: ProductId, sized: bool, explicit: LoanMode?,
    reachable: bool): FunctionId? throws CheckError {
    if !callee.kind.is(NodeKind.Field) || body.required_constant { return none }
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let present(deref_fn) = try deref_projector(context, mut body, product, b"deref".to_vec(), member.span) else { return none }
    let deref_result = context.declarations[deref_fn.module_index].functions[deref_fn.index].result
    let present(target_place) = context.types.store.product_place(deref_result) else {
        // A product whose `Deref` target is a slice (`List<T>` → `[T]`) lends that slice to the
        // members of `extend<T> [T]`.
        let result_tid = match deref_result { DataType.Store(tid) => tid }
        let (slice_tid, _, _) = store_unwrap_view(context, result_tid)
        let present(element) = context.types.store.slice_element(slice_tid) else { return none }
        let member_name = try name(bytes, parsed, member)
        let present(method) = try inherent_method_declaration(context, InherentOwner.Slice(element), member, true) else {
            if has_generic_slice_extension_member(context.types.store, context.sources, context.declarations, element, member_name) {
                body.product_demand = present(ProductDemand.GenericSliceMethod(element, member_name, callee.span))
                throw unsupported(callee.span)
            }
            return none
        }
        let present(slice_target) = context.declarations[method.module_index].definition_ids[method.index] else { return none }
        let target = FunctionId(method.module_index, slice_target)
        if context.declarations[target.module_index].functions[target.index].parameters.is_empty() { return none }
        let header = read context.declarations[method.module_index].function_headers[method.index]
        let present(receiver_access) = header.method_receiver else { return none }
        let mutable = if let interfaces.Receiver.Mut = receiver_access.access { true } else { false }
        let projector = if mutable {
            let present(found) = try deref_projector(context, mut body, product, b"deref_mut".to_vec(), member.span) else {
                throw CheckError(CheckPhase.Ownership, callee.span, "selected mutable receiver requires matching DerefMut")
            }
            found
        } else { deref_fn }
        if context.declarations[projector.module_index].functions[projector.index].parameters.is_empty() { return none }
        let projector_self = context.declarations[projector.module_index].functions[projector.index].parameters[0usize]
        let _ = try bind_method_receiver(context, mut body, base, receiver_node, receiver_id, operand, placed, input, sized,
            explicit, reachable, projector_self)
        let projected = ValueType.from_result(context.types.store, context.declarations[projector.module_index].functions[projector.index].result)
        body.record(child(parsed, callee, 1u32), Fact(present(projected), present(Binding.Function(projector)), none))
        return present(target)
    }
    let target_product = target_place.0
    var selected_method = try inherent_instance_target(context, InherentOwner.Product(target_product), member)
    if selected_method.is_none() {
        let method_name = try name(bytes, parsed, member)
        for module_index in 0usize..context.declarations.len() {
            if let present(interfaces.InstanceMethod.Concrete(found)) = try context.declarations[module_index].interfaces.safe_instance_method(
                target_product, method_name.as_slice().to_vec(), member.span, true) {
                selected_method = present(found)
                break
            }
        }
    }
    let present(target) = selected_method else { return none }
    if context.declarations[target.module_index].functions[target.index].parameters.is_empty() { return none }
    let receiver_type = context.declarations[target.module_index].functions[target.index].parameters[0usize]
    let mutable = context.types.store.mut_product_place(receiver_type).is_present()
    if !mutable && !context.types.store.is_receiver_borrow(receiver_type) { return none }
    let projector = if mutable {
        let present(found) = try deref_projector(context, mut body, product, b"deref_mut".to_vec(), member.span) else {
            throw CheckError(CheckPhase.Ownership, callee.span, "selected mutable receiver requires matching DerefMut")
        }
        found
    } else { deref_fn }
    if context.declarations[projector.module_index].functions[projector.index].parameters.is_empty() { return none }
    let owner_const = declared_const(context, context.owner)
    let projector_const = declared_const(context, projector)
    if owner_const == present(true) && projector_const == present(false) {
        throw CheckError(CheckPhase.Constant, callee.span,
            if mutable { "call to non-const function 'deref_mut' in a constant expression" } else { "call to non-const function 'deref' in a constant expression" })
    }
    let projector_self = context.declarations[projector.module_index].functions[projector.index].parameters[0usize]
    let _ = try bind_method_receiver(context, mut body, base, receiver_node, receiver_id, operand, placed, input, sized,
        explicit, reachable, projector_self)
    let projected = ValueType.from_result(context.types.store, context.declarations[projector.module_index].functions[projector.index].result)
    body.record(child(parsed, callee, 1u32), Fact(present(projected), present(Binding.Function(projector)), none))
    present(target)
}

fn enum_witness_method_any<region r>(read context: Context<region r>, target: EnumId, read place: CheckedPlace?,
    member: SyntaxNode): FunctionId? throws CheckError {
    if let present(found) = try enum_witness_method(context, target, place, member) {
        return present(found)
    }
    let method_name = try name(context.source.bytes.as_slice(), context.source.syntax, member)
    if target.module_index != context.owner.module_index,
        let present(found) = try context.declarations[target.module_index].interfaces.enum_instance_method(
            target, method_name, member.span) {
        return present(found)
    }
    for mod_i in 0usize..context.declarations.len() {
        if mod_i == context.owner.module_index || mod_i == target.module_index { continue }
        if let present(found) = try context.declarations[mod_i].interfaces.enum_instance_method(
            target, method_name, member.span) {
            return present(found)
        }
    }
    none
}

// A scalar or enum receiver's method from a typed interface (one with `Self?` results or `take` methods, such as
// `core.iter.ranges.Step`), searched in the current module first and then in every other module.
fn typed_witness_method_any<region r>(read context: Context<region r>, target: interfaces.Target,
    member: SyntaxNode): FunctionId? throws CheckError {
    let method_name = try name(context.source.bytes.as_slice(), context.source.syntax, member)
    if let present(found) = try context.declarations[context.owner.module_index].interfaces.typed_instance_method(
        target, method_name, member.span) {
        return present(found)
    }
    for mod_i in 0usize..context.declarations.len() {
        if mod_i == context.owner.module_index { continue }
        if let present(found) = try context.declarations[mod_i].interfaces.typed_instance_method(
            target, method_name, member.span) {
            return present(found)
        }
    }
    none
}

// Binds a method receiver to its `self` parameter type: moves or reads a by-value receiver, loans a
// place receiver. Returns whether the receiver is passed by value.
fn bind_method_receiver<region r>(read context: Context<region r>, mut body: Body, base: NodeId,
    receiver_node: SyntaxNode, receiver_id: NodeId, operand: NodeId, read placed: CheckedPlace?,
    input: ValueType?, sized: bool, explicit: LoanMode?, reachable: bool, input_type: DataType): bool throws CheckError {
    let parsed = read context.source.syntax
    var value_receiver = false
    if let present(prod) = context.types.store.product_of(input_type) {
        if explicit.is_present() { throw unsupported(receiver_node.span) }
        let is_read_view = match input {
            present(ValueType.ReadProduct(_)) => true,
            present(ValueType.Store(tid)) => {
                let (_, is_view, is_mut_view) = store_unwrap_view(context, tid)
                is_view && !is_mut_view
            },
            _ => false
        }
        if is_read_view && !context.declarations[prod.module_index].products[prod.index].copyable {
            throw CheckError(CheckPhase.Ownership, receiver_node.span, "cannot move out of a viewed place")
        }
        if value_is_owned(context, input) {
            if placed.is_present() {
                let moved = try take_owned_place(context, mut body, base, base, reachable, true)
                if moved.is_none() { throw unsupported(receiver_node.span) }
            } else {
                value_receiver = true
            }
        } else {
            if let present(place) = placed.as_view() {
                try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared, false)
            }
            record_read_wrappers(mut body, parsed, base, receiver_id, input)
            value_receiver = true
        }
    } else {
        let reads = context.types.store.is_receiver_borrow(input_type)
        if !reads, let present(LoanMode.Shared) = explicit {
            throw CheckError(CheckPhase.Ownership, receiver_node.span, "mutable place required for mutable borrow or receiver")
        }
        if !sized, let present(LoanMode.Exclusive) = explicit {
            throw CheckError(CheckPhase.Ownership, receiver_node.span, "cannot reborrow a readonly byte product as mutable")
        }
        let mode = explicit.or(if reads { LoanMode.Shared } else { LoanMode.Reserved })
        if let present(place) = placed.as_view() {
            // A `mut xs: [T]` view is bound immutably but its elements may be written through it.
            let mutable_view = if let present(actual) = input { is_mutable_slice_value(context, body, receiver_id, actual) } else { false }
            try loan_place(mut body, place, base, operand, receiver_node.span, reachable, mode, true, mutable_view)
        } else {
            var indexed = ungroup(parsed, receiver_id)
            while node(parsed, indexed).kind.is(NodeKind.Field) {
                indexed = ungroup(parsed, child(parsed, node(parsed, indexed), 0u32))
            }
            if !reads, let present(index_fact) = checked_fact(body, indexed),
                let present(Binding.ListIndex(_)) = index_fact.binding {
                let lender = indexed_loan_base(parsed, indexed)
                let present(place) = try checked_place(context, mut body, lender) else {
                    throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
                }
                try loan_place(mut body, place, base, lender, receiver_node.span, reachable, mode)
                let _ = body.mutable_arguments.insert(base.index, MutArgument.Projected(receiver_id))
            } else if !reads, let present(recv_fact) = checked_fact(body, receiver_id),
                let present(Binding.Ext(15u8, 4u8, _, _, _)) = recv_fact.binding {
                let _ = body.mutable_arguments.insert(base.index, MutArgument.Projected(receiver_id))
            } else {
                let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
            }
        }
    }
    value_receiver
}

// Whether a block opens right after the expression ending at `span`.
fn opens_block(read bytes: [u8], span: Span): bool {
    var at = span.end as usize
    while at < bytes.len() && (bytes[at] == b' ' || bytes[at] == b'\n' || bytes[at] == b'\r' || bytes[at] == b'\t') { at += 1usize }
    at < bytes.len() && bytes[at] == b'{'
}

fn check_non_nominal_receiver<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    id: NodeId, callee: SyntaxNode, path: SyntaxNode, arguments: SyntaxNode, member: SyntaxNode,
    receiver_node: SyntaxNode, receiver_id: NodeId, operand: NodeId, read placed: CheckedPlace?,
    input: ValueType?, reachable: bool, integer_method: IntegerMethod?,
    empty: bool, view_measure: bool, integer_bytes: bool): ReceiverCall throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let spelling = read bytes[member.span.begin as usize..member.span.end as usize]
    if !body.required_constant, let present(method) = try pointer_method(context, body, callee, path) {
        let result = try check_pointer_method(context, mut body, method, callee, path, arguments, input, reachable)
        body.record(id, Fact(result, present(method), none))
        return ReceiverCall.Checked(result)
    }
    if !body.required_constant && (spelling == b"split_at" || spelling == b"split_at_mut") &&
        arguments.children.end - arguments.children.begin == 1u32,
        let present(actual) = input,
        (actual.is_bytes() || actual.is_text() ||
            (if let ValueType.Array(a) = actual { a.element.is(Scalar.U8) } else { false }) ||
            (if let ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(_) | ValueType.ByteArray(_) = actual { true } else { false }) ||
            (if let ValueType.Store(tid) = actual {
                let (inner, _, _) = store_unwrap_view(context, tid)
                store_is_bytes(context, inner) || store_is_text(context, inner) ||
                (if let present((elem_tid, _)) = context.types.store.array_parts(inner) {
                    if let present(Scalar.U8) = store_scalar(elem_tid) { true } else { false }
                } else { false })
            } else { false })) {
        let mid_id = child(parsed, arguments, 0u32)
        let mid_v = try expression(context, mut body, mid_id, reachable, false, false, present(ValueType.Concrete(Scalar.Usize)))
        try require_type(context.types.store, mut body, mid_v, ValueType.Concrete(Scalar.Usize), node(parsed, mid_id).span)
        let is_mut = spelling == b"split_at_mut"
        let is_arr = match actual {
            ValueType.Array(_) => true,
            ValueType.Store(tid) => context.types.store.is_array(store_unwrap_view(context, tid).0),
            _ => false
        }
        let is_txt = match actual {
            ValueType.Store(tid) => store_is_text(context, store_unwrap_view(context, tid).0),
            _ => actual.is_text()
        }
        if is_mut && is_arr, let present(place) = placed.as_view() {
            try loan_place(mut body, place, receiver_id, operand, receiver_node.span, reachable, LoanMode.Exclusive)
        }
        let split_flags: u8 = if is_mut && is_arr && placed.is_present() { 2u8 } else { is_mut as u8 }
        let comp = if is_mut { ValueType.ByteSlicePointer(PointerAccess.Mut) } else if is_txt { ValueType.Text(SliceBacking.Static) } else { ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) }
        if let present(key) = tuple_key_from_values(context.types.store, [comp, comp]),
            let present(tuple_id) = context.tuples.get(key) {
            let res = present(ValueType.Product(*tuple_id))
            let raw_ptr_recv = if let ValueType.ByteSlicePointer(_) = actual { true } else { false }
            if !raw_ptr_recv || (try safe_view_operand(context, body, receiver_id)) {
                let _ = body.safe_view_nodes.insert(id.index + 0u32)
            }
            body.record(id, Fact(res, present(Binding.Ext(33u8, split_flags, receiver_id, mid_id, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        body.product_demand = present(ProductDemand.TupleExpr(context.owner.module_index, id, alloc.vec.from_array([comp, comp]), item.span))
        throw unsupported(item.span)
    }
    if !body.required_constant && spelling == b"bytes" && arguments.children.begin == arguments.children.end,
        let present(actual) = input,
        (actual.is_bytes() || (if let ValueType.Store(tid) = actual { store_is_bytes(context, store_unwrap_view(context, tid).0) } else { false })) {
        body.record(id, Fact(input, present(Binding.Ext(3u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
        return ReceiverCall.Checked(input)
    }
    if !body.required_constant && spelling == b"clone" && arguments.children.begin == arguments.children.end,
        let present(actual) = input, !value_is_owned(context, input) {
        body.record(id, Fact(input, present(Binding.Ext(3u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
        return ReceiverCall.Checked(input)
    }
    if !body.required_constant && spelling == b"as_path",
        let present(actual) = input,
        (actual.is_text() || actual.is_bytes() ||
            (if let ValueType.ByteSlicePointer(_) = actual { true } else { false }) ||
            (if let ValueType.Store(tid) = actual {
                let (inner, _, _) = store_unwrap_view(context, tid)
                store_is_text(context, inner) || store_is_bytes(context, inner)
            } else { false })),
        arguments.children.begin == arguments.children.end,
        let present(std_root) = context.libraries.get(b"std".to_vec()),
        let present(path_mod) = declared_module(context.sources, *std_root, b"path".to_vec()) {
        let is_txt = if let ValueType.Store(tid) = actual { store_is_text(context, store_unwrap_view(context, tid).0) } else { actual.is_text() }
        let fn_name = if is_txt { b"path_from_text".to_vec() } else { b"path".to_vec() }
        if let present(fd) = context.declarations[path_mod.index].names.get(fn_name),
            let present(fi) = context.declarations[path_mod.index].definition_ids[*fd] {
            let target = FunctionId(path_mod.index, fi)
            let sig = read context.declarations[path_mod.index].functions[fi]
            let result = present(ValueType.from_result(context.types.store, sig.result))
            body.record(id, Fact(result, present(Binding.ValueReceiverCall(target)), none))
            return ReceiverCall.Checked(result)
        }
    }
    if !body.required_constant && spelling == b"as_bytes",
        let present(actual) = input,
        (actual.is_text() || (if let ValueType.Store(tid) = actual { store_is_text(context, store_unwrap_view(context, tid).0) } else { false })) {
        if arguments.children.begin != arguments.children.end {
            throw CheckError(CheckPhase.Type, item.span, "Text.as_bytes takes no arguments")
        }
        let result = if let ValueType.Store(_) = actual {
            present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous))
        } else {
            let backing = actual.text_backing().or_panic()
            present(ValueType.TrackedSlice(SliceElement.Byte, backing))
        }
        body.record(id, Fact(result, present(Binding.TextBytes(receiver_id)), none))
        return ReceiverCall.Checked(result)
    }
    if !body.required_constant && spelling == b"to_vec",
        let present(actual) = input, arguments.children.begin == arguments.children.end {
        let elem_arg = if actual.is_bytes() { present(GenericArgument.Store(nylon_types.store.records.TypeId.u8())) }
            else if let present((se, _)) = actual.slice() {
                if let SliceElement.Optional(cp) = se {
                    if let present(dt) = context.types.store.find_optional_data(cp) { present(GenericArgument.Store(dt.id())) } else { none }
                } else if let present(pt) = slice_element_to_pointee(se),
                    let present(id) = context.types.store.find_identity_named(pt) {
                    present(GenericArgument.Store(id.id()))
                } else { none }
            } else if let ValueType.Store(tid) = actual {
                let (inner, _, _) = store_unwrap_view(context, tid)
                if store_is_bytes(context, inner) { present(GenericArgument.Store(nylon_types.store.records.TypeId.u8())) }
                else if let present((elem_tid, _, _)) = store_index_info(context, inner) {
                    present(GenericArgument.Store(elem_tid))
                } else { none }
            } else { none }
        // Owned elements are cloned one by one through the element's own clone method.
        var owned_element = false
        var clone_fn: FunctionId? = none
        let owned_elem_prod: ProductId? = if let present((SliceElement.Product(p), _)) = actual.slice(),
            context.owns_value(present(ValueType.Product(p))) { present(p) }
            else if let ValueType.Store(tid) = actual,
                let present((elem_tid, _, _)) = store_index_info(context, store_unwrap_view(context, tid).0),
                let present(p) = store_product_id(context, elem_tid),
                !context.types.store.is_copy(elem_tid) { present(p) }
            else { none }
        if let present(p) = owned_elem_prod {
            owned_element = true
            if let present(d) = context.declarations[p.module_index].inherent_methods.get((0u8, p.index, b"clone".to_vec())),
                let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                clone_fn = present(FunctionId(d.module_index, fi))
            } else if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                context.libraries, p, b"clone".to_vec(), false) {
                body.product_demand = present(ProductDemand.GenericMethod(p, b"clone".to_vec(), callee.span))
                throw unsupported(callee.span)
            }
        }
        if let present(arg) = elem_arg, !owned_element || clone_fn.is_present(),
            let present(alloc_root) = context.libraries.get(b"alloc".to_vec()),
            let present(vec_mod) = declared_module(context.sources, *alloc_root, b"vec".to_vec()),
            let present(found_list) = context.declarations[vec_mod.index].type_names.get(b"List".to_vec()),
            let NominalType.Product(list_origin) = *found_list {
            let present(list_inst) = dependent_product_instance(context.declarations, list_origin, arg) else {
                body.product_demand = present(ProductDemand.UnaryDefault(list_origin, arg, callee.span))
                throw unsupported(callee.span)
            }
            let init_binding = if let present(push_d) = context.declarations[list_inst.module_index].inherent_methods.get((0u8, list_inst.index, b"push".to_vec())),
                let present(push_idx) = context.declarations[push_d.module_index].definition_ids[push_d.index] {
                let push_fn = FunctionId(push_d.module_index, push_idx)
                if let present(clone) = clone_fn { present(Binding.ClonedToVec(push_fn, clone, receiver_id)) }
                else { present(Binding.ToVec(push_fn, receiver_id)) }
            } else {
                body.product_demand = present(ProductDemand.GenericMethod(list_inst, b"push".to_vec(), callee.span))
                throw unsupported(callee.span)
            }
            let result = present(ValueType.Product(list_inst))
            body.record(id, Fact(result, init_binding, none))
            return ReceiverCall.Checked(result)
        }
    }
    if !body.required_constant && spelling == b"hash" && arguments.children.end - arguments.children.begin == 1u32,
        let present(actual) = input,
        actual.is_bytes() || actual.is_text() || actual.slice().is_present() ||
        (match actual {
            ValueType.Concrete(_) | ValueType.Integer(_) | ValueType.Enumeration(_) => true,
            ValueType.Store(tid) => {
                let (inner, _, _) = store_unwrap_view(context, tid)
                store_is_bytes(context, inner) || store_is_text(context, inner) ||
                    store_index_info(context, inner).is_present() ||
                    store_scalar(inner).is_present() || store_enum_id(context, inner).is_present()
            },
            _ => false
        }) {
        let a0 = child(parsed, arguments, 0u32)
        let a0_inner = if node(parsed, a0).kind.is(NodeKind.Unary) { child(parsed, node(parsed, a0), 0u32) } else { a0 }
        let h_vt = try place_argument(context, mut body, a0, reachable, false)
        let h_prod_opt = match h_vt {
            present(ValueType.Product(p)) => present(p),
            present(ValueType.ReadProduct(p)) => present(p),
            present(ValueType.Store(tid)) => store_product_id(context, store_unwrap_view(context, tid).0),
            _ => none
        }
        if let present(h_prod) = h_prod_opt {
            // Compound values (bytes, text, slices, enums) go through `write(bytes)`;
            // a scalar calls the writer of its own width, as its library impl does.
            let is_compound = actual.is_bytes() || actual.is_text() || actual.slice().is_present() ||
                (match actual {
                    ValueType.Enumeration(_) => true,
                    ValueType.Store(tid) => {
                        let (inner, _, _) = store_unwrap_view(context, tid)
                        store_is_bytes(context, inner) || store_is_text(context, inner) ||
                            store_index_info(context, inner).is_present() || store_enum_id(context, inner).is_present()
                    },
                    _ => false
                })
            let wname = if is_compound { b"write".to_vec() }
                else {
                    let sc = value_scalar(context, mut body, actual).or(Scalar.I32)
                    match sc {
                        Scalar.U8 | Scalar.Bool => b"write_u8".to_vec(),
                        Scalar.U16 => b"write_u16".to_vec(),
                        Scalar.U32 | Scalar.Char => b"write_u32".to_vec(),
                        Scalar.U64 => b"write_u64".to_vec(),
                        Scalar.U128 => b"write_u128".to_vec(),
                        Scalar.Usize => b"write_usize".to_vec(),
                        Scalar.I8 => b"write_i8".to_vec(),
                        Scalar.I16 => b"write_i16".to_vec(),
                        Scalar.I32 => b"write_i32".to_vec(),
                        Scalar.I64 => b"write_i64".to_vec(),
                        Scalar.I128 => b"write_i128".to_vec(),
                        Scalar.Isize => b"write_isize".to_vec(),
                        _ => b"write_u64".to_vec()
                    }
                }
            let hash_mod = if let present(core_root) = context.libraries.get(b"core".to_vec()),
                let present(hm) = declared_module(context.sources, *core_root, b"hash".to_vec()) { present(hm.index) } else { none }
            let wf = if let present(d) = context.declarations[h_prod.module_index].inherent_methods.get((0u8, h_prod.index, wname.as_slice().to_vec())),
                let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                present(FunctionId(d.module_index, fi))
            } else if let success(present(interfaces.InstanceMethod.Concrete(t))) = capture context.declarations[context.owner.module_index].interfaces.safe_instance_method(h_prod, wname.as_slice().to_vec(), member.span, true) {
                present(t)
            } else if let present(hmi) = hash_mod,
                let success(present(interfaces.InstanceMethod.Concrete(t))) = capture context.declarations[hmi].interfaces.safe_instance_method(h_prod, wname.as_slice().to_vec(), member.span, true) {
                present(t)
            } else if let success(present(interfaces.InstanceMethod.Concrete(t))) = capture context.declarations[h_prod.module_index].interfaces.safe_instance_method(h_prod, wname.as_slice().to_vec(), member.span, true) {
                present(t)
            } else { none }
            if let present(target_fn) = wf {
                let res = present(ValueType.Concrete(Scalar.Unit))
                body.record(id, Fact(res, present(Binding.HashWrite(target_fn, receiver_id, a0_inner)), none))
                return ReceiverCall.Checked(res)
            }
        }
    }
    if !body.required_constant, let present(actual) = input,
        actual.is_bytes() || actual.is_text() || actual.slice_element(context.types.store).is_present() ||
        (if let ValueType.Array(_) | ValueType.ByteSlicePointer(_) = actual { true } else { false }) ||
        (if let ValueType.Store(tid) = actual {
            let (inner, _, _) = store_unwrap_view(context, tid)
            store_is_bytes(context, inner) || store_is_text(context, inner) || store_index_info(context, inner).is_present()
        } else { false }) {
        let actual_is_text = if let ValueType.Store(tid) = actual {
            store_is_text(context, store_unwrap_view(context, tid).0)
        } else { actual.is_text() }
        let actual_is_bytes = if let ValueType.Store(tid) = actual {
            store_is_bytes(context, store_unwrap_view(context, tid).0)
        } else { actual.is_bytes() }
        if (spelling == b"as_ptr" || spelling == b"as_mut_ptr") && arguments.children.begin == arguments.children.end {
            let acc = if spelling == b"as_mut_ptr" { PointerAccess.Mut } else { PointerAccess.Read }
            if spelling == b"as_mut_ptr" {
                let mut_ok = match actual {
                    ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(PointerAccess.Mut) => true,
                    ValueType.Array(_) => if let present(place) = placed.as_view() {
                        place.target.writable && !place.read_only
                    } else { false },
                    ValueType.TrackedSlice(_, _) => is_mutable_slice_value(context, body, receiver_id, actual),
                    ValueType.Store(tid) => {
                        if let present((_, _, is_mut)) = store_index_info(context, tid) {
                            if is_mut { true }
                            else if context.types.store.is_array(tid), let present(place) = placed.as_view() {
                                place.target.writable && !place.read_only
                            } else { false }
                        } else { false }
                    },
                    _ => false
                }
                if !mut_ok {
                    throw CheckError(CheckPhase.Ownership, receiver_node.span, "as_mut_ptr requires a mutable receiver")
                }
            }
            let pt = if let present((se, _)) = actual.slice() {
                match se {
                    SliceElement.Byte => Pointee.Scalar(Scalar.U8),
                    SliceElement.Scalar(s) => Pointee.Scalar(s),
                    SliceElement.Product(p) => Pointee.Product(p),
                    SliceElement.Enumeration(e) => Pointee.Enumeration(e),
                    SliceElement.Optional(cp) => Pointee.from_optional(cp),
                    SliceElement.Store(id) => Pointee.Store(id),
                    SliceElement.Text => { throw unsupported(callee.span) }
                }
            } else if let ValueType.Array(a) = actual { Pointee.Scalar(a.element) }
            else if actual_is_text || actual_is_bytes ||
                (if let ValueType.ByteSlicePointer(_) | ValueType.MutableBytes(_) = actual { true } else { false }) {
                Pointee.Scalar(Scalar.U8)
            } else if let ValueType.Store(tid) = actual,
                let present((elem_tid, _, _)) = store_index_info(context, store_unwrap_view(context, tid).0) {
                if let present(s) = store_scalar(elem_tid) { Pointee.Scalar(s) }
                else if let present(p) = store_product_id(context, elem_tid) { Pointee.Product(p) }
                else if let present(e) = store_enum_id(context, elem_tid) { Pointee.Enumeration(e) }
                else { Pointee.Store(elem_tid) }
            } else { throw unsupported(callee.span) }
            let res = present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(acc, pt))))
            body.record(id, Fact(res, present(Binding.Ext(18u8, 2u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if spelling == b"as_bytes" && arguments.children.begin == arguments.children.end {
            let res = present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous))
            body.record(id, Fact(res, present(Binding.Ext(3u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if spelling == b"as_slice" && arguments.children.begin == arguments.children.end {
            let res = match actual {
                ValueType.ByteArray(_) => present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)),
                ValueType.Array(a) => if a.element.is(Scalar.U8) { present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)) } else { present(actual) },
                ValueType.Store(tid) => {
                    if let present((elem_tid, _)) = context.types.store.array_parts(store_unwrap_view(context, tid).0),
                        let present(Scalar.U8) = store_scalar(elem_tid) {
                        present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static))
                    } else { present(actual) }
                },
                _ => present(actual)
            }
            body.record(id, Fact(res, present(Binding.Ext(3u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if (spelling == b"starts_with" || spelling == b"ends_with" || spelling == b"contains" ||
            spelling == b"find" || spelling == b"rfind") &&
            arguments.children.end - arguments.children.begin == 1u32 {
            let arg0 = child(parsed, arguments, 0u32)
            let is_contains = spelling == b"contains"
            let av = if is_contains {
                try expression(context, mut body, arg0, reachable, !actual_is_text, false, none, false, false, false, true)
            } else {
                try expression(context, mut body, arg0, reachable, !actual_is_text)
            }
            let arg_span = node(parsed, arg0).span
            let is_byte_recv = actual_is_bytes ||
                (match actual {
                    ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(_) => true,
                    ValueType.Array(a) => a.element.is(Scalar.U8),
                    ValueType.Store(tid) => if let present((elem_tid, _, _)) = store_index_info(context, store_unwrap_view(context, tid).0),
                        let present(Scalar.U8) = store_scalar(elem_tid) { true } else { false },
                    _ => false
                })
            if let present(arg_vt) = av {
                if actual_is_text {
                    let arg_is_txt = if let ValueType.Store(atid) = arg_vt { store_is_text(context, store_unwrap_view(context, atid).0) } else { arg_vt.is_text() }
                    let arg_is_char = if let present(Scalar.Char) = value_scalar(context, mut body, arg_vt) { true } else { false }
                    if !arg_is_txt && !arg_is_char {
                        throw CheckError(CheckPhase.Type, arg_span, "text search operand must be Text or char")
                    }
                } else if is_byte_recv {
                    let byte_slice_arg = arg_vt.is_bytes() ||
                        (match arg_vt {
                            ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(_) => true,
                            ValueType.Array(a) => a.element.is(Scalar.U8),
                            ValueType.Store(atid) => {
                                let (ainner, _, _) = store_unwrap_view(context, atid)
                                store_is_bytes(context, ainner) ||
                                (if let present((ae, _, _)) = store_index_info(context, ainner),
                                    let present(Scalar.U8) = store_scalar(ae) { true } else { false })
                            },
                            _ => false
                        })
                    if !byte_slice_arg {
                        try require_value_type(context, mut body, av, ValueType.Concrete(Scalar.U8), arg_span)
                    }
                } else if let present((se, _)) = actual.slice() {
                    let elem_vt = ValueType.from_data(context.types.store, context.types.store.slice_element_value_type(se))
                    let slice_match = if let present((arg_se, _)) = arg_vt.slice() { se.is(arg_se) }
                        else if let ValueType.Array(a) = arg_vt { context.types.store.slice_element_value_type(se).is_scalar(a.element) }
                        else if let ValueType.Store(atid) = arg_vt,
                            let present((ae, _, _)) = store_index_info(context, store_unwrap_view(context, atid).0) {
                            if let success(_) = capture require_value_type(context, mut body, present(store_value_type(context, ae)), elem_vt, arg_span) { true } else { false }
                        } else { false }
                    if !slice_match {
                        try require_value_type(context, mut body, av, elem_vt, arg_span)
                    }
                } else if let ValueType.Array(recv_arr) = actual {
                    let elem_vt = ValueType.Concrete(recv_arr.element)
                    let slice_match = if let present((arg_se, _)) = arg_vt.slice() { context.types.store.slice_element_value_type(arg_se).is_scalar(recv_arr.element) }
                        else if let ValueType.Array(a) = arg_vt { a.element.is(recv_arr.element) }
                        else if let ValueType.Store(atid) = arg_vt,
                            let present((ae, _, _)) = store_index_info(context, store_unwrap_view(context, atid).0),
                            let present(sc) = store_scalar(ae) { sc.is(recv_arr.element) }
                        else { false }
                    if !slice_match {
                        try require_value_type(context, mut body, av, elem_vt, arg_span)
                    }
                } else if let ValueType.Store(tid) = actual,
                    let present((elem_tid, _, _)) = store_index_info(context, store_unwrap_view(context, tid).0) {
                    let elem_vt = store_value_type(context, elem_tid)
                    let slice_match = if let present((arg_se, _)) = arg_vt.slice() {
                        if let success(_) = capture require_value_type(context, mut body, present(ValueType.from_data(context.types.store, context.types.store.slice_element_value_type(arg_se))), elem_vt, arg_span) { true } else { false }
                    } else if let ValueType.Array(a) = arg_vt {
                        if let success(_) = capture require_value_type(context, mut body, present(ValueType.Concrete(a.element)), elem_vt, arg_span) { true } else { false }
                    } else if let ValueType.Store(atid) = arg_vt,
                        let present((ae, _, _)) = store_index_info(context, store_unwrap_view(context, atid).0) {
                        if let success(_) = capture require_value_type(context, mut body, present(store_value_type(context, ae)), elem_vt, arg_span) { true } else { false }
                    } else { false }
                    if !slice_match {
                        try require_value_type(context, mut body, av, elem_vt, arg_span)
                    }
                } else {
                    throw unsupported(callee.span)
                }
            }
            if spelling == b"find" || spelling == b"rfind" {
                let res = if av.is_present() { present(ValueType.Optional(nylon_types.CopyPayload.Scalar(Scalar.Usize))) } else { none }
                let f_flag = if spelling == b"find" { 3u8 } else { 5u8 }
                body.record(id, Fact(res, present(Binding.Ext(34u8, f_flag, receiver_id, arg0, NodeId(0u32))), none))
                return ReceiverCall.Checked(res)
            }
            let flags = if spelling == b"starts_with" { 0u8 } else if spelling == b"ends_with" { 1u8 } else { 2u8 }
            let res = if av.is_present() { present(ValueType.Concrete(Scalar.Bool)) } else { none }
            body.record(id, Fact(res, present(Binding.Ext(34u8, flags, receiver_id, arg0, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if spelling == b"strip_prefix" && (actual_is_text || actual_is_bytes) && arguments.children.end - arguments.children.begin == 1u32 {
            let arg0 = child(parsed, arguments, 0u32)
            let av = try expression(context, mut body, arg0, reachable, !actual_is_text)
            let arg_span = node(parsed, arg0).span
            let res = if actual_is_text {
                if let present(arg_vt) = av {
                    let arg_is_txt = if let ValueType.Store(atid) = arg_vt { store_is_text(context, store_unwrap_view(context, atid).0) } else { arg_vt.is_text() }
                    let arg_is_char = if let present(Scalar.Char) = value_scalar(context, mut body, arg_vt) { true } else { false }
                    if !arg_is_txt && !arg_is_char {
                        throw CheckError(CheckPhase.Type, arg_span, "text strip_prefix requires a Text or char prefix")
                    }
                }
                if av.is_present() { present(ValueType.Optional(nylon_types.CopyPayload.Text)) } else { none }
            } else {
                if let present(arg_vt) = av {
                    let bytes_ok = arg_vt.is_bytes() ||
                        (match arg_vt {
                            ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(_) => true,
                            ValueType.Array(a) => a.element.is(Scalar.U8),
                            ValueType.Store(atid) => {
                                let (ainner, _, _) = store_unwrap_view(context, atid)
                                store_is_bytes(context, ainner) ||
                                (if let present((ae, _, _)) = store_index_info(context, ainner),
                                    let present(Scalar.U8) = store_scalar(ae) { true } else { false })
                            },
                            _ => false
                        })
                    if !bytes_ok {
                        throw CheckError(CheckPhase.Type, arg_span, "byte slice strip_prefix requires a byte slice prefix")
                    }
                }
                if av.is_present() { present(ValueType.ByteSlicePointer(PointerAccess.Read)) } else { none }
            }
            body.record(id, Fact(res, present(Binding.Ext(34u8, 4u8, receiver_id, arg0, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if spelling == b"copy_from_slice" && arguments.children.end - arguments.children.begin == 1u32 {
            let dest_elem: ValueType = match actual {
                ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(PointerAccess.Mut) => ValueType.Concrete(Scalar.U8),
                ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) => {
                    let present(place) = placed.as_view() else {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                    }
                    if !place.target.writable || place.read_only {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                    }
                    ValueType.Concrete(Scalar.U8)
                },
                ValueType.Array(a) => {
                    let present(place) = placed.as_view() else {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                    }
                    if !place.target.writable || place.read_only {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                    }
                    ValueType.Concrete(a.element)
                },
                ValueType.TrackedSlice(se, _) => {
                    if let SliceElement.Text = se {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                    }
                    if let SliceElement.Byte = se {
                        let present(place) = placed.as_view() else {
                            throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                        }
                        if !place.target.writable || place.read_only {
                            throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                        }
                    } else if let present(place) = placed.as_view(), place.read_only {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                    }
                    ValueType.from_data(context.types.store, context.types.store.slice_element_value_type(se))
                },
                ValueType.Store(tid) => {
                    let present((elem_tid, _, is_mut)) = store_index_info(context, tid) else {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                    }
                    if !is_mut {
                        let present(place) = placed.as_view() else {
                            throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                        }
                        if !place.target.writable || place.read_only {
                            throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
                        }
                    }
                    store_value_type(context, elem_tid)
                },
                _ => throw CheckError(CheckPhase.Ownership, receiver_node.span, "copy_from_slice requires a mutable destination slice")
            }
            let arg0 = child(parsed, arguments, 0u32)
            let av = try expression(context, mut body, arg0, reachable, true)
            if let present(src_vt) = av {
                let arg_span = node(parsed, arg0).span
                if let present(src_elem) = src_vt.slice_element(context.types.store) {
                    try require_value_type(context, mut body, present(src_elem), dest_elem, arg_span)
                } else if let ValueType.Array(sa) = src_vt {
                    try require_value_type(context, mut body, present(ValueType.Concrete(sa.element)), dest_elem, arg_span)
                } else if let ValueType.ByteSlicePointer(_) = src_vt {
                    try require_value_type(context, mut body, present(ValueType.Concrete(Scalar.U8)), dest_elem, arg_span)
                } else if let ValueType.Store(stid) = src_vt,
                    let present((se_tid, _, _)) = store_index_info(context, store_unwrap_view(context, stid).0) {
                    try require_value_type(context, mut body, present(store_value_type(context, se_tid)), dest_elem, arg_span)
                } else {
                    throw CheckError(CheckPhase.Type, arg_span, "copy_from_slice source must be a slice or array with matching element type")
                }
            }
            let res = if av.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            body.record(id, Fact(res, none, none))
            return ReceiverCall.Checked(res)
        }
        if spelling == b"trim_matches" && actual_is_text && arguments.children.end - arguments.children.begin == 1u32 {
            let arg0 = child(parsed, arguments, 0u32)
            let av = try expression(context, mut body, arg0, reachable, false, false, present(ValueType.Concrete(Scalar.Char)))
            try require_value_type(context, mut body, av, ValueType.Concrete(Scalar.Char), node(parsed, arg0).span)
            let res = if av.is_present() { present(ValueType.Text(SliceBacking.Anonymous)) } else { none }
            body.record(id, Fact(res, present(Binding.Ext(38u8, 0u8, receiver_id, arg0, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if spelling == b"cmp" && (actual_is_text || actual_is_bytes) && arguments.children.end - arguments.children.begin == 1u32 {
            let arg0 = child(parsed, arguments, 0u32)
            let av = try expression(context, mut body, arg0, reachable, !actual_is_text)
            if let present(core_root) = context.libraries.get(b"core".to_vec()),
                let present(cmp_mod) = declared_module(context.sources, *core_root, b"cmp".to_vec()),
                let present(found) = context.declarations[cmp_mod.index].type_names.get(b"Ordering".to_vec()),
                let NominalType.Enumeration(ord_id) = *found {
                let res = if av.is_present() { present(ValueType.Enumeration(ord_id)) } else { none }
                body.record(id, Fact(res, present(Binding.Ext(37u8, 1u8, receiver_id, arg0, NodeId(0u32))), none))
                return ReceiverCall.Checked(res)
            }
        }
        if spelling == b"next", let ValueType.TrackedSlice(SliceElement.Text, _) = actual {
            if arguments.children.begin != arguments.children.end {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            let res = present(ValueType.Optional(nylon_types.CopyPayload.Text))
            body.record(id, Fact(res, present(Binding.TextIterNext(receiver_id)), none))
            return ReceiverCall.Checked(res)
        }
        if spelling == b"windows",
            (match actual {
                ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) | ValueType.TrackedSlice(SliceElement.Byte, _) => true,
                ValueType.Store(tid) => store_is_bytes(context, store_unwrap_view(context, tid).0),
                _ => false
            }) {
            if arguments.children.end - arguments.children.begin != 1u32 {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            let width = child(parsed, arguments, 0u32)
            let expected = ValueType.Concrete(Scalar.Usize)
            let found = try expression(context, mut body, width, reachable, false, false, present(expected))
            try require_value_type(context, mut body, found, expected, node(parsed, width).span)
            let res = if found.is_present() { present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) } else { none }
            body.record(id, Fact(res, present(Binding.ByteWindows(receiver_id, width)), none))
            return ReceiverCall.Checked(res)
        }
        if spelling == b"chars" && actual_is_text {
            if arguments.children.begin != arguments.children.end {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            let res = present(ValueType.Text(SliceBacking.Anonymous))
            body.record(id, Fact(res, none, none))
            return ReceiverCall.Checked(res)
        }
        if actual_is_text && (spelling == b"split" || spelling == b"lines" || spelling == b"split_ascii_whitespace"),
            let present(core) = context.libraries.get(b"core".to_vec()),
            let present(text_module) = declared_module(context.sources, *core, b"text".to_vec()),
            let present(nominal) = context.declarations[text_module.index].type_names.get(b"TextParts".to_vec()),
            let NominalType.Product(parts) = *nominal {
            let splitting = spelling == b"split"
            let count = if splitting { 1u32 } else { 0u32 }
            if arguments.children.end - arguments.children.begin != count {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            let mut_kind = if splitting { 0u8 } else if spelling == b"lines" { 2u8 } else { 1u8 }
            let arg = if splitting { child(parsed, arguments, 0u32) } else { NodeId(0u32) }
            var backing = if let ValueType.Text(SliceBacking.Static) = actual { SliceBacking.Static } else if let ValueType.Text(SliceBacking.Parameter(i)) = actual { SliceBacking.Parameter(i) } else { SliceBacking.Anonymous }
            if splitting {
                let input = try expression(context, mut body, arg, reachable)
                let present(value) = input else { return ReceiverCall.Checked(none) }
                let val_is_txt = if let ValueType.Store(vtid) = value { store_is_text(context, store_unwrap_view(context, vtid).0) } else { value.is_text() }
                let val_is_char = if let present(Scalar.Char) = value_scalar(context, mut body, value) { true } else { false }
                if val_is_txt {
                    let actual_backing = if let ValueType.Text(SliceBacking.Static) = value { SliceBacking.Static }
                        else if let ValueType.Text(SliceBacking.Parameter(i)) = value { SliceBacking.Parameter(i) } else { SliceBacking.Anonymous }
                    let present(common) = backing.common(actual_backing) else { throw unsupported(item.span) }
                    backing = common
                } else if !val_is_char {
                    throw CheckError(CheckPhase.Type, node(parsed, arg).span, "split pattern must be Text or char")
                }
            }
            let result = present(ValueType.RegionProduct(parts, backing))
            body.record(id, Fact(result, present(Binding.TextSplit(mut_kind, receiver_id, arg)), none))
            return ReceiverCall.Checked(result)
        }
        if spelling == b"split_once" && actual_is_text {
            if arguments.children.end - arguments.children.begin != 1u32 {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            let arg0 = child(parsed, arguments, 0u32)
            let av = try expression(context, mut body, arg0, reachable)
            if let present(v) = av {
                let v_is_txt = if let ValueType.Store(vtid) = v { store_is_text(context, store_unwrap_view(context, vtid).0) } else { v.is_text() }
                let v_is_char = if let present(Scalar.Char) = value_scalar(context, mut body, v) { true } else { false }
                if !v_is_txt && !v_is_char {
                    throw CheckError(CheckPhase.Type, node(parsed, arg0).span, "split pattern must be Text or char")
                }
            }
            let comp = ValueType.Text(SliceBacking.Static)
            let tuple_id = if let present(key) = tuple_key_from_values(context.types.store, [comp, comp]),
                let present(tid) = context.tuples.get(key) {
                *tid
            } else {
                body.product_demand = present(ProductDemand.TupleExpr(context.owner.module_index, id,
                    alloc.vec.from_array([comp, comp]), item.span))
                throw unsupported(item.span)
            }
            let res = if av.is_present() { present(ValueType.Optional(nylon_types.CopyPayload.Product(tuple_id))) } else { none }
            body.record(id, Fact(res, present(Binding.TextSplit(3u8, receiver_id, arg0)), none))
            return ReceiverCall.Checked(res)
        }
        // Only a direct `for x in xs.iter() {` walks the slice itself; a bound or chained iterator
        // (`xs.iter().rev()`, `var it = xs.iter()`) is the library's `SliceIter`.
        if spelling == b"iter" && opens_block(bytes, item.span) {
            if arguments.children.begin != arguments.children.end {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            body.record(id, Fact(present(actual), none, none))
            return ReceiverCall.Checked(present(actual))
        }
        if spelling == b"is_ascii" && arguments.children.begin == arguments.children.end {
            let res = present(ValueType.Concrete(Scalar.Bool))
            body.record(id, Fact(res, none, none))
            return ReceiverCall.Checked(res)
        }
        if spelling == b"partition_point" {
            if let present((element, _)) = actual.slice() {
                return try check_partition_call(context, mut body, id, arguments, element, none, reachable)
            } else if let ValueType.Store(tid) = actual,
                let present((elem_tid, _, _)) = store_index_info(context, store_unwrap_view(context, tid).0) {
                let se = if let present(s) = store_scalar(elem_tid) {
                    if s.is(Scalar.U8) { SliceElement.Byte } else { SliceElement.Scalar(s) }
                } else if let present(p) = store_product_id(context, elem_tid) { SliceElement.Product(p) }
                else if let present(e) = store_enum_id(context, elem_tid) { SliceElement.Enumeration(e) }
                else { SliceElement.Store(elem_tid) }
                return try check_partition_call(context, mut body, id, arguments, se, none, reachable)
            }
        }
        if (spelling == b"sort_by" || spelling == b"sort_unstable_by" || spelling == b"sort_by_key" || spelling == b"sort_by_cached_key" || spelling == b"sort_unstable_by_key") && arguments.children.end - arguments.children.begin == 1u32 &&
            can_inline_sort_closure(context, child(parsed, arguments, 0u32), spelling == b"sort_by_key" || spelling == b"sort_by_cached_key" || spelling == b"sort_unstable_by_key") {
            let is_mut_slice = is_mutable_slice_value(context, body, receiver_id, actual)
            if !is_mut_slice {
                throw CheckError(CheckPhase.Ownership, receiver_node.span, "sort requires a mutable slice")
            }
            let known_elem: Pointee? = match actual {
                ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(_) => present(Pointee.Scalar(Scalar.U8)),
                ValueType.Store(tid) => {
                    let dt = DataType.Store(tid)
                    if context.types.store.mutable_bytes_of(dt).is_present() || context.types.store.byte_slice_pointer_of(dt).is_present() {
                        present(Pointee.Scalar(Scalar.U8))
                    } else if let present((elem_tid, _, _)) = store_index_info(context, store_unwrap_view(context, tid).0) {
                        if let present(s) = store_scalar(elem_tid) { present(Pointee.Scalar(s)) }
                        else if let present(p) = store_product_id(context, elem_tid) { present(Pointee.Product(p)) }
                        else if let present(e) = store_enum_id(context, elem_tid) { present(Pointee.Enumeration(e)) }
                        else { present(Pointee.Store(elem_tid)) }
                    } else { none }
                },
                _ => if let present((se, _)) = actual.slice() {
                    match se {
                        SliceElement.Byte => present(Pointee.Scalar(Scalar.U8)),
                        SliceElement.Scalar(s) => present(Pointee.Scalar(s)),
                        SliceElement.Product(p) => present(Pointee.Product(p)),
                        SliceElement.Enumeration(e) => present(Pointee.Enumeration(e)),
                        SliceElement.Store(tid) => present(Pointee.Store(tid)),
                        _ => none
                    }
                } else { none }
            }
            return ReceiverCall.Checked(try check_sort_call(context, mut body, id, child(parsed, arguments, 0u32), known_elem, none,
                spelling == b"sort_by_key" || spelling == b"sort_by_cached_key" || spelling == b"sort_unstable_by_key",
                spelling == b"sort_by" || spelling == b"sort_by_key" || spelling == b"sort_by_cached_key", reachable,
                spelling == b"sort_by_cached_key"))
        }
    }
    if view_measure {
        if arguments.children.begin != arguments.children.end {
            throw CheckError(CheckPhase.Type, item.span, "slice len requires no arguments")
        }
        if let present(ValueType.Array(array)) = input {
            let result = present(ValueType.Concrete(if empty { Scalar.Bool } else { Scalar.Usize }))
            let value = if empty { (array.count == 0usize) as u128 } else { array.count as u128 }
            body.record(id, Fact(result, none, present(value)))
            return ReceiverCall.Checked(result)
        }
        if let present(ValueType.Store(tid)) = input,
            let present((_, count)) = context.types.store.array_parts(store_unwrap_view(context, tid).0) {
            let result = present(ValueType.Concrete(if empty { Scalar.Bool } else { Scalar.Usize }))
            let value = if empty { (count == 0u64) as u128 } else { count as u128 }
            body.record(id, Fact(result, none, present(value)))
            return ReceiverCall.Checked(result)
        }
        if let present(actual) = input {
            let measurable = match actual {
                ValueType.Store(tid) => {
                    let (inner, _, _) = store_unwrap_view(context, tid)
                    store_is_text(context, inner) || store_is_bytes(context, inner) || store_index_info(context, inner).is_present() ||
                        context.types.store.is_slice(inner) || context.types.store.tracked_slice_of(DataType.Store(inner)).is_present()
                },
                ValueType.ByteSlicePointer(_) => true,
                _ => actual.is_text() || actual.slice_element(context.types.store).is_present()
            }
            if !measurable { throw unsupported(callee.span) }
        }
        let result = if input.is_present() {
            present(ValueType.Concrete(if empty { Scalar.Bool } else { Scalar.Usize }))
        } else { none }
        body.record(id, Fact(result, present(Binding.SliceLength(empty)), none))
        return ReceiverCall.Checked(result)
    }
    if !body.required_constant, let present(ValueType.DoublePointer(dp_acc, inner_pt)) = input {
        let ptr_name = try name(bytes, parsed, member)
        let ptr_sp = ptr_name.as_slice()
        if (ptr_sp == b"cast_const" || ptr_sp == b"cast_mut") && arguments.children.begin == arguments.children.end {
            let acc = if ptr_sp == b"cast_const" { PointerAccess.Read } else { PointerAccess.Mut }
            let res = present(ValueType.DoublePointer(acc, inner_pt))
            body.record(id, Fact(res, present(Binding.Ext(3u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"is_null" && arguments.children.begin == arguments.children.end {
            let res = present(ValueType.Concrete(Scalar.Bool))
            body.record(id, Fact(res, present(Binding.Ext(2u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"addr" && arguments.children.begin == arguments.children.end {
            let res = present(ValueType.Concrete(Scalar.Usize))
            body.record(id, Fact(res, present(Binding.Ext(1u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if (ptr_sp == b"offset_from" || ptr_sp == b"byte_offset_from" || ptr_sp == b"offset_from_unsigned" ||
            ptr_sp == b"byte_offset_from_unsigned") && arguments.children.end - arguments.children.begin == 1u32 {
            if let present(distance) = try pointer_distance_call(context, mut body, id, callee, arguments, receiver_id, input,
                ptr_sp, reachable) {
                return distance
            }
        }
        if (ptr_sp == b"sub" || ptr_sp == b"offset" || ptr_sp == b"wrapping_add" ||
            ptr_sp == b"wrapping_sub" || ptr_sp == b"wrapping_offset") &&
            arguments.children.end - arguments.children.begin == 1u32 {
            let off_id = child(parsed, arguments, 0u32)
            let is_sub = ptr_sp == b"sub" || ptr_sp == b"wrapping_sub"
            let is_wrapping = ptr_sp == b"wrapping_add" || ptr_sp == b"wrapping_sub" || ptr_sp == b"wrapping_offset"
            let is_unsigned = ptr_sp == b"sub" || ptr_sp == b"wrapping_sub" || ptr_sp == b"wrapping_add"
            let expected_off = ValueType.Concrete(if is_unsigned { Scalar.Usize } else { Scalar.Isize })
            let off_val = try expression(context, mut body, off_id, reachable, false, false, present(expected_off))
            try require_type(context.types.store, mut body, off_val, expected_off, node(parsed, off_id).span)
            let _ = dp_acc
            let res = if off_val.is_present() { input } else { none }
            let ext_flags: u8 = (if is_sub { 1u8 } else { 0u8 }) | (if is_wrapping { 2u8 } else { 0u8 })
            body.record(id, Fact(res, present(Binding.Ext(4u8, ext_flags, receiver_id, off_id, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if (ptr_sp == b"read" || ptr_sp == b"read_volatile") && arguments.children.begin == arguments.children.end {
            try require_call_safety(true, body.unsafe_context, item.span)
            let res = present(ValueType.Store(context.types.store.thin_pointer_id(inner_pt)))
            let read_flag: u8 = if ptr_sp == b"read_volatile" { 1u8 } else { 0u8 }
            body.record(id, Fact(res, present(Binding.Ext(5u8, read_flag, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if (ptr_sp == b"write" || ptr_sp == b"write_volatile") && arguments.children.end - arguments.children.begin == 1u32 {
            try require_call_safety(true, body.unsafe_context, callee.span)
            let exp_val = try pointer_pointee(context.types.store, ValueType.DoublePointer(dp_acc, inner_pt), true, receiver_node.span)
            let v_id = child(parsed, arguments, 0u32)
            let vv = try expression(context, mut body, v_id, reachable, false, false, present(exp_val), false, false, true)
            try require_pointer_value_type(context.types.store, mut body, vv, exp_val, node(parsed, v_id).span)
            let res = if vv.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            let write_flag: u8 = if ptr_sp == b"write_volatile" { 1u8 } else { 0u8 }
            body.record(id, Fact(res, present(Binding.Ext(6u8, write_flag, receiver_id, v_id, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
    }
    let raw_ptr_opt: nylon_types.ThinPointer? = match input {
        present(ValueType.Store(tid)) => {
            if let present((elem_tid, true, is_mut)) = store_deref_info(context, tid) {
                let acc = if is_mut { PointerAccess.Mut } else { PointerAccess.Read }
                let pointee = if let present(s) = store_scalar(elem_tid) { Pointee.Scalar(s) }
                    else if let present(p) = store_product_id(context, elem_tid) { Pointee.Product(p) }
                    else if let present(e) = store_enum_id(context, elem_tid) { Pointee.Enumeration(e) }
                    else { Pointee.Store(elem_tid) }
                present(nylon_types.ThinPointer(acc, pointee))
            } else { none }
        },
        _ => none
    }
    if !body.required_constant, let present(pt) = raw_ptr_opt {
        let ptr_name = try name(bytes, parsed, member)
        let ptr_sp = ptr_name.as_slice()
        if ptr_sp == b"write" && arguments.children.end - arguments.children.begin == 1u32 {
            if !body.unsafe_context {
                throw CheckError(CheckPhase.Unsafe, callee.span, "operation requires an unsafe block or unsafe function")
            }
            if let PointerAccess.Read = pt.access {
                throw CheckError(CheckPhase.Type, receiver_node.span, "invalid primitive operation or operand types")
            }
            let val_id = child(parsed, arguments, 0u32)
            let expected = ValueType.from_data(context.types.store, context.types.store.pointee_value_type(pt.pointee))
            let actual = try expression(context, mut body, val_id, reachable, false, false, present(expected), false, false, true)
            try require_value_type(context, mut body, actual, expected, node(parsed, val_id).span)
            let res = if actual.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            body.record(id, Fact(res, present(Binding.Ext(6u8, 0u8, receiver_id, val_id, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"write_volatile" && arguments.children.end - arguments.children.begin == 1u32 {
            try require_call_safety(true, body.unsafe_context, callee.span)
            let expected = try pointer_pointee(context.types.store, input.or_panic(), true, receiver_node.span)
            let val_id = child(parsed, arguments, 0u32)
            let actual = try expression(context, mut body, val_id, reachable, false, false, present(expected), false, false, true)
            try require_pointer_value_type(context.types.store, mut body, actual, expected, node(parsed, val_id).span)
            let res = if actual.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            body.record(id, Fact(res, present(Binding.Ext(6u8, 1u8, receiver_id, val_id, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if (ptr_sp == b"as_ref_unchecked" || ptr_sp == b"as_mut_unchecked") && arguments.children.begin == arguments.children.end {
            if !body.unsafe_context {
                throw CheckError(CheckPhase.Unsafe, item.span, "operation requires an unsafe block or unsafe function")
            }
            let is_mut = ptr_sp == b"as_mut_unchecked"
            if is_mut, let PointerAccess.Read = pt.access {
                throw CheckError(CheckPhase.Type, receiver_node.span, "pointer operation requires a mutable pointer")
            }
            let res: ValueType? = match pt.pointee {
                Pointee.Scalar(s) => present(ValueType.Concrete(s)),
                Pointee.Product(p) => present(if is_mut { ValueType.Product(p) } else { ValueType.ReadProduct(p) }),
                Pointee.Enumeration(e) => present(ValueType.Enumeration(e)),
                Pointee.Store(elem_tid) => present(store_value_type(context, elem_tid)),
                other => present(ValueType.from_data(context.types.store, context.types.store.pointee_value_type(other)))
            }
            body.record(id, Fact(res, present(Binding.Ext(5u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"read" && arguments.children.begin == arguments.children.end {
            if !body.unsafe_context {
                throw CheckError(CheckPhase.Unsafe, callee.span, "operation requires an unsafe block or unsafe function")
            }
            let res = present(match pt.pointee {
                Pointee.Store(elem_tid) => store_value_type(context, elem_tid),
                other => ValueType.from_data(context.types.store, context.types.store.pointee_value_type(other))
            })
            body.record(id, Fact(res, present(Binding.Ext(5u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if (ptr_sp == b"cast_const" || ptr_sp == b"cast_mut") && arguments.children.begin == arguments.children.end {
            let acc = if ptr_sp == b"cast_const" { PointerAccess.Read } else { PointerAccess.Mut }
            let res = present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(acc, pt.pointee))))
            body.record(id, Fact(res, present(Binding.Ext(3u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"is_null" && arguments.children.begin == arguments.children.end {
            let res = present(ValueType.Concrete(Scalar.Bool))
            body.record(id, Fact(res, present(Binding.Ext(2u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"addr" && arguments.children.begin == arguments.children.end {
            let res = present(ValueType.Concrete(Scalar.Usize))
            body.record(id, Fact(res, present(Binding.Ext(1u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if (ptr_sp == b"offset_from" || ptr_sp == b"byte_offset_from" || ptr_sp == b"offset_from_unsigned" ||
            ptr_sp == b"byte_offset_from_unsigned") && arguments.children.end - arguments.children.begin == 1u32 {
            if let present(distance) = try pointer_distance_call(context, mut body, id, callee, arguments, receiver_id, input,
                ptr_sp, reachable) {
                return distance
            }
        }
        if (ptr_sp == b"sub" || ptr_sp == b"offset" || ptr_sp == b"wrapping_add" ||
            ptr_sp == b"wrapping_sub" || ptr_sp == b"wrapping_offset") &&
            arguments.children.end - arguments.children.begin == 1u32 {
            let off_id = child(parsed, arguments, 0u32)
            let is_sub = ptr_sp == b"sub" || ptr_sp == b"wrapping_sub"
            let is_wrapping = ptr_sp == b"wrapping_add" || ptr_sp == b"wrapping_sub" || ptr_sp == b"wrapping_offset"
            let is_unsigned = ptr_sp == b"sub" || ptr_sp == b"wrapping_sub" || ptr_sp == b"wrapping_add"
            let expected_off = ValueType.Concrete(if is_unsigned { Scalar.Usize } else { Scalar.Isize })
            let off_val = try expression(context, mut body, off_id, reachable, false, false, present(expected_off))
            try require_value_type(context, mut body, off_val, expected_off, node(parsed, off_id).span)
            let res = if off_val.is_present() { input } else { none }
            let ext_flags: u8 = (if is_sub { 1u8 } else { 0u8 }) | (if is_wrapping { 2u8 } else { 0u8 })
            body.record(id, Fact(res, present(Binding.Ext(4u8, ext_flags, receiver_id, off_id, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"read_volatile" && arguments.children.begin == arguments.children.end {
            try require_call_safety(true, body.unsafe_context, callee.span)
            let _ = try pointer_pointee(context.types.store, input.or_panic(), false, receiver_node.span)
            let res = present(match pt.pointee {
                Pointee.Scalar(s) => ValueType.Concrete(s),
                Pointee.Product(p) => ValueType.Product(p),
                Pointee.Enumeration(e) => ValueType.Enumeration(e),
                Pointee.Store(elem_tid) => store_value_type(context, elem_tid),
                other => ValueType.from_data(context.types.store, context.types.store.pointee_value_type(other))
            })
            body.record(id, Fact(res, present(Binding.Ext(5u8, 1u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"replace" && arguments.children.end - arguments.children.begin == 1u32 {
            try require_call_safety(true, body.unsafe_context, callee.span)
            let exp_val = try pointer_pointee(context.types.store, input.or_panic(), true, receiver_node.span)
            let v_id = child(parsed, arguments, 0u32)
            let vv = try expression(context, mut body, v_id, reachable, false, false, present(exp_val), false, false, true)
            try require_pointer_value_type(context.types.store, mut body, vv, exp_val, node(parsed, v_id).span)
            let res = if vv.is_present() { present(exp_val) } else { none }
            body.record(id, Fact(res, present(Binding.Ext(30u8, 0u8, receiver_id, v_id, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"drop_in_place" && arguments.children.begin == arguments.children.end {
            try require_call_safety(true, body.unsafe_context, callee.span)
            let _ = try pointer_pointee(context.types.store, input.or_panic(), true, receiver_node.span)
            let res = present(ValueType.Concrete(Scalar.Unit))
            body.record(id, Fact(res, present(Binding.Ext(19u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"write_bytes" && arguments.children.end - arguments.children.begin == 2u32 {
            try require_call_safety(true, body.unsafe_context, callee.span)
            let _ = try pointer_pointee(context.types.store, input.or_panic(), true, receiver_node.span)
            let v_id = child(parsed, arguments, 0u32)
            let c_id = child(parsed, arguments, 1u32)
            let vv = try expression(context, mut body, v_id, reachable, false, false, present(ValueType.Concrete(Scalar.U8)))
            try require_value_type(context, mut body, vv, ValueType.Concrete(Scalar.U8), node(parsed, v_id).span)
            let cv = try expression(context, mut body, c_id, reachable && vv.is_present(), false, false, present(ValueType.Concrete(Scalar.Usize)))
            try require_value_type(context, mut body, cv, ValueType.Concrete(Scalar.Usize), node(parsed, c_id).span)
            let res = if cv.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            body.record(id, Fact(res, present(Binding.Ext(7u8, 2u8, receiver_id, v_id, c_id)), none))
            return ReceiverCall.Checked(res)
        }
        if (ptr_sp == b"copy_to" || ptr_sp == b"copy_to_nonoverlapping") && arguments.children.end - arguments.children.begin == 2u32 {
            try require_call_safety(true, body.unsafe_context, callee.span)
            let src_elem = try pointer_pointee(context.types.store, input.or_panic(), false, receiver_node.span)
            let d_id = child(parsed, arguments, 0u32)
            let c_id = child(parsed, arguments, 1u32)
            let dv = try expression(context, mut body, d_id, reachable, false, false, none, false, false, true)
            if let present(da) = dv {
                let dst_elem = if let ValueType.Store(dtid) = da,
                    let present((el_tid, true, is_mut)) = store_deref_info(context, dtid) {
                    if !is_mut { throw CheckError(CheckPhase.Type, node(parsed, d_id).span, "invalid primitive operation or operand types") }
                    store_value_type(context, el_tid)
                } else { try pointer_pointee(context.types.store, da, true, node(parsed, d_id).span) }
                try require_value_type(context, mut body, present(src_elem), dst_elem, node(parsed, d_id).span)
            }
            let cv = try expression(context, mut body, c_id, reachable && dv.is_present(), false, false, present(ValueType.Concrete(Scalar.Usize)))
            try require_value_type(context, mut body, cv, ValueType.Concrete(Scalar.Usize), node(parsed, c_id).span)
            let res = if cv.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            let ov_flag: u8 = if ptr_sp == b"copy_to" { 1u8 } else { 0u8 }
            body.record(id, Fact(res, present(Binding.Ext(7u8, ov_flag, receiver_id, d_id, c_id)), none))
            return ReceiverCall.Checked(res)
        }
        if ptr_sp == b"swap" && arguments.children.end - arguments.children.begin == 1u32 {
            try require_call_safety(true, body.unsafe_context, callee.span)
            let present(input_val) = input else { return ReceiverCall.Checked(none) }
            let a_elem = try pointer_pointee(context.types.store, input_val, true, receiver_node.span)
            let b_id = child(parsed, arguments, 0u32)
            let bv = try expression(context, mut body, b_id, reachable, false, false, present(input_val), false, false, true)
            if let present(ba) = bv {
                let b_elem = if let ValueType.Store(btid) = ba,
                    let present((el_tid, true, is_mut)) = store_deref_info(context, btid) {
                    if !is_mut { throw CheckError(CheckPhase.Type, node(parsed, b_id).span, "invalid primitive operation or operand types") }
                    store_value_type(context, el_tid)
                } else { try pointer_pointee(context.types.store, ba, true, node(parsed, b_id).span) }
                try require_value_type(context, mut body, present(b_elem), a_elem, node(parsed, b_id).span)
            }
            let res = if bv.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            body.record(id, Fact(res, present(Binding.Ext(40u8, 0u8, receiver_id, b_id, NodeId(0u32))), none))
            return ReceiverCall.Checked(res)
        }
    }
    if spelling == b"to_int_unchecked" {
        if !body.unsafe_context {
            throw CheckError(CheckPhase.Unsafe, item.span, "operation requires an unsafe block or unsafe function")
        }
        if arguments.children.begin != arguments.children.end || !callee.kind.is(NodeKind.GenericApply) {
            throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
        }
        let is_float = if let present(v) = input, let present(sc) = value_scalar(context, mut body, v) { sc.is_float() } else { false }
        if !is_float {
            throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
        }
        let gargs = node(parsed, child(parsed, callee, 1u32))
        if gargs.children.end - gargs.children.begin != 1u32 {
            throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
        }
        let targ = try super.super.generic_type_argument(parsed, child(parsed, gargs, 0u32))
        let dt_res = capture super.super.types.nominal_types.signature_type(context.types.store, context.sources, context.declarations, context.layouts,
            context.mounts, context.libraries, context.owner.module_index, targ, true, true, false, false)
        let success(dt) = dt_res else {
            throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
        }
        let target_sc_opt = dt.scalar()
        let present(target_sc) = target_sc_opt else {
            throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
        }
        if target_sc.integer_width() == 0u32 {
            throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
        }
        let res = present(ValueType.Concrete(target_sc))
        body.record(id, Fact(res, present(Binding.NumericCast(receiver_id)), none))
        return ReceiverCall.Checked(res)
    }
    if (spelling == b"make_ascii_lowercase" || spelling == b"make_ascii_uppercase") &&
        arguments.children.begin == arguments.children.end && !body.required_constant,
        let present(val) = input, !value_is_non_scalar(context, val),
        value_scalar(context, mut body, val).or(Scalar.I32).is(Scalar.U8),
        let present(place) = placed.as_view() {
        try loan_place(mut body, place, receiver_id, operand, receiver_node.span, reachable, LoanMode.Exclusive)
        let res = present(ValueType.Concrete(Scalar.Unit))
        body.record(id, Fact(res, present(Binding.AsciiCase(spelling == b"make_ascii_uppercase", receiver_id)), none))
        return ReceiverCall.Checked(res)
    }
    if !body.required_constant, let present(val) = input, !value_is_non_scalar(context, val),
        let sc = value_scalar(context, mut body, val).or(Scalar.I32), sc.integer_width() != 0u32 && integer_method.is_none() {
        if let present(result) = try check_scalar_receiver(context, mut body, id, receiver_id, arguments, member.span, sc, reachable) {
            return result
        }
    }
    if let present(val) = input, let present(sc) = value_scalar(context, mut body, val), sc.is_float() {
        if let present(result) = try check_float_receiver(context, mut body, id, receiver_id, arguments, member.span, sc, reachable) {
            return result
        }
    }
    if integer_bytes {
        if arguments.children.begin != arguments.children.end {
            throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
        }
        let result = if let present(value) = input {
            let scalar = value_scalar(context, mut body, value).or(Scalar.I32)
            if value_is_non_scalar(context, value) || scalar.integer_width() == 0u32 {
                throw CheckError(CheckPhase.Type, callee.span, "unresolved method for this receiver type")
            }
            try require_value_type(context, mut body, input, ValueType.Concrete(scalar), receiver_node.span)
            present(ValueType.Array(nylon_types.ScalarArray(Scalar.U8, (scalar.integer_width() / 8u32) as usize)))
        } else { none }
        body.record(id, Fact(result, present(Binding.IntegerBigEndianBytes), none))
        return ReceiverCall.Checked(result)
    }
    if !body.required_constant && (spelling == b"write_str" || spelling == b"write_char" ||
        spelling == b"write_all" || spelling == b"write_some" || spelling == b"flush") && body.propagating,
        let present(val) = input,
        (match val {
            ValueType.Concrete(Scalar.U8) => true,
            ValueType.ByteSlicePointer(_) | ValueType.MutableBytes(_) => true,
            ValueType.Store(tid) => {
                let (inner, _, _) = store_unwrap_view(context, tid)
                store_is_bytes(context, inner) || (if let present(Scalar.U8) = store_scalar(inner) { true } else { false })
            },
            _ => false
        }) {
        var completes = true
        for ai in arguments.children.begin..arguments.children.end {
            let av = try expression(context, mut body, parsed.children[ai as usize], reachable && completes, false, false, none, false, false, true)
            completes = completes && av.is_present()
        }
        if let present(decl_err) = context.declared_error() {
            try body.add_effect(decl_err, item.span)
        }
        let res = if completes { present(ValueType.Concrete(Scalar.Unit)) } else { none }
        body.record(id, Fact(res, none, none))
        return ReceiverCall.Checked(res)
    }
    if !body.required_constant && !view_measure && !integer_bytes && integer_method.is_none(),
        let present(value) = input, let present(element) = slice_receiver_element(context, value),
        let present(declaration) = try inherent_method_declaration(context, InherentOwner.Slice(element), member, true),
        let present(signature) = context.declarations[declaration.module_index].function_headers[declaration.index].generics.as_view() {
        // A slice method with its own generic parameters (`binary_search_by<F>`, `chunk_by<F>`): the
        // slice view is the instance's receiver, and the call specializes like a generic function call.
        let writes = if let present(recv) = context.declarations[declaration.module_index].function_headers[declaration.index].method_receiver,
            let interfaces.Receiver.Mut = recv.access { true } else { false }
        let writable_array = writes && (if let ValueType.Array(_) = value { true } else { false }) &&
            (if let present(place) = placed.as_view() { place.target.writable } else { false })
        if writes && !writable_array && !is_mutable_slice_value(context, body, receiver_id, value) {
            throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
        }
        if let present(place) = placed.as_view() {
            let mode = if writes { LoanMode.Exclusive } else { LoanMode.Shared }
            try loan_place(mut body, place, receiver_id, operand, receiver_node.span, reachable, mode, true, writes && !writable_array)
        }
        let types = if callee.kind.is(NodeKind.GenericApply) { present(node(parsed, child(parsed, callee, 1u32))) } else { none }
        let checked = try specialize_typed_call(context, mut body, NodeId(id.index), declaration, signature, types, arguments,
            reachable, false, false, none)
        body.record(id, Fact(checked, none, none))
        return ReceiverCall.Checked(checked)
    }
    if !body.required_constant && !view_measure && !integer_bytes && integer_method.is_none(),
        let present(value) = input, let present(element) = slice_receiver_element(context, value),
        let present(target) = try generic_slice_target(context, mut body, callee, member, receiver_node, receiver_id, value, element) {
        return ReceiverCall.Resolve(present(target), true)
    }
    if !body.required_constant && !view_measure && !integer_bytes && integer_method.is_none(), let present(value) = input {
        let typed_target = if let present(scalar) = value_scalar(context, mut body, value) { present(interfaces.Target.Scalar(scalar)) }
            else if let ValueType.Enumeration(enumeration) = value { present(interfaces.Target.Enumeration(enumeration)) }
            else if let ValueType.Store(tid) = value, let present(enumeration) = store_enum_id(context, store_unwrap_view(context, tid).0) {
                present(interfaces.Target.Enumeration(enumeration))
            } else { none }
        if let present(lookup) = typed_target, let present(target) = try typed_witness_method_any(context, lookup, member) {
            if let present(place) = placed.as_view() {
                try loan_place(mut body, place, receiver_id, operand, receiver_node.span, reachable, LoanMode.Shared)
            } else {
                let receiver_index = receiver_id.index
                let _ = body.mutable_arguments.insert(receiver_index, MutArgument.Temporary(receiver_id))
            }
            return ReceiverCall.Resolve(present(target), false)
        }
    }
    let present(method) = integer_method else { throw unsupported(callee.span) }
    let scalar = if let present(value) = input {
        if value_is_non_scalar(context, value) { throw unsupported(callee.span) }
        let scalar = value_scalar(context, mut body, value).or(Scalar.I32)
        if scalar.integer_width() == 0u32 {
            throw CheckError(CheckPhase.Type, callee.span, "unresolved method for this receiver type")
        }
        if method.operand_type(scalar).is_present() {
            try require_value_type(context, mut body, input, ValueType.Concrete(scalar), receiver_node.span)
        }
        scalar
    } else { Scalar.I32 }
    let operand = method.operand_type(scalar)
    if arguments.children.end - arguments.children.begin != operand.is_present() as u32 {
        throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
    }
    let completes = if let present(operand_type) = operand {
        let rhs = child(parsed, arguments, 0u32)
        let right = try expression(context, mut body, rhs, reachable && input.is_present())
        if input.is_present() {
            try require_value_type(context, mut body, right, ValueType.Concrete(operand_type), node(parsed, rhs).span)
        }
        right.is_present()
    } else { true }
    let result = if input.is_present() && completes {
        present(ValueType.Concrete(method.result_type(scalar)))
    } else { none }
    body.record(id, Fact(result, present(Binding.IntegerMethod(method)), none))
    ReceiverCall.Checked(result)
}

fn unsigned_counterpart(sc: Scalar): Scalar {
    match sc {
        Scalar.I8 | Scalar.U8 => Scalar.U8,
        Scalar.I16 | Scalar.U16 => Scalar.U16,
        Scalar.I32 | Scalar.U32 => Scalar.U32,
        Scalar.I64 | Scalar.U64 => Scalar.U64,
        Scalar.I128 | Scalar.U128 => Scalar.U128,
        Scalar.Isize | Scalar.Usize => Scalar.Usize,
        _ => sc
    }
}

fn signed_counterpart(sc: Scalar): Scalar {
    match sc {
        Scalar.U8 | Scalar.I8 => Scalar.I8,
        Scalar.U16 | Scalar.I16 => Scalar.I16,
        Scalar.U32 | Scalar.I32 => Scalar.I32,
        Scalar.U64 | Scalar.I64 => Scalar.I64,
        Scalar.U128 | Scalar.I128 => Scalar.I128,
        Scalar.Usize | Scalar.Isize => Scalar.Isize,
        _ => sc
    }
}

fn scalar_method_opcode(read spelling: [u8]): (u8, u32)? {
    let spelling = read spelling[..]
    if spelling == b"count_zeros" { return present((0u8, 0u32)) }
    if spelling == b"leading_ones" { return present((1u8, 0u32)) }
    if spelling == b"trailing_ones" { return present((2u8, 0u32)) }
    if spelling == b"ilog2" { return present((3u8, 0u32)) }
    if spelling == b"ilog10" { return present((4u8, 0u32)) }
    if spelling == b"is_negative" { return present((5u8, 0u32)) }
    if spelling == b"is_positive" { return present((6u8, 0u32)) }
    if spelling == b"is_power_of_two" { return present((7u8, 0u32)) }
    if spelling == b"signum" { return present((8u8, 0u32)) }
    if spelling == b"abs" { return present((9u8, 0u32)) }
    if spelling == b"saturating_abs" { return present((10u8, 0u32)) }
    if spelling == b"wrapping_abs" { return present((11u8, 0u32)) }
    if spelling == b"saturating_neg" { return present((12u8, 0u32)) }
    if spelling == b"next_power_of_two" { return present((13u8, 0u32)) }
    if spelling == b"unsigned_abs" { return present((14u8, 0u32)) }
    if spelling == b"isolate_lowest_one" { return present((15u8, 0u32)) }
    if spelling == b"isolate_highest_one" { return present((16u8, 0u32)) }
    if spelling == b"checked_neg" { return present((17u8, 0u32)) }
    if spelling == b"checked_abs" { return present((18u8, 0u32)) }
    if spelling == b"checked_next_power_of_two" { return present((19u8, 0u32)) }
    if spelling == b"checked_ilog2" { return present((20u8, 0u32)) }
    if spelling == b"checked_ilog10" { return present((21u8, 0u32)) }
    if spelling == b"wrapping_shl" { return present((22u8, 1u32)) }
    if spelling == b"wrapping_shr" { return present((23u8, 1u32)) }
    if spelling == b"pow" { return present((24u8, 1u32)) }
    if spelling == b"saturating_pow" { return present((25u8, 1u32)) }
    if spelling == b"wrapping_pow" { return present((26u8, 1u32)) }
    if spelling == b"wrapping_div" { return present((27u8, 1u32)) }
    if spelling == b"wrapping_rem" { return present((28u8, 1u32)) }
    if spelling == b"wrapping_div_euclid" { return present((29u8, 1u32)) }
    if spelling == b"wrapping_rem_euclid" { return present((30u8, 1u32)) }
    if spelling == b"saturating_div" { return present((31u8, 1u32)) }
    if spelling == b"abs_diff" { return present((32u8, 1u32)) }
    if spelling == b"div_euclid" { return present((33u8, 1u32)) }
    if spelling == b"rem_euclid" { return present((34u8, 1u32)) }
    if spelling == b"wrapping_add_signed" { return present((35u8, 1u32)) }
    if spelling == b"wrapping_add_unsigned" { return present((36u8, 1u32)) }
    if spelling == b"saturating_add_signed" { return present((37u8, 1u32)) }
    if spelling == b"saturating_add_unsigned" { return present((38u8, 1u32)) }
    if spelling == b"checked_div" { return present((39u8, 1u32)) }
    if spelling == b"checked_rem" { return present((40u8, 1u32)) }
    if spelling == b"checked_div_euclid" { return present((41u8, 1u32)) }
    if spelling == b"checked_rem_euclid" { return present((42u8, 1u32)) }
    if spelling == b"checked_shl" { return present((43u8, 1u32)) }
    if spelling == b"checked_shr" { return present((44u8, 1u32)) }
    if spelling == b"checked_pow" { return present((45u8, 1u32)) }
    if spelling == b"checked_add_signed" { return present((46u8, 1u32)) }
    if spelling == b"checked_add_unsigned" { return present((47u8, 1u32)) }
    if spelling == b"checked_sub_unsigned" { return present((48u8, 1u32)) }
    if spelling == b"checked_ilog" { return present((49u8, 1u32)) }
    if spelling == b"clamp" { return present((50u8, 2u32)) }
    if spelling == b"cast_unsigned" { return present((51u8, 0u32)) }
    if spelling == b"cast_signed" { return present((52u8, 0u32)) }
    if spelling == b"add_unsigned" { return present((53u8, 1u32)) }
    if spelling == b"sub_unsigned" { return present((54u8, 1u32)) }
    if spelling == b"wrapping_sub_unsigned" { return present((55u8, 1u32)) }
    if spelling == b"saturating_sub_unsigned" { return present((56u8, 1u32)) }
    if spelling == b"add_signed" { return present((57u8, 1u32)) }
    if spelling == b"strict_add" { return present((58u8, 1u32)) }
    if spelling == b"strict_sub" { return present((59u8, 1u32)) }
    if spelling == b"strict_mul" { return present((60u8, 1u32)) }
    if spelling == b"strict_div" { return present((61u8, 1u32)) }
    if spelling == b"strict_rem" { return present((62u8, 1u32)) }
    if spelling == b"strict_div_euclid" { return present((63u8, 1u32)) }
    if spelling == b"strict_rem_euclid" { return present((64u8, 1u32)) }
    if spelling == b"strict_neg" { return present((65u8, 0u32)) }
    if spelling == b"strict_abs" { return present((66u8, 0u32)) }
    if spelling == b"strict_shl" { return present((67u8, 1u32)) }
    if spelling == b"strict_shr" { return present((68u8, 1u32)) }
    if spelling == b"strict_pow" { return present((69u8, 1u32)) }
    if spelling == b"strict_add_signed" { return present((70u8, 1u32)) }
    if spelling == b"strict_add_unsigned" { return present((71u8, 1u32)) }
    if spelling == b"strict_sub_unsigned" { return present((72u8, 1u32)) }
    if spelling == b"ilog" { return present((73u8, 1u32)) }
    if spelling == b"midpoint" { return present((74u8, 1u32)) }
    if spelling == b"div_ceil" { return present((75u8, 1u32)) }
    if spelling == b"is_multiple_of" { return present((76u8, 1u32)) }
    if spelling == b"next_multiple_of" { return present((77u8, 1u32)) }
    if spelling == b"checked_next_multiple_of" { return present((78u8, 1u32)) }
    if spelling == b"isqrt" { return present((79u8, 0u32)) }
    if spelling == b"checked_isqrt" { return present((80u8, 0u32)) }
    if spelling == b"is_ascii" { return present((81u8, 0u32)) }
    if spelling == b"is_ascii_whitespace" { return present((82u8, 0u32)) }
    if spelling == b"is_ascii_alphabetic" { return present((83u8, 0u32)) }
    if spelling == b"is_ascii_uppercase" { return present((84u8, 0u32)) }
    if spelling == b"is_ascii_lowercase" { return present((85u8, 0u32)) }
    if spelling == b"is_ascii_digit" { return present((86u8, 0u32)) }
    if spelling == b"is_ascii_alphanumeric" { return present((87u8, 0u32)) }
    if spelling == b"is_ascii_hexdigit" { return present((88u8, 0u32)) }
    if spelling == b"is_ascii_control" { return present((89u8, 0u32)) }
    if spelling == b"is_ascii_graphic" { return present((90u8, 0u32)) }
    if spelling == b"is_ascii_punctuation" { return present((91u8, 0u32)) }
    if spelling == b"to_ascii_uppercase" { return present((92u8, 0u32)) }
    if spelling == b"to_ascii_lowercase" { return present((93u8, 0u32)) }
    if spelling == b"eq_ignore_ascii_case" { return present((94u8, 1u32)) }
    if spelling == b"unchecked_add" { return present((130u8, 1u32)) }
    if spelling == b"unchecked_sub" { return present((131u8, 1u32)) }
    if spelling == b"unchecked_mul" { return present((132u8, 1u32)) }
    if spelling == b"unchecked_neg" { return present((133u8, 0u32)) }
    if spelling == b"unchecked_shl" { return present((134u8, 1u32)) }
    if spelling == b"unchecked_shr" { return present((135u8, 1u32)) }
    if spelling == b"checked_sub_signed" { return present((140u8, 1u32)) }
    if spelling == b"wrapping_sub_signed" { return present((141u8, 1u32)) }
    if spelling == b"saturating_sub_signed" { return present((142u8, 1u32)) }
    if spelling == b"strict_sub_signed" { return present((143u8, 1u32)) }
    if spelling == b"sub_signed" { return present((143u8, 1u32)) }
    if spelling == b"bit_width" { return present((144u8, 0u32)) }
    if spelling == b"unbounded_shl" { return present((145u8, 1u32)) }
    if spelling == b"unbounded_shr" { return present((146u8, 1u32)) }
    if spelling == b"lowest_one" { return present((147u8, 0u32)) }
    if spelling == b"highest_one" { return present((148u8, 0u32)) }
    if spelling == b"checked_signed_diff" { return present((149u8, 1u32)) }
    none
}

fn scalar_overflowing_opcode(read spelling: [u8]): (u8, u32)? {
    let spelling = read spelling[..]
    if spelling == b"overflowing_neg" { return present((100u8, 0u32)) }
    if spelling == b"overflowing_abs" { return present((101u8, 0u32)) }
    if spelling == b"overflowing_div" { return present((102u8, 1u32)) }
    if spelling == b"overflowing_rem" { return present((103u8, 1u32)) }
    if spelling == b"overflowing_div_euclid" { return present((104u8, 1u32)) }
    if spelling == b"overflowing_rem_euclid" { return present((105u8, 1u32)) }
    if spelling == b"overflowing_shl" { return present((106u8, 1u32)) }
    if spelling == b"overflowing_shr" { return present((107u8, 1u32)) }
    if spelling == b"overflowing_pow" { return present((108u8, 1u32)) }
    if spelling == b"overflowing_add_signed" { return present((109u8, 1u32)) }
    if spelling == b"overflowing_add_unsigned" { return present((110u8, 1u32)) }
    if spelling == b"overflowing_sub_unsigned" { return present((111u8, 1u32)) }
    if spelling == b"overflowing_sub_signed" { return present((114u8, 1u32)) }
    if spelling == b"carrying_add" { return present((115u8, 2u32)) }
    if spelling == b"borrowing_sub" { return present((116u8, 2u32)) }
    if spelling == b"carrying_mul" { return present((117u8, 2u32)) }
    none
}

// A float receiver a required constant can evaluate: a float literal (grouped or negated), a float
// constant, or an associated constant of `f32` or `f64` such as `f64.NAN`.
fn constant_float_receiver<region r>(read context: Context<region r>, read body: Body, operand_id: NodeId): bool throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    var current = node(parsed, ungroup(parsed, operand_id))
    while current.kind.is(NodeKind.Unary) && current.children.end - current.children.begin == 1u32 {
        let operation = try operator_span(parsed, current)
        if read bytes[operation.begin as usize..operation.end as usize] != b"-" { return false }
        current = node(parsed, ungroup(parsed, child(parsed, current, 0u32)))
    }
    if current.kind.is(NodeKind.Floating) { return true }
    if current.kind.is(NodeKind.Field) && current.children.end - current.children.begin == 2u32 {
        let owner = node(parsed, child(parsed, current, 0u32))
        if !owner.kind.is(NodeKind.Name) { return false }
        let owner_spelling = read bytes[owner.span.begin as usize..owner.span.end as usize]
        return owner_spelling == b"f32" || owner_spelling == b"f64"
    }
    if !current.kind.is(NodeKind.Name) { return false }
    let spelling = try name(bytes, parsed, current)
    if context.resolve(body, spelling).is_present() { return false }
    if let present(constant) = try constant_target(context, context.owner.module_index, spelling, current.span),
        let ConstantType.Scalar(scalar) = context.constants[constant].ty {
        return scalar.is_float()
    }
    false
}

fn float_method_opcode(read spelling: [u8]): (u8, u32)? {
    let spelling = read spelling[..]
    if spelling == b"is_nan" { return present((0u8, 0u32)) }
    if spelling == b"is_infinite" { return present((1u8, 0u32)) }
    if spelling == b"is_finite" { return present((2u8, 0u32)) }
    if spelling == b"is_subnormal" { return present((3u8, 0u32)) }
    if spelling == b"is_normal" { return present((4u8, 0u32)) }
    if spelling == b"is_sign_negative" { return present((5u8, 0u32)) }
    if spelling == b"is_sign_positive" { return present((6u8, 0u32)) }
    if spelling == b"abs" { return present((7u8, 0u32)) }
    if spelling == b"sqrt" { return present((8u8, 0u32)) }
    if spelling == b"floor" { return present((9u8, 0u32)) }
    if spelling == b"ceil" { return present((10u8, 0u32)) }
    if spelling == b"trunc" { return present((11u8, 0u32)) }
    if spelling == b"round" { return present((12u8, 0u32)) }
    if spelling == b"round_ties_even" { return present((13u8, 0u32)) }
    if spelling == b"sin" { return present((14u8, 0u32)) }
    if spelling == b"cos" { return present((15u8, 0u32)) }
    if spelling == b"exp" { return present((16u8, 0u32)) }
    if spelling == b"exp2" { return present((17u8, 0u32)) }
    if spelling == b"ln" { return present((18u8, 0u32)) }
    if spelling == b"log2" { return present((19u8, 0u32)) }
    if spelling == b"log10" { return present((20u8, 0u32)) }
    if spelling == b"tan" { return present((21u8, 0u32)) }
    if spelling == b"asin" { return present((22u8, 0u32)) }
    if spelling == b"acos" { return present((23u8, 0u32)) }
    if spelling == b"atan" { return present((24u8, 0u32)) }
    if spelling == b"sinh" { return present((25u8, 0u32)) }
    if spelling == b"cosh" { return present((26u8, 0u32)) }
    if spelling == b"tanh" { return present((27u8, 0u32)) }
    if spelling == b"asinh" { return present((28u8, 0u32)) }
    if spelling == b"acosh" { return present((29u8, 0u32)) }
    if spelling == b"atanh" { return present((30u8, 0u32)) }
    if spelling == b"exp_m1" { return present((31u8, 0u32)) }
    if spelling == b"ln_1p" { return present((32u8, 0u32)) }
    if spelling == b"cbrt" { return present((33u8, 0u32)) }
    if spelling == b"fract" { return present((34u8, 0u32)) }
    if spelling == b"recip" { return present((35u8, 0u32)) }
    if spelling == b"signum" { return present((36u8, 0u32)) }
    if spelling == b"to_degrees" { return present((37u8, 0u32)) }
    if spelling == b"to_radians" { return present((38u8, 0u32)) }
    if spelling == b"next_up" { return present((39u8, 0u32)) }
    if spelling == b"next_down" { return present((40u8, 0u32)) }
    if spelling == b"copysign" { return present((41u8, 1u32)) }
    if spelling == b"powf" { return present((42u8, 1u32)) }
    if spelling == b"log" { return present((43u8, 1u32)) }
    if spelling == b"atan2" { return present((44u8, 1u32)) }
    if spelling == b"hypot" { return present((45u8, 1u32)) }
    if spelling == b"min" { return present((46u8, 1u32)) }
    if spelling == b"max" { return present((47u8, 1u32)) }
    if spelling == b"div_euclid" { return present((48u8, 1u32)) }
    if spelling == b"rem_euclid" { return present((49u8, 1u32)) }
    if spelling == b"midpoint" { return present((50u8, 1u32)) }
    if spelling == b"powi" { return present((51u8, 1u32)) }
    if spelling == b"clamp" { return present((52u8, 2u32)) }
    if spelling == b"clone" { return present((56u8, 0u32)) }
    if spelling == b"algebraic_add" { return present((60u8, 1u32)) }
    if spelling == b"algebraic_sub" { return present((61u8, 1u32)) }
    if spelling == b"algebraic_mul" { return present((62u8, 1u32)) }
    if spelling == b"algebraic_div" { return present((63u8, 1u32)) }
    if spelling == b"algebraic_rem" { return present((64u8, 1u32)) }
    none
}

fn check_float_receiver<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    receiver_id: NodeId, arguments: SyntaxNode, member: nylon_foundation.Span, sc: Scalar,
    reachable: bool): ReceiverCall? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let spelling = read bytes[member.begin as usize..member.end as usize]
    let argc = arguments.children.end - arguments.children.begin
    if spelling == b"to_bits" && argc == 0u32 {
        let res = present(ValueType.Concrete(if sc.is(Scalar.F32) { Scalar.U32 } else { Scalar.U64 }))
        body.record(id, Fact(res, present(Binding.Ext(29u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
        return present(ReceiverCall.Checked(res))
    }
    if spelling == b"mul_add" && argc == 2u32 {
        let a_id = child(parsed, arguments, 0u32)
        let b_id = child(parsed, arguments, 1u32)
        let exp = present(ValueType.Concrete(sc))
        let av = try expression(context, mut body, a_id, reachable, false, false, exp)
        if av.is_present() { try require_value_type(context, mut body, av, ValueType.Concrete(sc), node(parsed, a_id).span) }
        let bv = try expression(context, mut body, b_id, reachable && av.is_present(), false, false, exp)
        if bv.is_present() { try require_value_type(context, mut body, bv, ValueType.Concrete(sc), node(parsed, b_id).span) }
        let res = if av.is_present() && bv.is_present() { exp } else { none }
        body.record(id, Fact(res, present(Binding.Ext(43u8, 0u8, receiver_id, a_id, b_id)), none))
        return present(ReceiverCall.Checked(res))
    }
    if (spelling == b"to_be_bytes" || spelling == b"to_le_bytes" || spelling == b"to_ne_bytes") && argc == 0u32 {
        let byte_len = (sc.float_width() / 8u32) as usize
        let res = present(ValueType.Array(nylon_types.ScalarArray(Scalar.U8, byte_len)))
        let op: u8 = if spelling == b"to_be_bytes" { 112u8 } else { 113u8 }
        body.record(id, Fact(res, present(Binding.ScalarMethod(op, receiver_id, NodeId(0u32), NodeId(0u32))), none))
        return present(ReceiverCall.Checked(res))
    }
    if spelling == b"classify" && argc == 0u32 {
        if let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(float_mod) = declared_module(context.sources, *core_root, b"float".to_vec()),
            let present(found) = context.declarations[float_mod.index].type_names.get(b"FpCategory".to_vec()),
            let NominalType.Enumeration(cat_id) = *found {
            let res = present(ValueType.Enumeration(cat_id))
            body.record(id, Fact(res, present(Binding.Ext(44u8, 53u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
            return present(ReceiverCall.Checked(res))
        }
    }
    if spelling == b"total_cmp" && argc == 1u32 {
        let arg0 = child(parsed, arguments, 0u32)
        let av = try expression(context, mut body, arg0, reachable, false, false, present(ValueType.Concrete(sc)))
        try require_value_type(context, mut body, av, ValueType.Concrete(sc), node(parsed, arg0).span)
        if let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(cmp_mod) = declared_module(context.sources, *core_root, b"cmp".to_vec()),
            let present(found) = context.declarations[cmp_mod.index].type_names.get(b"Ordering".to_vec()),
            let NominalType.Enumeration(ord_id) = *found {
            let res = if av.is_present() { present(ValueType.Enumeration(ord_id)) } else { none }
            body.record(id, Fact(res, present(Binding.Ext(44u8, 54u8, receiver_id, arg0, NodeId(0u32))), none))
            return present(ReceiverCall.Checked(res))
        }
    }
    if spelling == b"sin_cos" && argc == 0u32 {
        let c0 = ValueType.Concrete(sc)
        let c1 = ValueType.Concrete(sc)
        let tuple_id = if let present(key) = tuple_key_from_values(context.types.store, [c0, c1]),
            let present(tid) = context.tuples.get(key) {
            *tid
        } else {
            body.product_demand = present(ProductDemand.TupleExpr(context.owner.module_index, id,
                alloc.vec.from_array([c0, c1]), member))
            throw unsupported(member)
        }
        let res = present(ValueType.Product(tuple_id))
        body.record(id, Fact(res, present(Binding.Ext(44u8, 55u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
        return present(ReceiverCall.Checked(res))
    }
    if let present((op, expected_argc)) = float_method_opcode(spelling) {
        if argc != expected_argc {
            throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
        }
        let exp_arg_sc = if op == 51u8 { Scalar.I32 } else { sc }
        let exp_arg = ValueType.Concrete(exp_arg_sc)
        var completes = true
        for ai in arguments.children.begin..arguments.children.end {
            let arg_node = parsed.children[ai as usize]
            let av = try expression(context, mut body, arg_node, reachable && completes, false, false, present(exp_arg))
            try require_value_type(context, mut body, av, exp_arg, node(parsed, arg_node).span)
            completes = completes && av.is_present()
        }
        let res: ValueType? = if !completes { none }
            else if op <= 6u8 { present(ValueType.Concrete(Scalar.Bool)) }
            else { present(ValueType.Concrete(sc)) }
        let arg0 = if expected_argc >= 1u32 { child(parsed, arguments, 0u32) } else { NodeId(0u32) }
        let arg1 = if expected_argc >= 2u32 { child(parsed, arguments, 1u32) } else { NodeId(0u32) }
        body.record(id, Fact(res, present(Binding.Ext(44u8, op, receiver_id, arg0, arg1)), none))
        return present(ReceiverCall.Checked(res))
    }
    none
}

fn check_scalar_receiver<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    receiver_id: NodeId, arguments: SyntaxNode, member: nylon_foundation.Span, sc: Scalar,
    reachable: bool): ReceiverCall? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let spelling = read bytes[member.begin as usize..member.end as usize]
    let argc = arguments.children.end - arguments.children.begin
    if (spelling == b"to_le_bytes" || spelling == b"to_ne_bytes") && argc == 0u32 {
        let res = present(ValueType.Array(nylon_types.ScalarArray(Scalar.U8, (sc.integer_width() / 8u32) as usize)))
        body.record(id, Fact(res, present(Binding.ScalarMethod(113u8, receiver_id, NodeId(0u32), NodeId(0u32))), none))
        return present(ReceiverCall.Checked(res))
    }
    if let present((op, expected_argc)) = scalar_method_opcode(spelling) {
        if op >= 81u8 && op <= 94u8 && !sc.is(Scalar.U8) {
            throw CheckError(CheckPhase.Type, member, "unresolved method for this receiver type")
        }
        if (op == 51u8 || (op >= 53u8 && op <= 56u8) || op == 66u8 || op == 71u8 || op == 72u8) && !sc.is_signed() {
            throw CheckError(CheckPhase.Type, member, "unresolved method for this receiver type")
        }
        if (op == 52u8 || op == 57u8 || op == 70u8 || (op >= 75u8 && op <= 78u8) || (op >= 140u8 && op <= 143u8) || op == 149u8) && sc.is_signed() {
            throw CheckError(CheckPhase.Type, member, "unresolved method for this receiver type")
        }
        if (op >= 130u8 && op <= 135u8) || (op >= 140u8 && op <= 149u8) {
            if sc.integer_width() == 0u32 {
                throw CheckError(CheckPhase.Type, member, "unresolved method for this receiver type")
            }
        }
        if op >= 130u8 && op <= 135u8 {
            // Unsafe contract: the exact result fits (add/sub/mul/neg) or the count is below the width (shl/shr).
            try require_call_safety(true, body.unsafe_context, member)
        }
        if argc != expected_argc {
            throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
        }
        let exp_arg_sc: Scalar = if op == 134u8 || op == 135u8 || op == 145u8 || op == 146u8 || op == 22u8 || op == 23u8 || op == 24u8 || op == 25u8 || op == 26u8 ||
            op == 43u8 || op == 44u8 || op == 45u8 || op == 67u8 || op == 68u8 || op == 69u8 { Scalar.U32 }
            else if op == 35u8 || op == 37u8 || op == 46u8 || op == 57u8 || op == 70u8 || (op >= 140u8 && op <= 143u8) { signed_counterpart(sc) }
            else if op == 36u8 || op == 38u8 || op == 47u8 || op == 48u8 ||
                (op >= 53u8 && op <= 56u8) || op == 71u8 || op == 72u8 { unsigned_counterpart(sc) }
            else { sc }
        let exp_arg = ValueType.Concrete(exp_arg_sc)
        var completes = true
        for ai in arguments.children.begin..arguments.children.end {
            let arg_node = parsed.children[ai as usize]
            let av = try expression(context, mut body, arg_node, reachable && completes, false, false, present(exp_arg))
            try require_value_type(context, mut body, av, exp_arg, node(parsed, arg_node).span)
            completes = completes && av.is_present()
        }
        let res: ValueType? = if !completes { none }
            else if op <= 4u8 || op == 73u8 || op == 144u8 { present(ValueType.Concrete(Scalar.U32)) }
            else if (op >= 5u8 && op <= 7u8) || op == 76u8 || (op >= 81u8 && op <= 91u8) || op == 94u8 {
                present(ValueType.Concrete(Scalar.Bool))
            }
            else if op == 14u8 || op == 32u8 || op == 51u8 { present(ValueType.Concrete(unsigned_counterpart(sc))) }
            else if op == 52u8 { present(ValueType.Concrete(signed_counterpart(sc))) }
            else if op == 20u8 || op == 21u8 || op == 49u8 || op == 147u8 || op == 148u8 { present(ValueType.Optional(nylon_types.CopyPayload.Scalar(Scalar.U32))) }
            else if op == 149u8 { present(ValueType.Optional(nylon_types.CopyPayload.Scalar(signed_counterpart(sc)))) }
            else if (op >= 17u8 && op <= 19u8) || (op >= 39u8 && op <= 48u8) || op == 78u8 || op == 80u8 || op == 140u8 {
                present(ValueType.Optional(nylon_types.CopyPayload.Scalar(sc)))
            }
            else { present(ValueType.Concrete(sc)) }
        let arg0 = if expected_argc >= 1u32 { child(parsed, arguments, 0u32) } else { NodeId(0u32) }
        let arg1 = if expected_argc >= 2u32 { child(parsed, arguments, 1u32) } else { NodeId(0u32) }
        body.record(id, Fact(res, present(Binding.ScalarMethod(op, receiver_id, arg0, arg1)), none))
        return present(ReceiverCall.Checked(res))
    }
    if spelling == b"carrying_mul_add" {
        if sc.is_signed() { throw CheckError(CheckPhase.Type, member, "unresolved method for this receiver type") }
        if argc != 3u32 {
            throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
        }
        let digit = ValueType.Concrete(sc)
        var completes = true
        for ai in arguments.children.begin..arguments.children.end {
            let arg_node = parsed.children[ai as usize]
            let av = try expression(context, mut body, arg_node, reachable && completes, false, false, present(digit))
            try require_value_type(context, mut body, av, digit, node(parsed, arg_node).span)
            completes = completes && av.is_present()
        }
        let tuple_id = if let present(key) = tuple_key_from_values(context.types.store, [digit, digit]),
            let present(tid) = context.tuples.get(key) {
            *tid
        } else {
            body.product_demand = present(ProductDemand.TupleExpr(context.owner.module_index, id,
                alloc.vec.from_array([digit, digit]), member))
            throw unsupported(member)
        }
        let res = if completes { present(ValueType.Product(tuple_id)) } else { none }
        body.record(id, Fact(res, present(Binding.ScalarMulAdd(receiver_id, child(parsed, arguments, 0u32),
            child(parsed, arguments, 1u32), child(parsed, arguments, 2u32))), none))
        return present(ReceiverCall.Checked(res))
    }
    if let present((op, expected_argc)) = scalar_overflowing_opcode(spelling) {
        if (op == 101u8 || op == 110u8 || op == 111u8) && !sc.is_signed() {
            throw CheckError(CheckPhase.Type, member, "unresolved method for this receiver type")
        }
        if (op == 109u8 || op == 114u8 || (op >= 115u8 && op <= 117u8)) && sc.is_signed() {
            throw CheckError(CheckPhase.Type, member, "unresolved method for this receiver type")
        }
        if argc != expected_argc {
            throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
        }
        let exp_arg_sc: Scalar = if op == 106u8 || op == 107u8 || op == 108u8 { Scalar.U32 }
            else if op == 109u8 || op == 114u8 { signed_counterpart(sc) }
            else if op == 110u8 || op == 111u8 { unsigned_counterpart(sc) }
            else { sc }
        var completes = true
        if expected_argc >= 1u32 {
            let arg0 = child(parsed, arguments, 0u32)
            let exp_arg = ValueType.Concrete(exp_arg_sc)
            let av = try expression(context, mut body, arg0, reachable, false, false, present(exp_arg))
            try require_value_type(context, mut body, av, exp_arg, node(parsed, arg0).span)
            completes = av.is_present()
        }
        if expected_argc >= 2u32 {
            // The second digit of carry/borrow arithmetic: a flag for add/sub, a digit for the product.
            let arg1 = child(parsed, arguments, 1u32)
            let exp_second = if op == 117u8 { ValueType.Concrete(sc) } else { ValueType.Concrete(Scalar.Bool) }
            let bv = try expression(context, mut body, arg1, reachable && completes, false, false, present(exp_second))
            try require_value_type(context, mut body, bv, exp_second, node(parsed, arg1).span)
            completes = completes && bv.is_present()
        }
        let c0 = ValueType.Concrete(sc)
        let c1 = if op == 117u8 { ValueType.Concrete(sc) } else { ValueType.Concrete(Scalar.Bool) }
        let tuple_id = if let present(key) = tuple_key_from_values(context.types.store, [c0, c1]),
            let present(tid) = context.tuples.get(key) {
            *tid
        } else {
            body.product_demand = present(ProductDemand.TupleExpr(context.owner.module_index, id,
                alloc.vec.from_array([c0, c1]), member))
            throw unsupported(member)
        }
        let res = if completes { present(ValueType.Product(tuple_id)) } else { none }
        let arg0 = if expected_argc >= 1u32 { child(parsed, arguments, 0u32) } else { NodeId(0u32) }
        let arg1 = if expected_argc >= 2u32 { child(parsed, arguments, 1u32) } else { NodeId(0u32) }
        body.record(id, Fact(res, present(Binding.ScalarMethod(op, receiver_id, arg0, arg1)), none))
        return present(ReceiverCall.Checked(res))
    }
    let ovf_1 = argc == 1u32 && (spelling == b"overflowing_add" || spelling == b"overflowing_sub" || spelling == b"overflowing_mul")
    if ovf_1 {
        let arg0 = child(parsed, arguments, 0u32)
        let exp_arg = ValueType.Concrete(sc)
        let av = try expression(context, mut body, arg0, reachable, false, false, present(exp_arg))
        try require_value_type(context, mut body, av, exp_arg, node(parsed, arg0).span)
        let c0 = ValueType.Concrete(sc)
        let c1 = ValueType.Concrete(Scalar.Bool)
        let tuple_id = if let present(key) = tuple_key_from_values(context.types.store, [c0, c1]),
            let present(tid) = context.tuples.get(key) {
            *tid
        } else {
            body.product_demand = present(ProductDemand.TupleExpr(context.owner.module_index, id,
                alloc.vec.from_array([c0, c1]), member))
            throw unsupported(member)
        }
        let res = if av.is_present() { present(ValueType.Product(tuple_id)) } else { none }
        let kind: u8 = if spelling == b"overflowing_add" { 9u8 } else if spelling == b"overflowing_sub" { 10u8 } else { 11u8 }
        body.record(id, Fact(res, present(Binding.Ext(kind, 1u8, receiver_id, arg0, NodeId(0u32))), none))
        return present(ReceiverCall.Checked(res))
    }
    let u32_0 = argc == 0u32 && (spelling == b"count_ones" || spelling == b"leading_zeros")
    let self_0 = argc == 0u32 && (spelling == b"reverse_bits" || spelling == b"swap_bytes" ||
        spelling == b"to_be" || spelling == b"to_le" || spelling == b"wrapping_neg" || spelling == b"clone")
    let self_1 = argc == 1u32 && (spelling == b"rotate_left" ||
        spelling == b"saturating_add" || spelling == b"saturating_sub" || spelling == b"saturating_mul" ||
        spelling == b"min" || spelling == b"max")
    let opt_1 = argc == 1u32 && (spelling == b"checked_add" || spelling == b"checked_sub" || spelling == b"checked_mul")
    if u32_0 || self_0 || self_1 || opt_1 {
        var completes = true
        for ai in arguments.children.begin..arguments.children.end {
            let arg_node = parsed.children[ai as usize]
            let exp_arg = if spelling == b"rotate_left" { ValueType.Concrete(Scalar.U32) } else { ValueType.Concrete(sc) }
            let av = try expression(context, mut body, arg_node, reachable && completes, false, false, present(exp_arg))
            try require_value_type(context, mut body, av, exp_arg, node(parsed, arg_node).span)
            completes = completes && av.is_present()
        }
        let res = if !completes { none }
            else if u32_0 { present(ValueType.Concrete(Scalar.U32)) }
            else if opt_1 { present(ValueType.Optional(nylon_types.CopyPayload.Scalar(sc))) }
            else { present(ValueType.Concrete(sc)) }
        let op_bind = if argc == 1u32 {
            let arg0 = child(parsed, arguments, 0u32)
            if spelling == b"checked_add" { present(Binding.Ext(9u8, 0u8, receiver_id, arg0, NodeId(0u32))) }
            else if spelling == b"checked_sub" { present(Binding.Ext(10u8, 0u8, receiver_id, arg0, NodeId(0u32))) }
            else if spelling == b"checked_mul" { present(Binding.Ext(11u8, 0u8, receiver_id, arg0, NodeId(0u32))) }
            else if spelling == b"saturating_add" { present(Binding.Ext(12u8, 0u8, receiver_id, arg0, NodeId(0u32))) }
            else if spelling == b"saturating_sub" { present(Binding.Ext(13u8, 0u8, receiver_id, arg0, NodeId(0u32))) }
            else if spelling == b"saturating_mul" { present(Binding.Ext(14u8, 0u8, receiver_id, arg0, NodeId(0u32))) }
            else if spelling == b"rotate_left" { present(Binding.Ext(16u8, 0u8, receiver_id, arg0, NodeId(0u32))) }
            else { none }
        } else {
            if spelling == b"count_ones" { present(Binding.Ext(15u8, 0u8, receiver_id, NodeId(0u32), NodeId(0u32))) }
            else if spelling == b"leading_zeros" { present(Binding.Ext(15u8, 1u8, receiver_id, NodeId(0u32), NodeId(0u32))) }
            else if spelling == b"swap_bytes" || spelling == b"to_be" { present(Binding.Ext(15u8, 2u8, receiver_id, NodeId(0u32), NodeId(0u32))) }
            else if spelling == b"reverse_bits" { present(Binding.Ext(15u8, 3u8, receiver_id, NodeId(0u32), NodeId(0u32))) }
            else if spelling == b"to_le" || spelling == b"clone" { present(Binding.Ext(15u8, 4u8, receiver_id, NodeId(0u32), NodeId(0u32))) }
            else { none }
        }
        body.record(id, Fact(res, op_bind, none))
        return present(ReceiverCall.Checked(res))
    }
    if argc == 1u32 && spelling == b"cmp" {
        let arg0 = child(parsed, arguments, 0u32)
        let av = try expression(context, mut body, arg0, reachable, false, false, present(ValueType.Concrete(sc)))
        try require_value_type(context, mut body, av, ValueType.Concrete(sc), node(parsed, arg0).span)
        if let present(core_root) = context.libraries.get(b"core".to_vec()),
            let present(cmp_mod) = declared_module(context.sources, *core_root, b"cmp".to_vec()),
            let present(found) = context.declarations[cmp_mod.index].type_names.get(b"Ordering".to_vec()),
            let NominalType.Enumeration(ord_id) = *found {
            let res = if av.is_present() { present(ValueType.Enumeration(ord_id)) } else { none }
            body.record(id, Fact(res, present(Binding.Ext(37u8, 0u8, receiver_id, arg0, NodeId(0u32))), none))
            return present(ReceiverCall.Checked(res))
        }
    }
    none
}
