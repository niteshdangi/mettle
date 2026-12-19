import alloc.hash_map.Map
import alloc.vec.{ List, with_capacity }
import core.text.Text
import nylon_foundation.{ Diagnostics, Span }
import nylon_syntax.{ Kind, NodeId, NodeKind, SyntaxNode, byte_string_length, character_value }
import nylon_types.{ DataType, FieldType, Pointee, PointerAccess, Scalar, SliceBacking, SliceElement, TypeIdentity }
import super.loans.{ LoanMode }
import super.super.{ ArrayOperand, Binding, Body, CheckError, CheckPhase, CheckReason, Constant, ConstantType, Context, Fact, FunctionId, GenericArgument, Literal, NominalType, ProductDemand, Specialization, SpecializationArguments, SpecializedEffect, ValueType, atomic_path, byte_slice_annotation, check_slice_range, checked_fact, checked_place, child, const_array_count, constant_target, constructor_field, declared_module, dependent_product_instance, enumeration, expression, field_value_base, finish_expression, floating_literal, function_target, generic_call_argument, generic_type_argument, has_generic_extension_member, integer, module_target, name, node, operator_span, owned_product_field_place, place_is_borrowed, place_key, primitive_scalar, product_field, product_pointee, require_borrow_field, require_type, scalar_array_annotation, scalar_type, signature_type, source_file, substitute, take_owned_place, thin_pointer_access, ungroup }
import super.super.InherentOwner
import super.super.resolution.name_lookup.{ associated_constant_target, inherent_constant_lookup }
import super.patterns.arm_bindings.{ enum_owner, enum_type }
import super.places.{ has_destructor, indexed_loan_base, loan_place }
import super.super.types.nominal_types.static_read_pointee
import super.super.types.type_resolution.copy_payload_from_pointee
import super.super.interface_solving.interfaces
import super.store_support.{ identity_to_value_type, is_mutable_slice_value, mode_is_mut, require_value_type, scalar_to_store, store_cast_allowed, store_deref_info, store_enum_id, store_field_info, store_index_info, store_is_bytes, store_is_text, store_pointer_cast_allowed, store_product_id, store_scalar, store_types_compatible, store_unify, store_unwrap_view, store_value_type, value_is_non_scalar, value_is_owned, value_scalar, value_type_to_store_id }
import super.super.error_reporting.{ unsupported_constant_expression }
import super.super.syntax_access.unsupported_reason

internal fn is_immutable_static_decl<region r>(read context: Context<region r>, constant: Constant): bool {
    if constant.module_index >= context.sources.len() { return false }
    let src = source_file(context.sources, constant.module_index)
    let parsed = read src.syntax
    let bytes = src.bytes.as_slice()
    for ni in 0usize..parsed.nodes.len() {
        let candidate = parsed.nodes[ni]
        if !candidate.kind.is(NodeKind.Static) || candidate.children.end <= candidate.children.begin { continue }
        let last_child = parsed.children[(candidate.children.end - 1u32) as usize]
        if last_child.index != constant.initializer.index { continue }
        var has_mut = false
        for ci in candidate.children.begin..candidate.children.end {
            let cn = node(parsed, parsed.children[ci as usize])
            if cn.kind.is(NodeKind.Modifier) &&
                read bytes[cn.span.begin as usize..cn.span.end as usize] == b"mut" {
                has_mut = true
                break
            }
        }
        return !has_mut
    }
    false
}

// The `core.ops.Index` interface, when the core library is loaded.
fn core_index_interface<region r>(read context: Context<region r>): interfaces.InterfaceId? {
    let present(core_root) = context.libraries.get(b"core".to_vec()) else { return none }
    let present(ops_mod) = declared_module(context.sources, *core_root, b"ops".to_vec()) else { return none }
    let present(nominal) = context.declarations[ops_mod.index].type_names.get(b"Index".to_vec()) else { return none }
    let NominalType.Interface(contract) = *nominal else { return none }
    present(contract)
}

// A unary operator on a product selects its core.ops overload (`Not.not` or `Neg.neg`).
fn unary_operator_overload<region r>(read context: Context<region r>, value: ValueType, read iface_name: List<u8>,
    read method_name: List<u8>, at: Span): FunctionId? {
    let present(core_root) = context.libraries.get(b"core".to_vec()) else { return none }
    let present(ops_mod) = declared_module(context.sources, *core_root, b"ops".to_vec()) else { return none }
    let present(nominal) = context.declarations[ops_mod.index].type_names.get(iface_name) else { return none }
    let NominalType.Interface(contract) = *nominal else { return none }
    let product = match value {
        ValueType.Product(p) | ValueType.ReadProduct(p) => present(p),
        ValueType.Store(tid) => {
            let (inner, _, _) = store_unwrap_view(context, tid)
            store_product_id(context, inner)
        },
        _ => none
    }
    let present(p) = product else { return none }
    match capture context.declarations[contract.module_index].interfaces.select(
        contract.index, interfaces.Target.Product(p), List<Pointee>(), method_name, at) {
        success(fn_id) => present(fn_id),
        failure(_) => none
    }
}

fn resolve_local_binding(read body: Body, read spelling: List<u8>): super.super.Local? {
    if let present(symbol) = body.symbols.get(spelling) {
        let visible = body.visible[*symbol]
        if visible != 0usize { return present(body.bindings[visible - 1usize]) }
    }
    none
}

fn repeat_copy_payload_is_copy<region r>(read context: Context<region r>, payload: nylon_types.CopyPayload): bool {
    match payload {
        nylon_types.CopyPayload.Scalar(_) | nylon_types.CopyPayload.Callable(_) | nylon_types.CopyPayload.Text => true,
        nylon_types.CopyPayload.Product(p) => context.declarations[p.module_index].products[p.index].copyable,
        nylon_types.CopyPayload.Enumeration(e) => context.declarations[e.module_index].enumerations[e.index].copyable,
        nylon_types.CopyPayload.Store(tid) => context.types.store.is_copy(tid),
        nylon_types.CopyPayload.ReadProduct(_) | nylon_types.CopyPayload.ReadEnumeration(_) | nylon_types.CopyPayload.Erased(_) => false
    }
}

fn repeat_element_is_copy<region r>(read context: Context<region r>, ty: ValueType): bool {
    match ty {
        ValueType.Product(p) => context.declarations[p.module_index].products[p.index].copyable,
        ValueType.Enumeration(e) => context.declarations[e.module_index].enumerations[e.index].copyable,
        ValueType.Optional(cp) => repeat_copy_payload_is_copy(context, cp),
        ValueType.Store(tid) => context.types.store.is_copy(tid),
        ValueType.Text(_) => true,
        // Scalar arrays are copied element by element: `[[0u8; 300]; 300]`.
        ValueType.Array(_) | ValueType.ByteArray(_) => true,
        _ => false
    }
}

fn concrete_nominal_array<region r>(read context: Context<region r>, mut body: Body,
    ty: ValueType, count: usize, span: Span): ValueType? throws CheckError {
    let present(product) = match ty {
        ValueType.Product(id) => present(id),
        _ => none
    } else { return none }
    let header = read context.declarations[product.module_index].products[product.index]
    if !header.parameters.is_empty() || !header.regions.is_empty() { return none }
    let present(element) = context.types.product_type(product) else { return none }
    if let present(found) = context.types.store.find_array_type(element, count as u64) {
        return present(ValueType.Store(found.id()))
    }
    body.product_demand = present(ProductDemand.StoredArray(element, count, span))
    throw unsupported_reason(span, CheckReason.UnsupportedNominalArray)
}

pub parent fn deferred_constant_type<region r>(read context: Context<region r>, constant: Constant, span: Span): ValueType throws CheckError {
    let ann_id = match constant.ty {
        ConstantType.Deferred(id) => id,
        ConstantType.StaticProduct(id, _, _) => id,
        _ => throw unsupported_reason(span, CheckReason.UnsupportedConstantType)
    }
    let owner = constant.module_index
    let src = source_file(context.sources, owner)
    let parsed = read src.syntax
    let bytes = src.bytes.as_slice()
    let ann = node(parsed, ann_id)
    let owner_mounts = read context.package_mounts[context.sources[owner].package_index]
    if ann.kind.is(NodeKind.TypeArray) {
        if let success(arr) = capture scalar_array_annotation(bytes, parsed, ann) {
            return ValueType.Array(arr)
        }
        let elem = node(parsed, child(parsed, ann, 0u32))
        let extent = node(parsed, child(parsed, ann, 1u32))
        let count = match capture const_array_count(context, owner, extent) {
            success(n) => n,
            failure(error) => {
                if let CheckPhase.Feature = error.phase {
                    try require_acyclic_static_count(context, owner, ann, extent)
                }
                throw error
            }
        }
        if let success(sc) = capture scalar_type(bytes, elem) {
            let arr = nylon_types.ScalarArray(sc, count)
            return ValueType.Array(arr)
        }
        let elem_dt = try signature_type(context.types.store, context.sources, context.declarations, context.layouts,
            owner_mounts, context.libraries, owner, elem, true, true, false, true)
        let present(se) = context.types.store.slice_element_from_data(elem_dt) else { throw unsupported_reason(ann.span, CheckReason.UnsupportedConstantType) }
        return ValueType.TrackedSlice(se, SliceBacking.Static)
    }
    if let present(pt) = try static_read_pointee(bytes, parsed, ann), pt.kind.is(NodeKind.TypeSlice) {
        if byte_slice_annotation(bytes, parsed, pt) {
            return ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)
        }
        let elem = node(parsed, child(parsed, pt, 0u32))
        let elem_dt = try signature_type(context.types.store, context.sources, context.declarations, context.layouts,
            owner_mounts, context.libraries, owner, elem, true, true, false, true)
        let present(se) = context.types.store.slice_element_from_data(elem_dt) else { throw unsupported_reason(ann.span, CheckReason.UnsupportedConstantType) }
        return ValueType.TrackedSlice(se, SliceBacking.Static)
    }
    if ann.kind.is(NodeKind.TypeTuple) && ann.children.begin == ann.children.end {
        return ValueType.Concrete(Scalar.Unit)
    }
    let dt = try signature_type(context.types.store, context.sources, context.declarations, context.layouts,
        owner_mounts, context.libraries, owner, ann, true, true, false, true)
    ValueType.from_data(context.types.store, dt)
}

// A constant's array length that calls a const function which reads the constant itself (directly
// or through the functions it calls) needs the constant's type to compute that type.
fn require_acyclic_static_count<region r>(read context: Context<region r>, owner: usize, annotation: SyntaxNode,
    extent: SyntaxNode): Unit throws CheckError {
    let source = source_file(context.sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var found = false
    var declaration = extent
    for position in 0usize..parsed.nodes.len() {
        let candidate = parsed.nodes[position]
        if (candidate.kind.is(NodeKind.Constant) || candidate.kind.is(NodeKind.Static)) &&
            candidate.span.begin <= annotation.span.begin && annotation.span.end <= candidate.span.end {
            declaration = candidate
            found = true
        }
    }
    if !found { return }
    var constant_name = List<u8>()
    var named = false
    for position in declaration.children.begin..declaration.children.end {
        let part = node(parsed, parsed.children[position as usize])
        if !named && part.kind.is(NodeKind.Name) {
            constant_name = try name(bytes, parsed, part)
            named = true
        }
    }
    if !named { return }
    let extent_begin = extent.span.begin
    var pending = List<Span>()
    pending.push(extent.span)
    var visited = List<List<u8>>()
    while let present(area) = pending.pop() {
        if visited.len() > 64usize { return }
        for position in 0usize..parsed.nodes.len() {
            let candidate = parsed.nodes[position]
            if candidate.span.begin < area.begin || candidate.span.end > area.end { continue }
            if candidate.kind.is(NodeKind.Name) && area.begin != extent_begin {
                let spelling = try name(bytes, parsed, candidate)
                if spelling.as_slice() == constant_name.as_slice() {
                    throw CheckError(CheckPhase.Constant, declaration.span, "cycle in required static type")
                }
                continue
            }
            if !candidate.kind.is(NodeKind.Call) || candidate.children.end == candidate.children.begin { continue }
            let callee = node(parsed, child(parsed, candidate, 0u32))
            if !callee.kind.is(NodeKind.Name) { continue }
            let callee_name = try name(bytes, parsed, callee)
            var seen = false
            for earlier in visited.as_slice() {
                if earlier.as_slice() == callee_name.as_slice() { seen = true }
            }
            if seen { continue }
            for at in 0usize..parsed.nodes.len() {
                let function = parsed.nodes[at]
                if !function.kind.is(NodeKind.Function) { continue }
                var matches = false
                for part_at in function.children.begin..function.children.end {
                    let part = node(parsed, parsed.children[part_at as usize])
                    if part.kind.is(NodeKind.Name) {
                        let function_name = try name(bytes, parsed, part)
                        matches = function_name.as_slice() == callee_name.as_slice()
                        break
                    }
                }
                if matches { pending.push(function.span) }
            }
            visited.push(callee_name)
        }
    }
}

internal fn value_expression<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    id: NodeId, reachable: bool, byte_view: bool, expected_value: ValueType?,
    capturing: bool, projecting: bool, scoped_argument: bool, array_operand: ArrayOperand): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    var binding: Binding? = none
    let scalar = match item.kind {
        NodeKind.Closure => { return try closure_expression(context, mut body, item, id, reachable, expected_value) },
        NodeKind.Interpolation => {
            throw CheckError(CheckPhase.Type, item.span, "an f-string can only be passed to a 'format' parameter")
        },
        NodeKind.Integer | NodeKind.Unary => { return try check_unary(context, mut body, item, id, reachable, byte_view, expected_value) },
        NodeKind.Floating => {
            let span = item.span
            let (scalar, bits) = try floating_literal(read bytes[span.begin as usize..span.end as usize], expected_value, span)
            let value = present(ValueType.Concrete(scalar))
            body.record(id, Fact(value, none, present(bits as u128)))
            return value
        },
        NodeKind.Character | NodeKind.Byte => {
            let is_byte = item.kind.is(NodeKind.Byte)
            let span = item.span
            var diagnostics = Diagnostics()
            let present(code) = character_value(read bytes[span.begin as usize..span.end as usize], is_byte, span, mut diagnostics) else {
                let issue = diagnostics.issues[0usize]
                throw CheckError(CheckPhase.Lex, issue.span, issue.message)
            }
            let value = present(ValueType.Concrete(if is_byte { Scalar.U8 } else { Scalar.Char }))
            body.record(id, Fact(value, none, present(code as u128)))
            return value
        },
        NodeKind.Boolean => present(ValueType.Concrete(Scalar.Bool)),
        NodeKind.Text => {
            if !parsed.tokens[item.tokens.begin as usize].kind.is(Kind.PrefixedText) {
                body.record(id, Fact(present(ValueType.Text(SliceBacking.Static)), none, none))
                return present(ValueType.Text(SliceBacking.Static))
            }
            let span = item.span
            var diagnostics = Diagnostics()
            let present(length) = byte_string_length(read bytes[span.begin as usize..span.end as usize],
                span, mut diagnostics) else {
                let issue = diagnostics.issues[0usize]
                throw CheckError(CheckPhase.Lex, issue.span, issue.message)
            }
            present(ValueType.ByteArray(length))
        },
        NodeKind.Array | NodeKind.Repeat => {
            let repeat = item.kind.is(NodeKind.Repeat)
            let count = if repeat {
                let count_id = child(parsed, item, 1u32)
                let resolved = match capture const_array_count(context, context.owner.module_index, node(parsed, count_id)) {
                    success(count) => count,
                    failure(error) => {
                        // A repetition count wider than 64 bits is the seed's array length limit.
                        if error.reason.is(CheckReason.ArraySize) {
                            throw CheckError(CheckPhase.Limit, item.span, "array length limit exceeded")
                        }
                        throw error
                    }
                }
                body.record(count_id, Fact(present(ValueType.Concrete(Scalar.Usize)), none, present(resolved as u128)))
                resolved
            } else { (item.children.end - item.children.begin) as usize }
            var element = match expected_value {
                present(ValueType.Array(array)) => present(ValueType.Concrete(array.element)),
                present(ValueType.TrackedSlice(se, _)) => present(ValueType.from_data(context.types.store, context.types.store.slice_element_value_type(se))),
                present(ValueType.Store(tid)) => {
                    if let present((elem_tid, _, _)) = store_index_info(context, tid) {
                        present(store_value_type(context, elem_tid))
                    } else { none }
                },
                _ => none
            }
            var completes = true
            let end = if repeat { item.children.begin + 1u32 } else { item.children.end }
            for position in item.children.begin..end {
                let operand = parsed.children[position as usize]
                let value = try expression(context, mut body, operand, reachable && completes, false, false, element)
                completes = completes && value.is_present()
                if let present(ty) = element {
                    if let ValueType.Optional(cp) = ty, let present(av) = value, av.optional().is_none() {
                        try require_value_type(context, mut body, value, ValueType.from_data(context.types.store, context.types.store.copy_value_type(cp)), node(parsed, operand).span)
                    } else if let ValueType.Store(tid) = ty,
                        let present(payload_tid) = context.types.store.optional_payload(tid),
                        let present(av) = value, av.optional().is_none(),
                        !(if let ValueType.Store(atid) = av { context.types.store.is_optional(atid) } else { false }) {
                        try require_value_type(context, mut body, value, store_value_type(context, payload_tid), node(parsed, operand).span)
                    } else {
                        try require_value_type(context, mut body, value, ty, node(parsed, operand).span)
                    }
                }
                else if value.is_present() { element = value }
            }
            if !completes { none } else {
                let present(ty) = element else {
                    throw CheckError(CheckPhase.Type, item.span, "cannot infer element type of empty array")
                }
                if value_is_non_scalar(context, ty) {
                    if repeat && !repeat_element_is_copy(context, ty) {
                        throw CheckError(CheckPhase.Ownership, item.span, "array repetition requires Copy elements")
                    }
                    if let present(ValueType.Store(etid)) = expected_value, context.types.store.is_array(etid) {
                        present(ValueType.Store(etid))
                    } else {
                        let contextual_slice = if let present(ValueType.TrackedSlice(_, _)) = expected_value { true }
                            else if let present(ValueType.Store(tid)) = expected_value { context.types.store.is_slice(tid) }
                            else { false }
                        if !contextual_slice, let present(array) = try concrete_nominal_array(context, mut body, ty, count, item.span) {
                            present(array)
                        } else {
                            match ty {
                                ValueType.Product(p) | ValueType.ReadProduct(p) => present(ValueType.TrackedSlice(SliceElement.Product(p), SliceBacking.Anonymous)),
                                ValueType.Enumeration(e) => present(ValueType.TrackedSlice(SliceElement.Enumeration(e), SliceBacking.Anonymous)),
                                ValueType.Optional(cp) => present(ValueType.TrackedSlice(SliceElement.Optional(cp), SliceBacking.Anonymous)),
                                ValueType.Text(_) =>
                                    present(ValueType.TrackedSlice(SliceElement.Text, SliceBacking.Static)),
                                ValueType.Store(tid) => present(ValueType.TrackedSlice(SliceElement.Store(tid), SliceBacking.Anonymous)),
                                // Views (`[a.as_path(), b.as_path()]`) are elements by their stored type.
                                _ => if let present(tid) = value_type_to_store_id(context.types.store, body.integers, ty) {
                                    present(ValueType.TrackedSlice(SliceElement.Store(tid), SliceBacking.Anonymous))
                                } else { throw unsupported_reason(item.span, CheckReason.UnsupportedArrayElement) }
                            }
                        }
                    }
                } else {
                    let scalar = value_scalar(context, mut body, ty).or(Scalar.I32)
                    try require_value_type(context, mut body, element, ValueType.Concrete(scalar), item.span)
                    let array = nylon_types.ScalarArray(scalar, count)
                    if array.hosted_layout().is_none() {
                        throw CheckError(CheckPhase.Limit, item.span, "array size exceeds target address space", CheckReason.ArraySize)
                    }
                    present(ValueType.Array(array))
                }
            }
        },
        NodeKind.Unit => present(ValueType.Concrete(Scalar.Unit)),
        NodeKind.Cast => {
            let operand = child(parsed, item, 0u32)
            let annotation = node(parsed, child(parsed, item, 1u32))
            if annotation.kind.is(NodeKind.TypePointer) {
                let pointee_node = node(parsed, child(parsed, annotation, 0u32))
                if byte_slice_annotation(bytes, parsed, pointee_node) {
                    if body.required_constant { throw unsupported_reason(item.span, CheckReason.UnsupportedRequiredConstant) }
                    let access = try thin_pointer_access(bytes, parsed, annotation)
                    let outer = node(parsed, ungroup(parsed, operand))
                    let exclusive = if outer.kind.is(NodeKind.Unary) {
                        let op = try operator_span(parsed, outer)
                        read bytes[op.begin as usize..op.end as usize] == b"mut"
                    } else { false }
                    let input = if exclusive { child(parsed, outer, 0u32) } else { operand }
                    let source = try expression(context, mut body, input, reachable, false, false, none, false, false, exclusive)
                    if let present(actual) = source {
                        if let ValueType.ByteSlicePointer(_) = actual, !exclusive {
                            let result = present(ValueType.ByteSlicePointer(access))
                            body.record(id, Fact(result, present(Binding.Ext(3u8, 0u8, input, NodeId(0u32), NodeId(0u32))), none))
                            return result
                        }
                        if let ValueType.Store(tid) = actual, !exclusive, context.types.store.is_pointer(tid) {
                            let target = context.types.store.byte_slice_pointer(access).id()
                            if !store_pointer_cast_allowed(context, tid, target) {
                                throw CheckError(CheckPhase.Type, item.span, "invalid scalar conversion")
                            }
                            let result = present(ValueType.ByteSlicePointer(access))
                            body.record(id, Fact(result, present(Binding.Ext(3u8, 0u8, input, NodeId(0u32), NodeId(0u32))), none))
                            return result
                        }
                        let allowed = match actual {
                            ValueType.MutableBytes(_) => exclusive,
                            ValueType.Store(tid) => store_is_bytes(context, tid),
                            _ => !exclusive && access as u32 == PointerAccess.Read as u32 && actual.is_byte_view()
                        }
                        if !allowed { throw unsupported_reason(item.span, CheckReason.UnsupportedPointerCast) }
                        let result = present(ValueType.ByteSlicePointer(access))
                        body.record(id, Fact(result, present(Binding.ByteSliceToRaw(input, access)), none))
                        return result
                    }
                    body.record(id, Fact(none, none, none))
                    return none
                }
                if body.required_constant { throw unsupported_reason(item.span, CheckReason.UnsupportedRequiredConstant) }
                let access = try thin_pointer_access(bytes, parsed, annotation)
                if pointee_node.kind.is(NodeKind.TypeSlice) {
                    let present(target) = context.declarations[context.owner.module_index].typed_annotations.get(annotation.span.begin) else {
                        throw unsupported_reason(annotation.span, CheckReason.UnsupportedPointerCast)
                    }
                    let target_payload = context.types.store.pointer(*target).payload
                    let target_element = if let present(element) = context.types.store.slice_element(target_payload) {
                        context.types.store.slice_element_from_data(DataType.Store(element))
                    } else { none }
                    let source = try expression(context, mut body, operand, reachable)
                    if let present(ValueType.Store(tid)) = source {
                        if context.types.store.is_pointer(tid) {
                            if !store_pointer_cast_allowed(context, tid, *target) {
                                throw CheckError(CheckPhase.Type, item.span, "invalid scalar conversion")
                            }
                        } else {
                            let view = store_value_type(context, tid)
                            if let ValueType.TrackedSlice(element, _) = view {
                                if access as u32 == PointerAccess.Mut as u32 { throw CheckError(CheckPhase.Type, item.span, "invalid scalar conversion") }
                                let present(expected) = target_element else { throw CheckError(CheckPhase.Type, item.span, "invalid scalar conversion") }
                                if !element.is(expected) { throw CheckError(CheckPhase.Type, item.span, "invalid scalar conversion") }
                            } else {
                                throw CheckError(CheckPhase.Type, item.span, "invalid scalar conversion")
                            }
                        }
                    } else if let present(ValueType.ByteSlicePointer(_)) = source {
                        if let nylon_types.store.records.PointerMetadata.ElementCount = context.types.store.pointer_metadata(target_payload) {} else {
                            throw CheckError(CheckPhase.Type, item.span, "invalid scalar conversion")
                        }
                    } else if let present(ValueType.TrackedSlice(element, _)) = source {
                        let present(expected) = target_element else { throw CheckError(CheckPhase.Type, item.span, "invalid scalar conversion") }
                        if access as u32 == PointerAccess.Mut as u32 || !element.is(expected) {
                            throw CheckError(CheckPhase.Type, item.span, "invalid scalar conversion")
                        }
                    } else if source.is_present() {
                        throw CheckError(CheckPhase.Type, item.span, "invalid scalar conversion")
                    }
                    let result = if source.is_present() { present(ValueType.Store(*target)) } else { none }
                    body.record(id, Fact(result, present(Binding.Ext(3u8, 0u8, operand, NodeId(0u32), NodeId(0u32))), none))
                    return result
                }
                let pointee = if let success(sc) = capture scalar_type(bytes, pointee_node) {
                    Pointee.Scalar(sc)
                } else {
                    try product_pointee(context.sources, context.declarations, context.mounts,
                        context.libraries, context.owner.module_index, none, pointee_node)
                }
                let outer = node(parsed, ungroup(parsed, operand))
                let (borrow_op, is_mut) = if outer.kind.is(NodeKind.Unary) {
                    let op = try operator_span(parsed, outer)
                    let sp = read bytes[op.begin as usize..op.end as usize]
                    if sp == b"mut" { (true, true) }
                    else if sp == b"read" { (true, false) }
                    else { (false, false) }
                } else { (false, false) }
                if borrow_op {
                    let inner = child(parsed, outer, 0u32)
                    if let present(place) = try checked_place(context, mut body, inner) {
                        if is_mut {
                            if place.read_only {
                                throw CheckError(CheckPhase.Ownership, node(parsed, inner).span, "cannot write through a read parameter")
                            }
                            if !place.target.writable {
                                throw CheckError(CheckPhase.Ownership, node(parsed, inner).span, "cannot borrow immutable binding as mut")
                            }
                        }
                        if let Binding.Local(idx) = place.target.binding {
                            let _ = body.addressed_locals.insert(idx)
                        }
                    }
                    let source = try expression(context, mut body, inner, reachable, false, false, none, false, false, true)
                    if source.is_none() {
                        body.record(id, Fact(none, none, none))
                        return none
                    }
                    let result = present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(access, pointee))))
                    body.record(id, Fact(result, present(Binding.Ext(18u8, if is_mut { 1u8 } else { 0u8 }, inner, NodeId(0u32), NodeId(0u32))), none))
                    return result
                }
                let source = try expression(context, mut body, operand, reachable)
                let present(actual) = source else {
                    body.record(id, Fact(none, none, none))
                    return none
                }
                let result = present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(access, pointee))))
                match actual {
                    ValueType.DoublePointer(_, _) | ValueType.RawBytePointer(_, _) | ValueType.ByteSlicePointer(_) | ValueType.ErasedPointer(_, _) => {
                        body.record(id, Fact(result, present(Binding.Ext(3u8, 0u8, operand, NodeId(0u32), NodeId(0u32))), none))
                        return result
                    },
                    ValueType.Store(tid) => {
                        if context.types.store.is_pointer(tid) {
                            let target = context.types.store.thin_pointer_id(nylon_types.ThinPointer(access, pointee))
                            if !store_pointer_cast_allowed(context, tid, target) {
                                throw CheckError(CheckPhase.Type, item.span, "invalid scalar conversion")
                            }
                            body.record(id, Fact(result, present(Binding.Ext(3u8, 0u8, operand, NodeId(0u32), NodeId(0u32))), none))
                            return result
                        }
                        if !value_is_non_scalar(context, actual) {
                            try require_value_type(context, mut body, source, ValueType.Concrete(Scalar.Usize), node(parsed, operand).span)
                            body.record(id, Fact(result, present(Binding.Ext(0u8, 0u8, operand, NodeId(0u32), NodeId(0u32))), none))
                            return result
                        }
                        throw CheckError(CheckPhase.Type, item.span, "invalid scalar conversion")
                    },
                    _ => {
                        if !value_is_non_scalar(context, actual) {
                            try require_value_type(context, mut body, source, ValueType.Concrete(Scalar.Usize), node(parsed, operand).span)
                            body.record(id, Fact(result, present(Binding.Ext(0u8, 0u8, operand, NodeId(0u32), NodeId(0u32))), none))
                            return result
                        }
                        throw CheckError(CheckPhase.Type, item.span, "invalid scalar conversion")
                    }
                }
            }
            var shape = annotation
            while shape.kind.is(NodeKind.TypeGroup) && shape.children.end - shape.children.begin == 1u32 {
                shape = node(parsed, child(parsed, shape, 0u32))
            }
            if shape.kind.is(NodeKind.TypeApply) || shape.kind.is(NodeKind.TypeTuple) ||
                shape.kind.is(NodeKind.TypeOptional) || shape.kind.is(NodeKind.TypeArray) ||
                shape.kind.is(NodeKind.TypeOutcome) {
                throw CheckError(CheckPhase.Type, item.span, "invalid scalar conversion")
            }
            let source = try expression(context, mut body, operand, reachable)
            let target = try context.declarations[context.owner.module_index].interfaces.scalar_annotation(
                bytes, parsed, annotation)
            if target.integer_width() == 0u32 && !target.is(Scalar.Char) && !target.is_float() && !target.is(Scalar.Bool) {
                throw CheckError(CheckPhase.Type, item.span, "invalid scalar conversion")
            }
            if let present(ValueType.Enumeration(enum_id)) = source {
                let item_enum = read context.declarations[enum_id.module_index].enumerations[enum_id.index]
                if item_enum.has_payloads || target.integer_width() == 0u32 { throw unsupported_reason(item.span, CheckReason.UnsupportedEnumCast) }
                binding = present(Binding.EnumCast(enum_id))
                present(ValueType.Concrete(target))
            } else if let present(ValueType.Store(tid)) = source {
                if let present(enum_id) = store_enum_id(context, tid) {
                    let item_enum = read context.declarations[enum_id.module_index].enumerations[enum_id.index]
                    if item_enum.has_payloads || target.integer_width() == 0u32 { throw unsupported_reason(item.span, CheckReason.UnsupportedEnumCast) }
                    binding = present(Binding.EnumCast(enum_id))
                    present(ValueType.Concrete(target))
                } else if store_cast_allowed(context, tid, scalar_to_store(target)) {
                    present(ValueType.Concrete(target))
                } else {
                    throw CheckError(CheckPhase.Type, item.span, "invalid scalar conversion")
                }
            } else if let present(value) = source {
                if value_is_non_scalar(context, value) { throw CheckError(CheckPhase.Type, item.span, "invalid scalar conversion") }
                let scalar = value_scalar(context, mut body, value).or(Scalar.I32)
                if !scalar.casts_to(target) {
                    throw CheckError(CheckPhase.Type, item.span, "invalid scalar conversion")
                }
                present(ValueType.Concrete(target))
            } else { none }
        },
        NodeKind.GenericApply => {
            let path = node(parsed, child(parsed, item, 0u32))
            let types = node(parsed, child(parsed, item, 1u32))
            let scope = context.owner.module_index
            var module_index = scope
            var ident_node = path
            if path.kind.is(NodeKind.Field) {
                module_index = try module_target(context, body, node(parsed, child(parsed, path, 0u32)), path.span)
                ident_node = node(parsed, child(parsed, path, 1u32))
            } else if !path.kind.is(NodeKind.Name) {
                throw unsupported_reason(path.span, CheckReason.UnsupportedGenericCall)
            }
            let ident = try name(bytes, parsed, ident_node)
            let declaration = try function_target(context, module_index, ident, path.span)
            let present(generic) = context.declarations[declaration.module_index].function_headers[declaration.index].generics.as_view() else {
                throw CheckError(CheckPhase.Type, item.span, "function does not accept generic type arguments")
            }
            if types.children.end - types.children.begin != generic.names.len() as u32 {
                throw CheckError(CheckPhase.Type, types.span, "generic argument count does not match its type parameters")
            }
            var actual_types = with_capacity<GenericArgument>(generic.names.len())
            for ti in 0usize..generic.names.len() {
                let ann = try generic_type_argument(parsed, child(parsed, types, ti as u32))
                let actual = try generic_call_argument(context, ann)
                actual_types.push(actual)
            }
            // A function type with no native callable contract (an aggregate result, as in
            // `unsafe fn(ptr<mut u8>): RawWaker`) is an opaque code address, as for a plain function name.
            if !body.required_constant, let present(ValueType.Store(etid)) = expected_value,
                let present(pt) = context.types.store.thin_pointer_parts(etid),
                let PointerAccess.Read = pt.access, pt.is_scalar_pointee(Scalar.U8),
                inferred_callable(context, generic, actual_types.as_slice(),
                    context.declarations[declaration.module_index].function_headers[declaration.index].unsafe_call).is_none() {
                let address_res = substitute(context.types.store, generic.result, actual_types.as_slice(), context.layouts)
                let address_err = if let present(abstract_err) = generic.error {
                    substitute(context.types.store, abstract_err, actual_types.as_slice(), context.layouts)
                } else { none }
                body.specializations.push(Specialization(id, declaration,
                    SpecializationArguments.Explicit(take actual_types, address_res, address_err, none, none), SpecializedEffect.Plain))
                body.record(id, Fact(expected_value, none, none))
                return expected_value
            }
            let res_vt = if let present(contract) = inferred_callable(context, generic, actual_types.as_slice(),
                context.declarations[declaration.module_index].function_headers[declaration.index].unsafe_call, true) {
                ValueType.Callable(contract)
            } else if let present(ValueType.Callable(contract)) = expected_value {
                ValueType.Callable(contract)
            } else {
                throw unsupported_reason(item.span, CheckReason.UnsupportedCallableValue)
            }
            let ValueType.Callable(contract) = res_vt else { throw unsupported_reason(item.span, CheckReason.UnsupportedCallableValue) }
            let c_sig = read context.declarations[0usize].callables[contract]
            if c_sig.c_abi { throw unsupported_reason(item.span, CheckReason.UnsupportedForeignCall) }
            let (res_ty, spec_res_vt): (DataType?, ValueType?) = if let present(o) = c_sig.outcome {
                (context.types.store.find_outcome_data(o), present(ValueType.Outcome(o)))
            } else if let present(rt) = substitute(context.types.store, generic.result, actual_types.as_slice(), context.layouts) { (present(rt), none) }
            else { (present(c_sig.result), none) }
            let err_ty = if let present(abstract_err) = generic.error {
                substitute(context.types.store, abstract_err, actual_types.as_slice(), context.layouts)
            } else if let present(ep) = c_sig.error {
                present(context.types.store.copy_value_type(ep))
            } else { none }
            body.specializations.push(Specialization(id, declaration,
                SpecializationArguments.Explicit(take actual_types, res_ty, err_ty, none, spec_res_vt), SpecializedEffect.Plain))
            let res = present(res_vt)
            body.record(id, Fact(res, none, none))
            return res
        },
        NodeKind.Range => {
            if body.required_constant { throw unsupported_reason(item.span, CheckReason.UnsupportedRequiredConstant) }
            let present(operation) = item.operation else { throw unsupported_reason(item.span, CheckReason.UnsupportedRange) }
            let operator = parsed.tokens[operation as usize].span
            let inclusive = read bytes[operator.begin as usize..operator.end as usize] == b"..="
            var lower_id: NodeId? = none
            var upper_id: NodeId? = none
            for position in item.children.begin..item.children.end {
                let bound = parsed.children[position as usize]
                if node(parsed, bound).tokens.begin < operation { lower_id = present(bound) }
                else { upper_id = present(bound) }
            }
            var bound_ty: ValueType? = if let present(ValueType.Product(ep)) = expected_value,
                let present(app) = context.declarations[ep.module_index].products[ep.index].application.as_view(),
                !app.arguments.is_empty() {
                identity_to_value_type(context, app.arguments[0usize], true)
            } else if let present(ValueType.Store(etid)) = expected_value,
                let present(ep) = store_product_id(context, etid),
                let present(app) = context.declarations[ep.module_index].products[ep.index].application.as_view(),
                !app.arguments.is_empty() {
                identity_to_value_type(context, app.arguments[0usize], true)
            } else { none }
            var completes = true
            if let present(lo) = lower_id {
                let lv = try expression(context, mut body, lo, reachable, false, false, bound_ty)
                completes = completes && lv.is_present()
                if let present(bt) = bound_ty {
                    try require_value_type(context, mut body, lv, bt, node(parsed, lo).span)
                } else if lv.is_present() { bound_ty = lv }
            }
            if let present(hi) = upper_id {
                let hv = try expression(context, mut body, hi, reachable && completes, false, false, bound_ty)
                completes = completes && hv.is_present()
                if let present(bt) = bound_ty {
                    try require_value_type(context, mut body, hv, bt, node(parsed, hi).span)
                    if let present(concrete) = hv, value_scalar(context, mut body, concrete).is_present() {
                        bound_ty = present(concrete)
                    }
                } else if hv.is_present() { bound_ty = hv }
            }
            if !completes { none } else {
                let range_name = if lower_id.is_present() && upper_id.is_present() {
                    if inclusive { b"RangeInclusive".to_vec() } else { b"Range".to_vec() }
                } else if lower_id.is_present() {
                    b"RangeFrom".to_vec()
                } else if upper_id.is_present() {
                    if inclusive { b"RangeToInclusive".to_vec() } else { b"RangeTo".to_vec() }
                } else {
                    b"RangeFull".to_vec()
                }
                let present(core_root) = context.libraries.get(b"core".to_vec()) else { throw unsupported_reason(item.span, CheckReason.UnsupportedRange) }
                let present(range_mod) = declared_module(context.sources, *core_root, b"range".to_vec()) else { throw unsupported_reason(item.span, CheckReason.UnsupportedRange) }
                let present(found_range) = context.declarations[range_mod.index].type_names.get(range_name) else { throw unsupported_reason(item.span, CheckReason.UnsupportedRange) }
                let NominalType.Product(range_origin) = *found_range else { throw unsupported_reason(item.span, CheckReason.UnsupportedRange) }
                if lower_id.is_none() && upper_id.is_none() {
                    present(ValueType.Product(range_origin))
                } else {
                    let present(bt) = bound_ty else { throw unsupported_reason(item.span, CheckReason.UnsupportedRange) }
                    let bound_tid = if let present(sc) = value_scalar(context, mut body, bt) {
                        scalar_to_store(sc)
                    } else if let ValueType.Integer(_) = bt {
                        let resolved = body.integers.known(bt).or(Scalar.I32)
                        try require_type(context.types.store, mut body, present(bt), ValueType.Concrete(resolved), item.span)
                        scalar_to_store(resolved)
                    } else if let present(tid) = value_type_to_store_id(context.types.store, body.integers, bt) {
                        tid
                    } else { throw unsupported_reason(item.span, CheckReason.UnsupportedRange) }
                    let elem_ga = GenericArgument.Store(bound_tid)
                    let present(range_prod) = dependent_product_instance(context.declarations, range_origin, elem_ga) else {
                        body.product_demand = present(ProductDemand.UnaryDefault(range_origin, elem_ga, item.span))
                        throw unsupported_reason(item.span, CheckReason.UnsupportedRange)
                    }
                    present(ValueType.Product(range_prod))
                }
            }
        },
        NodeKind.Group | NodeKind.DefaultValue =>
            try expression(context, mut body, child(parsed, item, 0), reachable, byte_view, false, expected_value,
                capturing, false, projecting, scoped_argument && item.kind.is(NodeKind.Group),
                if item.kind.is(NodeKind.Group) { array_operand } else { ArrayOperand.None }),
        // `a ?? b` is the payload of `a`, or `b` evaluated only when `a` is `none`.
        NodeKind.Coalesce => {
            let left_id = child(parsed, item, 0)
            let right_id = child(parsed, item, 1)
            let left = try expression(context, mut body, left_id, reachable, false, false, none, false, false, true)
            // An optional the store spells (`T?` of a stored payload) coalesces like a direct one.
            let payload_found: nylon_types.CopyPayload? = match left {
                present(ValueType.Optional(payload)) => present(payload),
                present(ValueType.Store(tid)) => context.types.store.optional_payload_of(DataType.Store(tid)),
                _ => none
            }
            let present(payload) = payload_found else { throw unsupported_reason(item.span, CheckReason.UnsupportedOptionalOperation) }
            let value = ValueType.from_data(context.types.store, context.types.store.copy_value_type(payload))
            if value_is_owned(context, present(value)) {
                let _ = try take_owned_place(context, mut body, left_id, left_id, reachable, true)
            }
            let fallback = try expression(context, mut body, right_id, reachable, false, false, present(value))
            if fallback.is_present() {
                try require_value_type(context, mut body, fallback, value, node(parsed, right_id).span)
            }
            binding = present(Binding.OptionalOr(left_id, right_id))
            present(value)
        },
        // `a?.member`: the member of the payload of `a`, or `none` when `a` is `none`.
        NodeKind.OptionalField => {
            let base_id = child(parsed, item, 0)
            let left = try expression(context, mut body, base_id, reachable, false, false, none, false, false, true)
            let left_payload: nylon_types.CopyPayload? = match left {
                present(ValueType.Optional(payload)) => present(payload),
                present(ValueType.Store(tid)) => context.types.store.optional_payload_of(DataType.Store(tid)),
                _ => none
            }
            var payload = left_payload
            var owner: nylon_types.ProductId? = none
            var readonly = false
            while let present(current) = payload {
                match current {
                    nylon_types.CopyPayload.Product(p) => { owner = present(p); break },
                    nylon_types.CopyPayload.ReadProduct(p) => { owner = present(p); readonly = true; break },
                    nylon_types.CopyPayload.Store(tid) => {
                        if let present(inner) = context.types.store.optional_payload(tid) {
                            payload = present(context.types.store.copy_payload_from_type(inner))
                        } else { break }
                    },
                    _ => { break }
                }
            }
            let present(owner) = owner else { throw unsupported_reason(item.span, CheckReason.UnsupportedOptionalOperation) }
            let (member, field_value) = try product_field(context, owner, item)
            let field_dt = DataType.Store(context.layouts[owner.module_index][owner.index].fields[member].field_type.id())
            let field_payload = if let present(cp) = context.types.store.copy_payload(field_dt) {
                present(cp)
            } else if context.types.store.optional_payload_of(field_dt).is_present() {
                present(nylon_types.CopyPayload.Store(field_dt.id()))
            } else { none }
            let present(carried) = field_payload else { throw unsupported_reason(item.span, CheckReason.UnsupportedOptionalOperation) }
            if value_is_owned(context, present(field_value)) {
                if readonly {
                    throw CheckError(CheckPhase.Ownership, item.span, "cannot move out of a viewed place")
                }
                let _ = try take_owned_place(context, mut body, base_id, base_id, reachable, true)
            }
            let value = ValueType.Optional(carried)
            binding = present(Binding.OptionalMember(base_id, owner, member))
            present(value)
        },
        _ => { throw unsupported_reason(item.span, CheckReason.UnsupportedValueExpression) }
    }
    finish_expression(mut body, id, scalar, binding, byte_view)
}

// `aggregate` also admits contracts with a product or enumeration result.
fn inferred_callable<region r>(read context: Context<region r>, read generic: super.super.GenericSignature,
    read arguments: [GenericArgument], unsafe_call: bool, aggregate: bool = false): usize? {
    let present(res_dt) = substitute(context.types.store, generic.result, arguments, context.layouts) else { return none }
    if !aggregate && res_dt.scalar().is_none() { return none }
    if generic.error.is_present() || !generic.regions.is_empty() { return none }
    let callables = read context.declarations[0usize].callables
    for index in 0usize..callables.len() {
        let signature = read callables[index]
        if signature.c_abi || signature.unsafe_call != unsafe_call || !signature.result.is(res_dt) ||
            signature.error.is_present() || signature.outcome.is_present() ||
            signature.parameters.len() != generic.parameters.len() { continue }
        var matches = true
        for slot in 0usize..signature.parameters.len() {
            if let present(parameter) = substitute(context.types.store, generic.parameters[slot], arguments, context.layouts),
                parameter.is(signature.parameters[slot]) {} else { matches = false; break }
        }
        if matches { return present(index) }
    }
    none
}

fn mark_borrowed_deref_field_chain(read parsed: nylon_syntax.Parsed, mut body: Body, operand: NodeId, mutable: bool): bool {
    let top = ungroup(parsed, operand)
    if !node(parsed, top).kind.is(NodeKind.Field) { return false }
    var cursor = top
    while node(parsed, cursor).kind.is(NodeKind.Field) {
        cursor = ungroup(parsed, child(parsed, node(parsed, cursor), 0u32))
    }
    if node(parsed, cursor).kind.is(NodeKind.Unary) {
        let present(root_fact) = body.expressions[cursor.index as usize - body.first] else { return false }
        let present(Binding.Ext(26u8, _, ptr_op, b, c)) = root_fact.binding else { return false }
        let present(ValueType.Product(base_p) | ValueType.ReadProduct(base_p) | ValueType.MutReceiverResult(base_p)) = root_fact.scalar else { return false }
        let new_root_ty = if mutable { ValueType.MutReceiverResult(base_p) } else { ValueType.ReadProduct(base_p) }
        body.record(cursor, Fact(present(new_root_ty), present(Binding.Ext(26u8, if mutable { 1u8 } else { 2u8 }, ptr_op, b, c)), root_fact.integer))
    } else if !mutable && node(parsed, cursor).kind.is(NodeKind.Name) {
        let present(root_fact) = body.expressions[cursor.index as usize - body.first] else { return false }
        let present(ValueType.ReadProduct(_)) = root_fact.scalar else { return false }
    } else { return false }
    var step = top
    while node(parsed, step).kind.is(NodeKind.Field) {
        if let present(sf) = body.expressions[step.index as usize - body.first] {
            if let present(ValueType.Product(sp) | ValueType.ReadProduct(sp)) = sf.scalar {
                let new_st = if mutable { ValueType.MutReceiverResult(sp) } else { ValueType.ReadProduct(sp) }
                body.record(step, Fact(present(new_st), sf.binding, sf.integer))
            } else if step.index == top.index, let present(ValueType.Concrete(sc)) = sf.scalar, sc.has_scalar_storage() {
                body.record(step, Fact(present(ValueType.ScalarView(sc, mutable)), sf.binding, sf.integer))
            }
        }
        step = ungroup(parsed, child(parsed, node(parsed, step), 0u32))
    }
    true
}

fn check_read_operand<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode, id: NodeId,
    reachable: bool, expected_value: ValueType?): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    try super.places.require_aligned_view(context, body, child(parsed, item, 0u32))
    let input = ungroup(parsed, child(parsed, item, 0u32))
    let dereference = node(parsed, input)
    if dereference.kind.is(NodeKind.Unary) {
        let op = try operator_span(parsed, dereference)
        if read bytes[op.begin as usize..op.end as usize] == b"*" {
            let operand = child(parsed, dereference, 0u32)
            let value = try expression(context, mut body, operand, reachable)
            if let present(actual) = value {
                let dereferenceable = match actual {
                    ValueType.DoublePointer(_, _) => true,
                    ValueType.RawBytePointer(_, _) | ValueType.ErasedPointer(_, _) => true,
                    ValueType.ByteSlicePointer(_) | ValueType.ReadProduct(_) | ValueType.ScalarView(_, _) => true,
                    ValueType.Store(tid) => store_deref_info(context, tid).is_present(),
                    _ => actual.slice().is_present() || actual.is_bytes()
                }
                if !dereferenceable {
                    throw CheckError(CheckPhase.Type, op, "dereference requires a view")
                }
            }
            if !body.unsafe_context && !(try super.places.safe_view_operand(context, body, operand)) {
                throw CheckError(CheckPhase.Unsafe, op, "operation requires an unsafe block or unsafe function")
            }
            if let present(ValueType.RawBytePointer(present(product), origin)) = value {
                let result = present(ValueType.ReadByteProduct(product))
                body.record(id, Fact(result, present(Binding.ByteReborrow(operand, product, origin)), none))
                return result
            }
            if let present(ValueType.ErasedPointer(_, shape)) = value {
                let result = present(ValueType.Erased(shape))
                let bind = present(Binding.Ext(26u8, 3u8, operand, NodeId(0u32), NodeId(0u32)))
                body.record(input, Fact(result, bind, none))
                body.record(id, Fact(result, bind, none))
                return result
            }
            if let present(ValueType.ByteSlicePointer(_)) = value {
                let result = if let present(ValueType.ByteSlicePointer(_)) = expected_value {
                    expected_value
                } else if let present(ValueType.TrackedSlice(se, backing)) = expected_value, !ValueType.TrackedSlice(se, backing).is_plain_view() {
                    present(ValueType.TrackedSlice(se, backing))
                } else if let present(exp) = expected_value, exp.is_text() {
                    present(exp)
                } else { present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) }
                body.record(input, Fact(result, none, none))
                body.record(id, Fact(result, present(Binding.RawToByteSlice(operand)), none))
                return result
            }
            if let present(v) = value, v.slice().is_present() || v.is_bytes() {
                let res = if let present(ValueType.TrackedSlice(se, backing)) = expected_value, !ValueType.TrackedSlice(se, backing).is_plain_view(),
                    let present((found, _)) = v.slice(), se.is(found) {
                    present(ValueType.TrackedSlice(se, backing))
                } else { value }
                body.record(input, Fact(res, none, none))
                body.record(id, Fact(res, none, none))
                return res
            }
            // `read *p` as a scalar view result: the pointer itself is the place (no load).
            if let present(ValueType.ScalarView(wanted, false)) = expected_value,
                let present(ValueType.Store(tid)) = value,
                let present(pt) = context.types.store.thin_pointer_parts(tid),
                pt.is_scalar_pointee(wanted) {
                let bind = present(Binding.Ext(26u8, 2u8, operand, NodeId(0u32), NodeId(0u32)))
                body.record(input, Fact(expected_value, bind, none))
                body.record(id, Fact(expected_value, bind, none))
                return expected_value
            }
            if let present(ValueType.Store(tid)) = value, let present(pt) = context.types.store.thin_pointer_parts(tid) {
                let expected_is_raw_ptr = match expected_value {
                    present(ValueType.ByteSlicePointer(_)) => true,
                    present(ValueType.Store(etid)) => context.types.store.is_pointer(etid),
                    _ => false
                }
                let res = if expected_is_raw_ptr && pt.is_scalar_pointee(Scalar.U8) {
                    expected_value
                } else {
                    present(match pt.pointee {
                        Pointee.Scalar(s) => ValueType.Concrete(s),
                        Pointee.Product(p) => ValueType.ReadProduct(p),
                        Pointee.Enumeration(e) => ValueType.Enumeration(e),
                        Pointee.Store(ptid) => {
                            if let present(p) = store_product_id(context, ptid) { ValueType.ReadProduct(p) }
                            else { store_value_type(context, ptid) }
                        },
                        other => ValueType.from_data(context.types.store, context.types.store.pointee_value_type(other))
                    })
                }
                let bind = present(Binding.Ext(26u8, 0u8, operand, NodeId(0u32), NodeId(0u32)))
                body.record(input, Fact(res, bind, none))
                body.record(id, Fact(res, bind, none))
                return res
            }
            if let present(ValueType.Store(tid)) = value, let present((pointee, _, _)) = store_deref_info(context, tid) {
                let res = present(store_value_type(context, pointee))
                let bind = present(Binding.Ext(26u8, 0u8, operand, NodeId(0u32), NodeId(0u32)))
                body.record(input, Fact(res, bind, none))
                body.record(id, Fact(res, bind, none))
                return res
            }
            // `read *view` over a read product view (`read *self.waker`) reborrows the same view.
            if let present(ValueType.ReadProduct(_)) = value {
                let bind = present(Binding.Ext(26u8, 0u8, operand, NodeId(0u32), NodeId(0u32)))
                body.record(input, Fact(value, bind, none))
                body.record(id, Fact(value, bind, none))
                return value
            }
            if let present(ValueType.ScalarView(scalar, _)) = value {
                let result = present(ValueType.Concrete(scalar))
                body.record(input, Fact(result, none, none))
                body.record(id, Fact(result, none, none))
                return result
            }
            if value.is_none() {
                body.record(id, Fact(none, none, none))
                return none
            }
            throw unsupported_reason(dereference.span, CheckReason.UnsupportedOperator)
        }
    }
    if let present(expected) = expected_value, let present(operand_type) = expected.receiver_borrow_operand() {
        let operand = child(parsed, item, 0u32)
        if let present(place) = try checked_place(context, mut body, operand),
            !body.required_constant && context.owner.index < context.declarations[context.owner.module_index].functions.len() {
            let function = read context.declarations[context.owner.module_index].functions[context.owner.index]
            if let present(source) = function.result_source,
                let present((_, cell_access)) = context.types.store.optional_cell_of(function.parameters[source]),
                let PointerAccess.Read = cell_access {
                let root = place.path.root
                let origin = if let present(index) = body.cell_arm_sources.get(root.index) { present(*index) } else { none }
                if !place.read_only || root.parameter || !place.path.fields.is_empty() || origin != present(source) {
                    throw CheckError(CheckPhase.Region, item.span, "returned cell payload must come from the declared input source")
                }
                try require_value_type(context, mut body, place.target.scalar, expected, item.span)
                body.record(id, Fact(present(expected), present(Binding.BorrowReceiver(operand)), none))
                return present(expected)
            }
            let is_byte_prod = if let ValueType.ReadByteProduct(_) = expected { true } else { false }
            // Scalar return provenance is checked at the return boundary,
            // after the full expression and its projections have been recorded.
            let scalar_return = if let ValueType.ScalarView(_, false) = expected,
                let present((_, scalar_access)) = context.types.store.scalar_place(function.result), let PointerAccess.Read = scalar_access {
                function.result_source.is_present()
            } else { false }
            // Elsewhere the borrow is an argument, not a returned place.
            let returns_view = function.result_source.is_present() || context.types.store.is_receiver_borrow(function.result) ||
                context.types.store.is_place(function.result)
            let valid_source = scalar_return || !returns_view || (place.read_only && (
                (place.path.root.parameter && (is_byte_prod || place.path.root.index == 0usize || function.result_source == present(place.path.root.index))) ||
                (!place.path.root.parameter && function.result_source.is_present())
            ))
            if !valid_source {
                throw CheckError(CheckPhase.Ownership, item.span, "returned read place must come from the receiver")
            }
            let already_expected = if let present(actual_scalar) = place.target.scalar {
                store_unify(context, mut body, actual_scalar, expected) || match (actual_scalar, expected) {
                    (ValueType.ReadProduct(a) | ValueType.MutReceiverResult(a), ValueType.ReadProduct(b)) => a.is(b),
                    _ => false
                }
            } else { false }
            if !already_expected {
                try require_value_type(context, mut body, place.target.scalar, operand_type, item.span)
            }
            let result = present(expected)
            body.record(id, Fact(result, present(Binding.BorrowReceiver(operand)), none))
            return result
        }
        let ev = try expression(context, mut body, operand, reachable, false, false, none, false, false, true)
        if let present(actual_ev) = ev {
            let _ = mark_borrowed_deref_field_chain(parsed, mut body, operand, false)
            let already_expected = store_unify(context, mut body, actual_ev, expected) || match (actual_ev, expected) {
                (ValueType.ReadProduct(a) | ValueType.MutReceiverResult(a), ValueType.ReadProduct(b)) => a.is(b),
                _ => false
            }
            if !already_expected {
                try require_value_type(context, mut body, ev, operand_type, item.span)
            }
            let result = present(expected)
            body.record(id, Fact(result, none, none))
            return result
        }
        throw CheckError(CheckPhase.Ownership, item.span, "returned read place must come from the receiver")
    }
    let operand0 = child(parsed, item, 0)
    let value = try expression(context, mut body, operand0, reachable, true,
        false, expected_value, false, false, true)
    let _ = mark_borrowed_deref_field_chain(parsed, mut body, operand0, false)
    // A specialized generic body holds a `mut [u8]` parameter as a byte-slice pointer;
    // `read` of such a safe view is the byte slice itself, as `read *p` is.
    if let present(ValueType.ByteSlicePointer(_)) = value {
        let keeps_pointer = if let present(ValueType.ByteSlicePointer(_)) = expected_value { true } else { false }
        let safe = if keeps_pointer { false } else if body.unsafe_context { true }
            else { try super.places.safe_view_operand(context, body, operand0) }
        if safe {
            let result = if let present(ValueType.TrackedSlice(se, backing)) = expected_value, !ValueType.TrackedSlice(se, backing).is_plain_view() {
                present(ValueType.TrackedSlice(se, backing))
            } else if let present(exp) = expected_value, exp.is_text() {
                present(exp)
            } else { present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) }
            body.record(id, Fact(result, present(Binding.RawToByteSlice(operand0)), none))
            return result
        }
    }
    let viewed = match value {
        present(ValueType.Product(product)) => present(ValueType.ReadProduct(product)),
        present(ValueType.Array(arr)) => {
            if let present(ValueType.TrackedSlice(SliceElement.Scalar(el), backing)) = expected_value, el.is(arr.element) {
                present(ValueType.TrackedSlice(SliceElement.Scalar(el), backing))
            } else if let present(ValueType.TrackedSlice(SliceElement.Byte, backing)) = expected_value, arr.element.is(Scalar.U8) {
                present(ValueType.TrackedSlice(SliceElement.Byte, backing))
            } else if let present(exp) = expected_value, exp.is_bytes() && arr.element.is(Scalar.U8) {
                present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous))
            } else { present(ValueType.Array(arr)) }
        },
        present(ValueType.Store(tid)) => {
            if context.types.store.is_array(tid) {
                if let present(ValueType.Store(etid)) = expected_value,
                    context.types.store.is_view(etid), !mode_is_mut(context.types.store.view(etid).mode),
                    context.types.store.is_array(context.types.store.view(etid).payload),
                    store_types_compatible(context.types.store, tid, etid) {
                    expected_value
                } else if let present(place) = context.types.store.as_read_place(DataType.Store(tid)) {
                    present(ValueType.Store(place.id()))
                } else { present(ValueType.Store(tid)) }
            } else { present(ValueType.Store(tid)) }
        },
        present(other) => present(other),
        none => none
    }
    body.record(id, Fact(viewed, none, none))
    viewed
}

fn check_mut_operand<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode, id: NodeId,
    reachable: bool, expected_value: ValueType?): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let operand = child(parsed, item, 0u32)
    try super.places.require_aligned_view(context, body, operand)
    let inner_id = ungroup(parsed, operand)
    let inner_node = node(parsed, inner_id)
    if let present(ValueType.Store(tid)) = expected_value,
        let present((payload, false, true)) = store_deref_info(context, tid),
        let present(scalar) = store_scalar(payload),
        let present(place) = try checked_place(context, mut body, inner_id) {
        try require_value_type(context, mut body, place.target.scalar, ValueType.Concrete(scalar), item.span)
        try loan_place(mut body, place, id, inner_id, item.span, reachable, LoanMode.Exclusive)
        body.record(id, Fact(expected_value, present(Binding.BorrowReceiver(inner_id)), none))
        return expected_value
    }
    if inner_node.kind.is(NodeKind.Unary) {
        let u_op = try operator_span(parsed, inner_node)
        if read bytes[u_op.begin as usize..u_op.end as usize] == b"*" {
            let ptr_id = child(parsed, inner_node, 0u32)
            let pv = try expression(context, mut body, ptr_id, reachable)
            let is_mut_bytes_pv = match pv {
                present(ValueType.ByteSlicePointer(PointerAccess.Mut) | ValueType.MutableBytes(_)) => true,
                present(ValueType.Store(tid)) => {
                    context.types.store.mutable_bytes_of(DataType.Store(tid)).is_present() ||
                    (if let present(PointerAccess.Mut) = context.types.store.byte_slice_pointer_of(DataType.Store(tid)) { true } else { false }) ||
                    (if let present((SliceElement.Byte, _)) = context.types.store.tracked_slice_of(DataType.Store(tid)) { true } else { false }) ||
                    (if let present((pointee, _, true)) = store_deref_info(context, tid) { store_is_bytes(context, pointee) } else { false })
                },
                _ => false
            }
            if is_mut_bytes_pv {
                let res = if expected_value.is_present() { expected_value } else { present(ValueType.MutableBytes(SliceBacking.Anonymous)) }
                body.record(inner_id, Fact(res, none, none))
                body.record(id, Fact(res, none, none))
                return res
            }
            // `mut *alias` reborrows a safe view.
            let pointed = node(parsed, ungroup(parsed, ptr_id))
            if pointed.kind.is(NodeKind.Name),
                let present(entry) = context.resolve(body, try name(bytes, parsed, pointed)),
                let Binding.MutableAlias(slot) = entry.binding, entry.writable,
                let present(ValueType.Concrete(scalar)) = entry.scalar {
                let res = present(ValueType.ScalarView(scalar, true))
                body.record(ptr_id, Fact(entry.scalar, present(Binding.Local(slot)), none))
                body.record(inner_id, Fact(entry.scalar, none, none))
                body.record(id, Fact(res, present(Binding.BorrowReceiver(ptr_id)), none))
                return res
            }
            if !body.unsafe_context && !(try super.places.safe_view_operand(context, body, ptr_id)) {
                throw CheckError(CheckPhase.Unsafe, u_op, "operation requires an unsafe block or unsafe function")
            }
            if let present(ValueType.ScalarView(wanted, true)) = expected_value,
                let present(ValueType.Store(tid)) = pv,
                let present(pt) = context.types.store.thin_pointer_parts(tid),
                let PointerAccess.Mut = pt.access,
                pt.is_scalar_pointee(wanted) {
                let bind = present(Binding.Ext(26u8, 2u8, ptr_id, NodeId(0u32), NodeId(0u32)))
                body.record(inner_id, Fact(expected_value, bind, none))
                body.record(id, Fact(expected_value, bind, none))
                return expected_value
            }
            if let present(ValueType.ByteSlicePointer(_)) = pv {
                let res = if expected_value.is_present() { expected_value } else { present(ValueType.MutableBytes(SliceBacking.Anonymous)) }
                body.record(inner_id, Fact(res, none, none))
                body.record(id, Fact(res, none, none))
                return res
            }
            if let present(ValueType.ErasedPointer(access, shape)) = pv {
                if let PointerAccess.Read = access {
                    throw CheckError(CheckPhase.Ownership, item.span, "mut view requires a mutable place")
                }
                let res = present(ValueType.Erased(shape))
                let bind = present(Binding.Ext(26u8, 3u8, ptr_id, NodeId(0u32), NodeId(0u32)))
                body.record(inner_id, Fact(res, bind, none))
                body.record(id, Fact(res, bind, none))
                return res
            }
            if let present(ValueType.Store(tid)) = pv,
                let present(pt) = context.types.store.thin_pointer_parts(tid),
                let Pointee.Product(p) = pt.pointee {
                if let PointerAccess.Read = pt.access {
                    throw CheckError(CheckPhase.Ownership, item.span, "mut view requires a mutable place")
                }
                let res = if let present(ValueType.MutReceiverResult(exp_p)) = expected_value, exp_p.is(p) {
                    expected_value
                } else { present(ValueType.Product(p)) }
                let bind = present(Binding.Ext(26u8, 1u8, ptr_id, NodeId(0u32), NodeId(0u32)))
                body.record(inner_id, Fact(res, bind, none))
                body.record(id, Fact(res, bind, none))
                return res
            }
            if let present(ValueType.Store(tid)) = pv, let present((pointee, _, is_mut)) = store_deref_info(context, tid) {
                if !is_mut {
                    throw CheckError(CheckPhase.Ownership, item.span, "mut view requires a mutable place")
                }
                let res = if let present(ValueType.MutReceiverResult(exp_p)) = expected_value,
                    let present(p) = store_product_id(context, pointee), exp_p.is(p) {
                    expected_value
                } else if let present(ValueType.Store(etid)) = expected_value,
                    context.types.store.is_view(etid),
                    context.types.store.view(etid).payload.same(pointee) {
                    expected_value
                } else { present(store_value_type(context, pointee)) }
                let bind = present(Binding.Ext(26u8, 1u8, ptr_id, NodeId(0u32), NodeId(0u32)))
                body.record(inner_id, Fact(res, bind, none))
                body.record(id, Fact(res, bind, none))
                return res
            }
        }
    }
    if let present(ValueType.MutReceiverResult(product)) = expected_value {
        if let present(place) = try checked_place(context, mut body, operand) {
            if !place.target.writable || !place.path.root.parameter || place.path.root.index != 0usize {
                throw CheckError(CheckPhase.Region, item.span, "returned mutable place must come from the receiver")
            }
            try require_value_type(context, mut body, place.target.scalar, ValueType.Product(product), item.span)
            body.record(id, Fact(expected_value, present(Binding.BorrowReceiver(operand)), none))
            return expected_value
        }
        if body.unsafe_context {
            let ev = try expression(context, mut body, operand, reachable, false, false, none, false, false, true)
            if ev.is_present() {
                let _ = mark_borrowed_deref_field_chain(parsed, mut body, operand, true)
                try require_value_type(context, mut body, ev, ValueType.Product(product), item.span)
                body.record(id, Fact(expected_value, none, none))
                return expected_value
            }
        }
        throw CheckError(CheckPhase.Region, item.span, "returned mutable place must come from the receiver")
    }
    let val = try expression(context, mut body, operand, reachable, false, false, expected_value, false, false, true)
    let deref_mut_chain = mark_borrowed_deref_field_chain(parsed, mut body, operand, true)
    if node(parsed, inner_id).kind.is(NodeKind.Index),
        let present(initializer) = body.receiver_loan_initializer, initializer.index == id.index,
        let present(ValueType.Product(product) | ValueType.ReadProduct(product) | ValueType.RegionProduct(product, _)) = val {
        let lender = indexed_loan_base(parsed, inner_id)
        let present(place) = try checked_place(context, mut body, lender) else {
            throw CheckError(CheckPhase.Ownership, item.span, "mut view requires a mutable place")
        }
        try loan_place(mut body, place, id, lender, item.span, reachable, LoanMode.Exclusive)
        let result = present(ValueType.MutReceiverResult(product))
        body.record(id, Fact(result, present(Binding.BorrowReceiver(operand)), none))
        return result
    }
    if node(parsed, inner_id).kind.is(NodeKind.Index),
        let present(place) = try checked_place(context, mut body, indexed_loan_base(parsed, inner_id)),
        let present(ValueType.Array(_)) = place.target.scalar, !place.target.writable {
        throw CheckError(CheckPhase.Ownership, item.span, "mut view requires a mutable place")
    }
    let val_is_slice = match val {
        present(ValueType.TrackedSlice(_, _)) => true,
        present(ValueType.Store(vtid)) => context.types.store.is_slice(store_unwrap_view(context, vtid).0),
        _ => false
    }
    if node(parsed, inner_id).kind.is(NodeKind.Index) && val_is_slice {
        let idx_base = child(parsed, node(parsed, inner_id), 0u32)
        if let present(base_fact) = checked_fact(body, ungroup(parsed, idx_base)),
            let present(base_vt) = base_fact.scalar {
            let base_mut_slice = is_mutable_slice_value(context, body, idx_base, base_vt)
            let base_mut_array = if !base_mut_slice && (match base_vt {
                ValueType.Array(_) | ValueType.TrackedSlice(_, _) => true,
                ValueType.Store(btid) => {
                    if context.types.store.is_array(store_unwrap_view(context, btid).0) { true }
                    else if let present(thin) = context.types.store.thin_pointer_parts(btid),
                        let PointerAccess.Mut = thin.access {
                        match thin.pointee {
                            Pointee.Array(_) => true,
                            Pointee.Store(ptid) => context.types.store.is_array(store_unwrap_view(context, ptid).0),
                            _ => false
                        }
                    } else { false }
                },
                _ => false
            }), let present(place) = try checked_place(context, mut body, indexed_loan_base(parsed, inner_id)) {
                place.target.writable && !place.read_only
            } else { false }
            if base_mut_slice || base_mut_array {
                let _ = body.mut_slice_nodes.insert(id.index + 0u32)
            }
        }
    }
    let mut_viewed = if deref_mut_chain, let present(ValueType.Product(p)) = val {
        present(ValueType.ReadProduct(p))
    } else if deref_mut_chain, let present(ValueType.Concrete(sc)) = val, sc.has_scalar_storage() {
        present(ValueType.ScalarView(sc, true))
    } else if let present(ValueType.Array(array)) = val,
        let present(ValueType.TrackedSlice(element, backing)) = expected_value,
        (match element {
            SliceElement.Scalar(el) => el.is(array.element),
            SliceElement.Byte => array.element.is(Scalar.U8),
            _ => false
        }) {
        // `let s: mut [i32] = mut values` lends the array as a slice, as `read values` does.
        present(ValueType.TrackedSlice(element, backing))
    } else { val }
    body.record(id, Fact(mut_viewed, none, none))
    return mut_viewed
}

// Whether the default value at this position belongs to a `take` parameter.
fn default_is_taken<region r>(read context: Context<region r>, span: Span): bool {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let scope = read context.declarations[context.owner.module_index]
    if context.owner.index >= scope.parameter_owners.len() { return false }
    let owner = scope.parameter_owners[context.owner.index]
    if owner >= scope.function_headers.len() { return false }
    let function = node(parsed, scope.function_headers[owner].declaration)
    for pos in function.children.begin..function.children.end {
        let list = node(parsed, parsed.children[pos as usize])
        if !list.kind.is(NodeKind.Parameters) { continue }
        for at in list.children.begin..list.children.end {
            let parameter = node(parsed, parsed.children[at as usize])
            if span.begin < parameter.span.begin || span.end > parameter.span.end { continue }
            let present(operation) = parameter.operation else { return false }
            let word = parsed.tokens[operation as usize].span
            return read bytes[word.begin as usize..word.end as usize] == b"take"
        }
    }
    false
}

fn check_unary<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode, id: NodeId,
    reachable: bool, byte_view: bool, expected_value: ValueType?): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let scalar = {
        let negative = item.kind.is(NodeKind.Unary)
        var operand = id
        var literal = item
        if negative {
            let operator = try operator_span(parsed, item)
            let spelling = read bytes[operator.begin as usize..operator.end as usize]
            if spelling == b"read" && !body.required_constant {
                return try check_read_operand(context, mut body, item, id, reachable, expected_value)
            }
            if spelling == b"mut" {
                return try check_mut_operand(context, mut body, item, id, reachable, expected_value)
            }
            if spelling == b"take" {
                let operand = child(parsed, item, 0u32)
                let root = ungroup(parsed, operand)
                let moved = try take_owned_place(context, mut body, operand, id, reachable)
                if moved.is_present() { return moved }
                if !body.required_constant, node(parsed, root).kind.is(NodeKind.Name),
                    let present(place) = try checked_place(context, mut body, operand),
                    let present(value) = place.target.scalar, !value_is_non_scalar(context, value) {
                    if let Binding.Parameter(index) = place.target.binding,
                        !body.required_constant && context.owner.index < context.declarations[context.owner.module_index].functions.len() {
                        let parameter = context.declarations[context.owner.module_index].functions[context.owner.index].parameters[index]
                        if let present((_, _)) = context.types.store.scalar_place(parameter) {
                            throw CheckError(CheckPhase.Ownership, node(parsed, root).span,
                                "cannot move out of a viewed place; a `take` argument consumes its value, so copy it into a binding first")
                        }
                    }
                    if let Binding.Local(slot) = place.target.binding {
                        let eligible = if let present(scalar) = value_scalar(context, mut body, value) { scalar.has_scalar_storage() } else { true }
                        if eligible {
                            body.record(id, Fact(present(value), present(Binding.TakeLocal(slot)), none))
                            let _ = body.taken_places.insert((false, slot))
                            return present(value)
                        }
                    }
                }
                let value = try expression(context, mut body, operand, reachable, byte_view, false, expected_value)
                body.record(id, Fact(value, none, none))
                return value
            }
            if spelling == b"*" {
                let operand = child(parsed, item, 0u32)
                let value = try expression(context, mut body, operand, reachable, false, false, none, false, false, true)
                let (deref, deref_bind) = match value {
                    present(ValueType.DoublePointer(_, inner)) => {
                        if !body.unsafe_context {
                            throw CheckError(CheckPhase.Unsafe, operator, "operation requires an unsafe block or unsafe function")
                        }
                        (present(ValueType.Store(context.types.store.thin_pointer_id(inner))), present(Binding.Ext(5u8, 0u8, operand, NodeId(0u32), NodeId(0u32))))
                    },
                    present(ValueType.ErasedPointer(_, shape)) => {
                        if !body.unsafe_context {
                            throw CheckError(CheckPhase.Unsafe, operator, "operation requires an unsafe block or unsafe function")
                        }
                        (present(ValueType.Erased(shape)), present(Binding.Ext(26u8, 3u8, operand, NodeId(0u32), NodeId(0u32))))
                    },
                    present(ValueType.ByteSlicePointer(PointerAccess.Mut)) => {
                        if !body.unsafe_context && !(try super.places.safe_view_operand(context, body, operand)) {
                            throw CheckError(CheckPhase.Unsafe, operator, "operation requires an unsafe block or unsafe function")
                        }
                        (present(ValueType.MutableBytes(SliceBacking.Anonymous)), none)
                    },
                    present(ValueType.ByteSlicePointer(_)) => {
                        if !body.unsafe_context && !(try super.places.safe_view_operand(context, body, operand)) {
                            throw CheckError(CheckPhase.Unsafe, operator, "operation requires an unsafe block or unsafe function")
                        }
                        let deref_ty = if let present(exp) = expected_value, exp.is_text() {
                            exp
                        } else { ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) }
                        (present(deref_ty), none)
                    },
                    present(ValueType.ReadProduct(p)) => (present(ValueType.Product(p)), none),
                    present(ValueType.ScalarView(s, _)) => (present(ValueType.Concrete(s)), none),
                    present(ValueType.Store(tid)) => {
                        if let present(thin) = context.types.store.thin_pointer_parts(tid) {
                            if !body.unsafe_context && !(try super.places.safe_view_operand(context, body, operand)) {
                                throw CheckError(CheckPhase.Unsafe, operator, "operation requires an unsafe block or unsafe function")
                            }
                            let deref_vt = match thin.pointee {
                                Pointee.Scalar(s) => ValueType.Concrete(s),
                                Pointee.Product(p) => ValueType.Product(p),
                                Pointee.Enumeration(e) => ValueType.Enumeration(e),
                                Pointee.Store(ptid) => store_value_type(context, ptid),
                                other => ValueType.from_data(context.types.store, context.types.store.pointee_value_type(other))
                            }
                            let bind = present(Binding.Ext(if let ValueType.Product(_) = deref_vt { 26u8 } else { 5u8 }, 0u8, operand, NodeId(0u32), NodeId(0u32)))
                            (present(deref_vt), bind)
                        } else if let present((pointee, is_raw, _)) = store_deref_info(context, tid) {
                            if is_raw && !body.unsafe_context && !(try super.places.safe_view_operand(context, body, operand)) {
                                throw CheckError(CheckPhase.Unsafe, operator, "operation requires an unsafe block or unsafe function")
                            }
                            let deref_vt = store_value_type(context, pointee)
                            let bind = if is_raw {
                                present(Binding.Ext(if let ValueType.Product(_) = deref_vt { 26u8 } else { 5u8 }, 0u8, operand, NodeId(0u32), NodeId(0u32)))
                            } else { none }
                            (present(deref_vt), bind)
                        } else { throw CheckError(CheckPhase.Type, operator, "dereference requires a view") }
                    },
                    none => (none, none),
                    _ => { throw CheckError(CheckPhase.Type, operator, "dereference requires a view") }
                }
                body.record(id, Fact(deref, deref_bind, none))
                return deref
            }
            if spelling == b"!" {
                let value = try expression(context, mut body, child(parsed, item, 0), reachable)
                if let present(actual) = value, value_is_non_scalar(context, actual) {
                    let present(fn_id) = unary_operator_overload(context, actual, b"Not".to_vec(), b"not".to_vec(), item.span) else {
                        throw unsupported_reason(item.span, CheckReason.UnsupportedOperator)
                    }
                    let res = present(ValueType.from_data(context.types.store, context.declarations[fn_id.module_index].functions[fn_id.index].result))
                    body.record(id, Fact(res, present(Binding.EnumComparison(fn_id)), none))
                    return res
                }
                if let present(type_value) = value, let present(concrete) = value_scalar(context, mut body, type_value),
                    (concrete.is(Scalar.Unit) || concrete.is(Scalar.Char) || concrete.is_float()) {
                    throw CheckError(CheckPhase.Type, item.span, "operation requires a resolved bool or integer type")
                }
                body.record(id, Fact(value, none, none))
                return value
            }
            if spelling != b"-" { throw unsupported_reason(item.span, CheckReason.UnsupportedOperator) }
            operand = child(parsed, item, 0)
            literal = node(parsed, operand)
            while literal.kind.is(NodeKind.Group) {
                operand = child(parsed, literal, 0)
                literal = node(parsed, operand)
            }
        }
        if literal.kind.is(NodeKind.Integer) {
            let span = literal.span
            let (suffix, magnitude) = try integer(read bytes[span.begin as usize..span.end as usize], span)
            let value = present(if let present(scalar) = suffix { ValueType.Concrete(scalar) } else { body.integers.fresh() })
            body.literals.push(Literal(id, operand, magnitude))
            var part = id
            while part.index != operand.index {
                part = child(parsed, node(parsed, part), 0)
                body.record(part, Fact(value, none, none))
            }
            value
        } else if literal.kind.is(NodeKind.Floating) {
            let span = literal.span
            let (scalar, raw_bits) = try floating_literal(read bytes[span.begin as usize..span.end as usize], expected_value, span)
            let sign = if scalar.is(Scalar.F32) { 0x80000000u64 } else { 0x8000000000000000u64 }
            let bits = raw_bits ^ sign
            let value = present(ValueType.Concrete(scalar))
            body.record(id, Fact(value, none, present(bits as u128)))
            return value
        } else {
            let value = try expression(context, mut body, child(parsed, item, 0), reachable)
            if let present(actual) = value, value_is_non_scalar(context, actual) {
                let present(fn_id) = unary_operator_overload(context, actual, b"Neg".to_vec(), b"neg".to_vec(), item.span) else {
                    throw unsupported_reason(item.span, CheckReason.UnsupportedOperator)
                }
                let res = present(ValueType.from_data(context.types.store, context.declarations[fn_id.module_index].functions[fn_id.index].result))
                body.record(id, Fact(res, present(Binding.EnumComparison(fn_id)), none))
                return res
            }
            if value.is_present() { body.negations.push(NodeId(id.index)) }
            value
        }
    }
    finish_expression(mut body, id, scalar, none, byte_view)
}

internal fn check_index<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode, id: NodeId,
    reachable: bool, byte_view: bool, expected_value: ValueType?, projecting: bool): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    var binding: Binding? = none
    let scalar = {
        let subscript = child(parsed, item, 1u32)
        let subscript_node = node(parsed, subscript)
        let scalar_index = !subscript_node.kind.is(NodeKind.Range)
        let base_id = child(parsed, item, 0u32)
        let base = try expression(context, mut body, base_id, reachable, false,
            false, if scalar_index { none } else { expected_value }, false, false, scalar_index || projecting, false,
            if scalar_index { ArrayOperand.Index } else { ArrayOperand.None })
        let fixed_length = if let present(ValueType.ConstantArray(target)) = base {
            let present(elements) = context.constants[target].elements else { panic("missing constant array elements") }
            binding = present(Binding.ConstantArrayIndex(target))
            present(elements.count)
        } else if let present(ValueType.Array(array)) = base {
            if !scalar_index {
                let allows_unsized = projecting || byte_view || match expected_value {
                    present(ValueType.TrackedSlice(_, _) | ValueType.MutableBytes(_) | ValueType.Text(_)) => true,
                    present(ValueType.Store(etid)) => context.types.store.is_view(etid),
                    _ => false
                }
                if !allows_unsized {
                    throw CheckError(CheckPhase.Type, item.span, "unsized value requires a view or a metadata-supporting owner", CheckReason.UnsizedValue)
                }
                let (bounds, _) = try check_slice_range(context, mut body, subscript_node, reachable, base)
                let view = present(if array.element.is(Scalar.U8) { ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) }
                    else { ValueType.TrackedSlice(SliceElement.Scalar(array.element), SliceBacking.Anonymous) })
                body.record(id, Fact(view, present(bounds), none))
                return view
            }
            let operand = ungroup(parsed, base_id)
            let addressed = if let present(fact) = body.expressions[operand.index as usize - body.first] {
                if let present(Binding.Local(_) | Binding.Parameter(_) | Binding.ProjectPlace(_, _) | Binding.ReadResultField(_, _)) = fact.binding {
                    true
                } else { false }
            } else { false }
            binding = present(Binding.ArrayIndex(addressed))
            present(array.count)
        } else if let present(ValueType.Store(tid)) = base,
            let present((_, present(length), _)) = store_index_info(context, tid) {
            if !scalar_index {
                let allows_unsized = projecting || byte_view || match expected_value {
                    present(ValueType.TrackedSlice(_, _) | ValueType.MutableBytes(_) | ValueType.Text(_)) => true,
                    present(ValueType.Store(etid)) => context.types.store.is_view(etid),
                    _ => false
                }
                if !allows_unsized {
                    throw CheckError(CheckPhase.Type, item.span, "unsized value requires a view or a metadata-supporting owner", CheckReason.UnsizedValue)
                }
                let (bounds, view) = try check_slice_range(context, mut body, subscript_node, reachable, base)
                body.record(id, Fact(view, present(bounds), none))
                return view
            }
            if context.types.store.is_array(tid) {
                let operand = ungroup(parsed, base_id)
                let addressed = if let present(fact) = body.expressions[operand.index as usize - body.first] {
                    if let present(Binding.Local(_) | Binding.Parameter(_) | Binding.ProjectPlace(_, _) | Binding.ReadResultField(_, _)) = fact.binding {
                        true
                    } else { false }
                } else { false }
                binding = present(Binding.ArrayIndex(addressed))
            }
            present(length as usize)
        } else if let present(ValueType.Store(tid)) = base,
            let present(thin) = context.types.store.thin_pointer_parts(tid) {
            match thin.pointee {
                Pointee.Array(array) => {
                    if !scalar_index {
                        let allows_unsized = projecting || byte_view || match expected_value {
                            present(ValueType.TrackedSlice(_, _) | ValueType.MutableBytes(_) | ValueType.Text(_)) => true,
                            present(ValueType.Store(etid)) => context.types.store.is_view(etid),
                            _ => false
                        }
                        if !allows_unsized {
                            throw CheckError(CheckPhase.Type, item.span, "unsized value requires a view or a metadata-supporting owner", CheckReason.UnsizedValue)
                        }
                        let (bounds, view) = try check_slice_range(context, mut body, subscript_node, reachable, present(ValueType.Array(array)))
                        body.record(id, Fact(view, present(bounds), none))
                        return view
                    }
                    binding = present(Binding.ArrayIndex(true))
                    present(array.count)
                },
                Pointee.Store(ptid) => {
                    if let present((_, present(length), _)) = store_index_info(context, ptid) {
                        if !scalar_index {
                            let allows_unsized = projecting || byte_view || match expected_value {
                                present(ValueType.TrackedSlice(_, _) | ValueType.MutableBytes(_) | ValueType.Text(_)) => true,
                                present(ValueType.Store(etid)) => context.types.store.is_view(etid),
                                _ => false
                            }
                            if !allows_unsized {
                                throw CheckError(CheckPhase.Type, item.span, "unsized value requires a view or a metadata-supporting owner", CheckReason.UnsizedValue)
                            }
                            let (bounds, view) = try check_slice_range(context, mut body, subscript_node, reachable, present(ValueType.Store(ptid)))
                            body.record(id, Fact(view, present(bounds), none))
                            return view
                        }
                        present(length as usize)
                    } else { none }
                },
                _ => none
            }
        } else {
            if let present(ValueType.ByteArray(length)) = base { present(length) } else { none }
        }
        var map_key_expected: ValueType? = none
        var is_map_index = false
        let element = if let present(Binding.ConstantArrayIndex(target)) = binding {
            present(ValueType.Concrete(context.constants[target].ty.scalar()))
        } else if let present(ValueType.Array(array)) = base {
            present(ValueType.Concrete(array.element))
        } else if let present(ValueType.Store(tid)) = base,
            let present((elem_tid, _, _)) = store_index_info(context, tid) {
            present(store_value_type(context, elem_tid))
        } else if let present(ValueType.Store(tid)) = base,
            let present(thin) = context.types.store.thin_pointer_parts(tid),
            let Pointee.Array(array) = thin.pointee {
            present(ValueType.Concrete(array.element))
        } else if let present(ValueType.Store(tid)) = base,
            let present(thin) = context.types.store.thin_pointer_parts(tid),
            let Pointee.Store(ptid) = thin.pointee,
            let present((elem_tid, _, _)) = store_index_info(context, ptid) {
            present(store_value_type(context, elem_tid))
        } else if let present(value) = base {
            if let present(element) = value.slice_element(context.types.store) {
                present(element)
            } else if let ValueType.ByteSlicePointer(_) = value {
                present(ValueType.Concrete(Scalar.U8))
            } else {
                let prod_opt = match value {
                    ValueType.Product(p) => present(p),
                    ValueType.ReadProduct(p) => present(p),
                    ValueType.Store(tid) => {
                        if let present(thin) = context.types.store.thin_pointer_parts(tid) {
                            match thin.pointee {
                                Pointee.Product(p) => present(p),
                                Pointee.Store(ptid) => store_product_id(context, ptid),
                                _ => none
                            }
                        } else {
                            let (inner, _, _) = store_unwrap_view(context, tid)
                            store_product_id(context, inner)
                        }
                    },
                    _ => none
                }
                if let present(product) = prod_opt {
                    let header = read context.declarations[product.module_index].products[product.index]
                    if let present(app) = header.application.as_view(), !app.arguments.is_empty(),
                        let origin_name = context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice(),
                        origin_name == b"List" || origin_name == b"Deque" {
                        let arg0 = app.arguments[0usize]
                        if context.types.store.identity_is_erased(arg0) { throw unsupported_reason(item.span, CheckReason.UnsupportedIndex) }
                        let present(elem_vt) = identity_to_value_type(context, arg0, true) else { throw unsupported_reason(item.span, CheckReason.UnsupportedIndex) }
                        if (origin_name == b"List" || origin_name == b"Deque") && scalar_index {
                            binding = present(Binding.ListIndex(product))
                        }
                        present(elem_vt)
                    } else if let present(app) = header.application.as_view(), app.arguments.len() >= 2usize,
                        context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"Map" {
                        is_map_index = true
                        let key_id = app.arguments[0usize]
                        map_key_expected = if context.types.store.identity_is_text(key_id) {
                            present(ValueType.Text(SliceBacking.Static))
                        } else if let present(pt) = context.types.store.identity_pointee(key_id) {
                            match pt {
                                Pointee.Scalar(s) => present(ValueType.Concrete(s)),
                                Pointee.Product(p) => present(ValueType.Product(p)),
                                Pointee.Enumeration(e) => present(ValueType.Enumeration(e)),
                                Pointee.Store(id) => present(ValueType.Store(id)),
                                _ => none
                            }
                        } else { none }
                        let arg1 = app.arguments[1usize]
                        if context.types.store.identity_is_erased(arg1) { throw unsupported_reason(item.span, CheckReason.UnsupportedIndex) }
                        let present(val_vt) = identity_to_value_type(context, arg1, true) else { throw unsupported_reason(item.span, CheckReason.UnsupportedIndex) }
                        if scalar_index {
                            if let present(d) = context.declarations[product.module_index].inherent_methods.get((0u8, product.index, b"get".to_vec())) {
                                if let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                                    binding = present(Binding.MapIndex(FunctionId(d.module_index, fi), child(parsed, item, 0u32), subscript))
                                }
                            } else if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                                context.libraries, product, b"get".to_vec(), false) {
                                body.product_demand = present(ProductDemand.GenericMethod(product, b"get".to_vec(), item.span))
                                throw unsupported_reason(item.span, CheckReason.UnsupportedIndex)
                            }
                        }
                        present(val_vt)
                    } else if let present(app) = header.application.as_view(), app.arguments.len() >= 2usize,
                        scalar_index,
                        context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"Table" {
                        map_key_expected = present(ValueType.Concrete(Scalar.Usize))
                        let present(d) = context.declarations[product.module_index].inherent_methods.get((0u8, product.index, b"get".to_vec())) else {
                            if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                                context.libraries, product, b"get".to_vec(), false) {
                                body.product_demand = present(ProductDemand.GenericMethod(product, b"get".to_vec(), item.span))
                            }
                            throw unsupported_reason(item.span, CheckReason.UnsupportedIndex)
                        }
                        let present(fi) = context.declarations[d.module_index].definition_ids[d.index] else {
                            throw unsupported_reason(item.span, CheckReason.UnsupportedIndex)
                        }
                        let get_res = context.declarations[d.module_index].functions[fi].result
                        let elem_vt = if let present(cp) = context.types.store.optional_payload_of(get_res) {
                            ValueType.from_data(context.types.store, context.types.store.copy_value_type(cp))
                        } else if let present(pay_tid) = context.types.store.optional_payload(get_res.id()) {
                            store_value_type(context, pay_tid)
                        } else {
                            throw unsupported_reason(item.span, CheckReason.UnsupportedIndex)
                        }
                        binding = present(Binding.MapIndex(FunctionId(d.module_index, fi), child(parsed, item, 0u32), subscript))
                        present(elem_vt)
                    } else if header.name.as_slice() == b"ArgsOs" {
                        let std_os = context.declarations[product.module_index].type_names.get(b"OsString".to_vec())
                        if scalar_index { binding = present(Binding.Ext(31u8, 0u8, child(parsed, item, 0u32), subscript, NodeId(0u32))) }
                        if let present(found) = std_os, let NominalType.Product(os_id) = *found { present(ValueType.ReadProduct(os_id)) }
                        else if let present(imp) = context.declarations[product.module_index].imports.get(b"OsString".to_vec()),
                            let present(NominalType.Product(os_id)) = imp.nominal { present(ValueType.ReadProduct(os_id)) }
                        else { throw unsupported_reason(item.span, CheckReason.UnsupportedIndex) }
                    } else {
                        if !scalar_index {
                            for m_idx in 0usize..context.declarations.len() {
                                if let present(nominal) = context.declarations[m_idx].type_names.get(b"IndexRange".to_vec()),
                                    let NominalType.Interface(contract) = *nominal,
                                    let success(fn_id) = capture context.declarations[contract.module_index].interfaces.select(
                                        contract.index, interfaces.Target.Product(product), List<Pointee>(), b"index_range".to_vec(), item.span) {
                                    let sig = read context.declarations[fn_id.module_index].functions[fn_id.index]
                                    var valid_bounds = sig.parameters.len() == 3usize &&
                                        sig.parameters[1usize].is_scalar(Scalar.Usize) &&
                                        if let present(eid) = context.types.store.enumeration_of(sig.parameters[2usize]) {
                                            context.declarations[eid.module_index].enumerations[eid.index].name.as_slice() == b"RangeEnd"
                                        } else { false }
                                    // Every bound a `RangeEnd` variant carries is a `usize` position.
                                    if valid_bounds, let present(eid) = context.types.store.enumeration_of(sig.parameters[2usize]) {
                                        let variants = read context.declarations[eid.module_index].enumerations[eid.index].variants
                                        for vi in 0usize..variants.len() {
                                            for ti in 0usize..variants[vi].types.len() {
                                                if !variants[vi].types[ti].is_scalar(Scalar.Usize) { valid_bounds = false }
                                            }
                                        }
                                    }
                                    if !valid_bounds {
                                        throw CheckError(CheckPhase.Type, item.span, "range indexing protocol requires bounds usize and core.ops.RangeEnd")
                                    }
                                }
                            }
                            throw CheckError(CheckPhase.Type, item.span, "range indexing requires an array, slice or a type implementing core.ops.IndexRange")
                        }
                        if value.is_text() && scalar_index {
                            throw CheckError(CheckPhase.Type, subscript_node.span, "Text cannot be indexed by an integer")
                        }
                        // An integer literal subscript selects a `core.ops.Index` implementation by its type: a
                        // suffix names it, an unsuffixed literal takes the only integer implementation and keeps
                        // the default `i32` when several fit. The selected obligation must hold; lowering the
                        // user `index` call is still missing.
                        if subscript_node.kind.is(NodeKind.Integer) {
                            if let present(contract) = core_index_interface(context) {
                                let literal_span = subscript_node.span
                                let (suffix, _) = try integer(read bytes[literal_span.begin as usize..literal_span.end as usize], literal_span)
                                let table = read context.declarations[contract.module_index].interfaces
                                let chosen = if let present(scalar) = suffix { scalar } else {
                                    var only: Scalar? = none
                                    var count = 0usize
                                    let candidates = [Scalar.I8, Scalar.I16, Scalar.I32, Scalar.I64, Scalar.I128, Scalar.Isize,
                                        Scalar.U8, Scalar.U16, Scalar.U32, Scalar.U64, Scalar.U128, Scalar.Usize]
                                    for ci in 0usize..candidates.len() {
                                        var supplied = List<Pointee>()
                                        supplied.push(Pointee.Scalar(candidates[ci]))
                                        if let success(_) = capture table.select(contract.index, interfaces.Target.Product(product),
                                            take supplied, b"index".to_vec(), item.span) {
                                            only = present(candidates[ci])
                                            count += 1usize
                                        }
                                    }
                                    if count == 1usize, let present(scalar) = only { scalar } else { Scalar.I32 }
                                }
                                var chosen_arguments = List<Pointee>()
                                chosen_arguments.push(Pointee.Scalar(chosen))
                                let _ = try table.select(contract.index, interfaces.Target.Product(product), take chosen_arguments,
                                    b"index".to_vec(), item.span)
                            }
                        }
                        throw unsupported_reason(item.span, CheckReason.UnsupportedIndex)
                    }
                } else {
                    if value.is_text() || (if let ValueType.Store(tid) = value { store_is_text(context, tid) } else { false }) {
                        if scalar_index {
                            throw CheckError(CheckPhase.Type, subscript_node.span, "Text cannot be indexed by an integer")
                        }
                        present(ValueType.Text(SliceBacking.Anonymous))
                    } else if !scalar_index {
                        throw CheckError(CheckPhase.Type, item.span, "range indexing requires an array, slice or a type implementing core.ops.IndexRange")
                    } else {
                        throw unsupported_reason(item.span, CheckReason.UnsupportedIndex)
                    }
                }
            }
        } else { none }
        if subscript_node.kind.is(NodeKind.Range) {
            let allows_unsized = projecting || byte_view || match expected_value {
                present(ValueType.TrackedSlice(_, _) | ValueType.MutableBytes(_) | ValueType.Text(_)) => true,
                present(ValueType.Store(tid)) => context.types.store.is_view(tid),
                _ => false
            }
            if !allows_unsized {
                throw CheckError(CheckPhase.Type, item.span, "unsized value requires a view or a metadata-supporting owner", CheckReason.UnsizedValue)
            }
            let (bounds, view) = try check_slice_range(context, mut body, subscript_node, reachable, base)
            body.record(id, Fact(view, present(bounds), none))
            return view
        }
        let span = subscript_node.span
        let offset = try expression(context, mut body, subscript, reachable && base.is_present(), false, false, map_key_expected)
        if !is_map_index, let present(value) = offset, !value_scalar(context, mut body, value).or(Scalar.I32).is(Scalar.Usize) {
            try require_value_type(context, mut body, offset, ValueType.Concrete(Scalar.I32), span)
        }
        let symbolic_extent = if !context.type_arguments.is_empty(),
            let present(fact) = body.expressions[ungroup(parsed, base_id).index as usize - body.first],
            let present(Binding.Parameter(slot)) = fact.binding,
            !body.required_constant && context.owner.index < context.declarations[context.owner.module_index].parameter_owners.len() {
            let owner = read context.declarations[context.owner.module_index]
            let header = read owner.function_headers[owner.parameter_owners[context.owner.index]]
            if let present(generic) = header.generics.as_view(), slot < generic.parameters.len(),
                let super.super.GenericType.ConstArray(_, _, _) = generic.parameters[slot] { true } else { false }
        } else { false }
        if !symbolic_extent, let present(length) = fixed_length, subscript_node.kind.is(NodeKind.Integer) {
            let (_, magnitude) = try integer(read bytes[span.begin as usize..span.end as usize], span)
            if magnitude >= length as u128 {
                throw CheckError(CheckPhase.Type, span, "array index is out of bounds")
            }
        }
        if offset.is_present() { element } else { none }
    }
    finish_expression(mut body, id, scalar, binding, byte_view)
}

// A generic enum declared in scope whose every parameter has a default type.
fn defaulted_enum_template<region r>(read context: Context<region r>, read spelling: List<u8>): bool {
    let scope = read context.declarations[context.owner.module_index]
    let target = if let present(found) = scope.type_names.get(spelling) { present(*found) }
        else if let present(imported) = scope.imports.get(spelling) { imported.nominal }
        else { none }
    let present(NominalType.Enumeration(origin)) = target else { return false }
    let template = read context.declarations[origin.module_index].enumerations[origin.index]
    if template.parameters.is_empty() { return false }
    for parameter in template.parameters.as_slice() {
        if parameter.default_type.is_none() { return false }
    }
    true
}

internal fn check_name_or_field<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode, id: NodeId,
    reachable: bool, byte_view: bool, expected_value: ValueType?, projecting: bool, array_operand: ArrayOperand): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    var binding: Binding? = none
    let scalar = {
        if item.kind.is(NodeKind.Name) && !context.type_arguments.is_empty() &&
            resolve_local_binding(body, try name(bytes, parsed, item)).is_none(),
            context.owner.index < context.declarations[context.owner.module_index].parameter_owners.len() {
            // Also inside a required constant such as `{N + 1}`, where the specialization binds `N`.
            let spelling = try name(bytes, parsed, item)
            let owner = read context.declarations[context.owner.module_index]
            let header = read owner.function_headers[owner.parameter_owners[context.owner.index]]
            if let present(generic) = header.generics.as_view() {
                for key in 0usize..generic.names.len() {
                    if !generic.const_parameters.contains_key(key) { continue }
                    if generic.names[key].as_slice() == spelling.as_slice(),
                        key < context.type_arguments.len(),
                        let GenericArgument.Constant(scalar, bits) = context.type_arguments[key] {
                        let value = present(ValueType.Concrete(scalar))
                        body.record(id, Fact(value, none, present(bits)))
                        return value
                    }
                }
            }
        }
        if item.kind.is(NodeKind.Field) && !body.required_constant,
            let present(root) = take try atomic_path(context, node(parsed, child(parsed, item, 0u32)), b"Ordering"),
            context.resolve(body, root).is_none() {
            let member = node(parsed, child(parsed, item, 1u32))
            let spelling = try name(bytes, parsed, member)
            let order = if spelling.as_slice() == b"Relaxed" { nylon_types.AtomicOrdering.Relaxed }
                else if spelling.as_slice() == b"Release" { nylon_types.AtomicOrdering.Release }
                else if spelling.as_slice() == b"Acquire" { nylon_types.AtomicOrdering.Acquire }
                else if spelling.as_slice() == b"AcqRel" { nylon_types.AtomicOrdering.AcqRel }
                else if spelling.as_slice() == b"SeqCst" { nylon_types.AtomicOrdering.SeqCst }
                else { throw CheckError(CheckPhase.Name, member.span, "unknown atomic ordering") }
            body.record(id, Fact(present(ValueType.AtomicOrdering), present(Binding.AtomicOrder(order)), none))
            return present(ValueType.AtomicOrdering)
        }
        let qualified = item.kind.is(NodeKind.Field)
        if qualified {
            if let present((product, member, value)) = try constructor_field(context, body, item) {
                if let ValueType.Array(_) = value { let ArrayOperand.Index = array_operand else { throw unsupported_reason(item.span, CheckReason.UnsupportedArrayValue) } }
                let result = present(value)
                body.record(id, Fact(result, present(Binding.ReadResultField(product, member)), none))
                return result
            }
            if let present(found) = try checked_place(context, mut body, id) {
                if !projecting, let Binding.Project(owner, _) | Binding.ProjectPlace(owner, _) | Binding.LoadField(owner, _) = found.target.binding {
                    try super.places.require_union_read(context, body, owner, item.span)
                }
                if found.borrowed_field && !projecting && value_is_owned(context, found.target.scalar) {
                    throw CheckError(CheckPhase.Ownership, item.span, "cannot move out of a viewed place")
                }
                if !projecting, let present((member, split_on_binding)) = try owned_product_field_place(context, body, id, found) {
                    let owned = value_is_owned(context, found.target.scalar)
                    let outcome = if let present(ValueType.Outcome(_)) = found.target.scalar { split_on_binding } else { false }
                    if owned || outcome {
                        if try place_is_borrowed(context, body, id, found) {
                            throw CheckError(CheckPhase.Ownership, item.span, "cannot move out of a viewed place")
                        }
                        let _ = body.taken_places.insert((found.path.root.parameter, found.path.root.index))
                        body.record(id, Fact(found.target.scalar,
                            present(Binding.TakeProductField(found.path.root.parameter, found.path.root.index, member, split_on_binding)), none))
                        return found.target.scalar
                    }
                }
                return found.target.scalar
            }
            let base = child(parsed, item, 0u32)
            let base_node = node(parsed, base)
            let is_value_field = (try field_value_base(context, body, base_node)) ||
                (body.required_constant && base_node.kind.is(NodeKind.Name) &&
                    resolve_local_binding(body, try name(bytes, parsed, base_node)).is_present())
            if is_value_field {
                let value = try expression(context, mut body, base, reachable, false, false, none, false, false, true)
                let present(actual) = value else {
                    body.record(id, Fact(none, none, none))
                    return none
                }
                if let present(bf) = checked_fact(body, ungroup(parsed, base)),
                    let present(Binding.Function(target)) = bf.binding {
                    if target.index < context.declarations[target.module_index].functions.len() {
                        let fsrc = source_file(context.sources, target.module_index)
                        let fdecl = node(fsrc.syntax, context.declarations[target.module_index].functions[target.index].declaration)
                        for fi in fdecl.children.begin..fdecl.children.end {
                            if node(fsrc.syntax, fsrc.syntax.children[fi as usize]).kind.is(NodeKind.TypeOpaque) {
                                throw CheckError(CheckPhase.Name, item.span, "opaque return type does not expose hidden fields")
                            }
                        }
                    }
                }
                if actual.is_text() || (if let ValueType.Store(tid) = actual { store_is_text(context, tid) } else { false }) {
                    let member = node(parsed, child(parsed, item, 1u32)).span
                    if read bytes[member.begin as usize..member.end as usize] == b"bytes" {
                        let result = if let ValueType.Text(SliceBacking.Parameter(source)) = actual {
                            present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Parameter(source)))
                        } else if let ValueType.Text(SliceBacking.Static) = actual { present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)) }
                        else { present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) }
                        body.record(id, Fact(result, present(Binding.TextBytes(base)), none))
                        return result
                    }
                }
                if let ValueType.Store(tid) = actual {
                    if let present(thin) = context.types.store.thin_pointer_parts(tid) {
                        match thin.pointee {
                            Pointee.Product(product) => {
                                let (field_index, fval) = try product_field(context, product, item)
                                if !projecting { try super.places.require_union_read(context, body, product, item.span) }
                                try require_borrow_field(fval, item.span)
                                let result = present(fval)
                                body.record(id, Fact(result, present(Binding.Project(product, field_index)), none))
                                return result
                            },
                            Pointee.Store(ptid) => {
                                if let present(product) = store_product_id(context, ptid) {
                                    let (field_index, fval) = try product_field(context, product, item)
                                    if !projecting { try super.places.require_union_read(context, body, product, item.span) }
                                    try require_borrow_field(fval, item.span)
                                    let result = present(fval)
                                    body.record(id, Fact(result, present(Binding.Project(product, field_index)), none))
                                    return result
                                }
                                let member_node = node(parsed, child(parsed, item, 1u32))
                                let member_bytes = read bytes[member_node.span.begin as usize..member_node.span.end as usize]
                                let present((_, field_tid, _)) = store_field_info(context, ptid, member_bytes) else {
                                    throw CheckError(CheckPhase.Name, Span(item.span.source, item.span.begin, member_node.span.end), "unknown field", CheckReason.UnknownField)
                                }
                                let result = present(store_value_type(context, field_tid))
                                body.record(id, Fact(result, none, none))
                                return result
                            },
                            _ => throw unsupported_reason(item.span, CheckReason.UnsupportedPointerField)
                        }
                    }
                    let (inner, was_view, _) = store_unwrap_view(context, tid)
                    if let present(product) = store_product_id(context, inner) {
                        let (field_index, fval) = try product_field(context, product, item)
                        if !projecting { try super.places.require_union_read(context, body, product, item.span) }
                        if was_view { try require_borrow_field(fval, item.span) }
                        let result = present(fval)
                        body.record(id, Fact(result, present(Binding.Project(product, field_index)), none))
                        return result
                    }
                    let member_node = node(parsed, child(parsed, item, 1u32))
                    let member_bytes = read bytes[member_node.span.begin as usize..member_node.span.end as usize]
                    let present((_, field_tid, _)) = store_field_info(context, tid, member_bytes) else {
                        throw CheckError(CheckPhase.Name, Span(item.span.source, item.span.begin, member_node.span.end), "unknown field", CheckReason.UnknownField)
                    }
                    if context.types.store.is_view(field_tid) {
                        let _ = body.safe_view_nodes.insert(id.index + 0u32)
                    }
                    let result = present(store_value_type(context, field_tid))
                    body.record(id, Fact(result, none, none))
                    return result
                }
                let (product, borrowed) = match actual {
                    ValueType.Product(product) => (product, false),
                    ValueType.RegionProduct(product, _) => (product, false),
                    ValueType.MutReceiverResult(product) => (product, false),
                    ValueType.ReadProduct(product) => (product, true),
                    ValueType.ReadByteProduct(product) => (product, false),
                    ValueType.VaList => {
                        throw CheckError(CheckPhase.Name, Span(item.span.source, item.span.begin, node(parsed, child(parsed, item, 1u32)).span.end), "unknown field", CheckReason.UnknownField)
                    },
                    _ => throw unsupported_reason(item.span, CheckReason.UnsupportedFieldValue)
                }
                let (field_index, value) = try product_field(context, product, item)
                if !projecting { try super.places.require_union_read(context, body, product, item.span) }
                if borrowed { try require_borrow_field(value, item.span) }
                let field_type = context.layouts[product.module_index][product.index].fields[field_index].field_type
                let ftid = field_type.id()
                let value = if let ValueType.RegionProduct(_, backing) = actual {
                    if let present(SliceBacking.Parameter(_)) = context.types.store.text_backing_of(DataType.Store(ftid)) {
                        if let SliceBacking.Temporary(_) = backing { value } else { ValueType.Text(backing) }
                    } else if let present((_, SliceBacking.Parameter(_))) = context.types.store.field_slice_of(field_type),
                        let present((element, _)) = value.slice() {
                        ValueType.TrackedSlice(element, backing)
                    } else if let SliceBacking.Parameter(_) = backing, let ValueType.Product(nested) = value,
                        context.types.store.field_region_product_of(field_type).is_none(),
                        context.types.store.product_of(DataType.Store(ftid)).is_present(),
                        context.layouts[nested.module_index][nested.index].region_field.is_present() {
                        // A region product stored by value in a region-product parameter (`self.inner` of
                        // `Holder<Src<region r>>`) views that parameter's region, as its text and slices do.
                        ValueType.RegionProduct(nested, backing)
                    } else { value }
                } else { value }
                let result = present(value)
                if body.safe_view_nodes.contains(ungroup(parsed, base).index) {
                    let _ = body.safe_view_nodes.insert(id.index + 0u32)
                }
                body.record(id, Fact(result, present(Binding.Project(product, field_index)), none))
                return result
            }
            if base_node.kind.is(NodeKind.GenericApply) {
                let gbase = node(parsed, child(parsed, base_node, 0u32))
                let specialized_enum = context.declarations[context.owner.module_index].enum_applications.get(base_node.span.begin)
                let owner_opt = if let present(eid) = specialized_enum { present(*eid) }
                    else {
                        match capture enum_owner(context, body, gbase, none) {
                            success(o) => o,
                            failure(_) => {
                                body.product_demand = present(ProductDemand.GenericApplyProduct(context.owner.module_index, base, base_node.span))
                                throw unsupported_reason(base_node.span, CheckReason.UnsupportedEnumValue)
                            }
                        }
                    }
                if let present(owner) = owner_opt {
                    let enumeration = read context.declarations[owner.module_index].enumerations[owner.index]
                    let member = node(parsed, child(parsed, item, 1u32))
                    let spelling = try name(bytes, parsed, member)
                    if let present(index) = enumeration.variant_indices.get(spelling) {
                        let variant = read enumeration.variants[*index]
                        if variant.types.is_empty() {
                            let variant_binding = if enumeration.has_payloads { Binding.ConstructVariant(*index) }
                                else { Binding.EnumVariant(variant.discriminant_bits) }
                            let result = present(ValueType.Enumeration(owner))
                            body.record(id, Fact(result, present(variant_binding), none))
                            return result
                        }
                    }
                }
            }
            if base_node.kind.is(NodeKind.Name) {
                let member = node(parsed, child(parsed, item, 1u32)).span
                let spelling = read bytes[member.begin as usize..member.end as usize]
                let bits = spelling == b"BITS" || spelling == b"`BITS`"
                let minimum = spelling == b"MIN" || spelling == b"`MIN`"
                let maximum = spelling == b"MAX" || spelling == b"`MAX`"
                if bits || minimum || maximum {
                    let owner = try name(bytes, parsed, base_node)
                    if let present(scalar) = primitive_scalar(owner.as_slice()), scalar.integer_width() != 0u32 {
                        let width = scalar.integer_width()
                        let value = if bits { width as u128 }
                            else if maximum { scalar.integer_mask() >> (scalar.is_signed() as u32) }
                            else if scalar.is_signed() { 1u128 << (width - 1u32) }
                            else { 0u128 }
                        let result = present(ValueType.Concrete(if bits { Scalar.U32 } else { scalar }))
                        body.record(id, Fact(result, none, present(value)))
                        return result
                    }
                    if owner.as_slice() == b"char" && (minimum || maximum) {
                        let value = if maximum { 0x10ffffu128 } else { 0u128 }
                        let result = present(ValueType.Concrete(Scalar.Char))
                        body.record(id, Fact(result, none, present(value)))
                        return result
                    }
                }
                let owner = try name(bytes, parsed, base_node)
                if let present(scalar) = primitive_scalar(owner.as_slice()), scalar.is_float() {
                    let f64_ty = scalar.is(Scalar.F64)
                    let float_const: (Scalar, u128)? = if spelling == b"MIN" {
                        present((scalar, if f64_ty { 0xffefffffffffffffu64 as u128 } else { 0xff7fffffu64 as u128 }))
                    } else if spelling == b"MAX" {
                        present((scalar, if f64_ty { 0x7fefffffffffffffu64 as u128 } else { 0x7f7fffffu64 as u128 }))
                    } else if spelling == b"EPSILON" {
                        present((scalar, if f64_ty { 0x3cb0000000000000u64 as u128 } else { 0x34000000u64 as u128 }))
                    } else if spelling == b"MIN_POSITIVE" {
                        present((scalar, if f64_ty { 0x0010000000000000u64 as u128 } else { 0x00800000u64 as u128 }))
                    } else if spelling == b"NAN" {
                        present((scalar, if f64_ty { 0x7ff8000000000000u64 as u128 } else { 0x7fc00000u64 as u128 }))
                    } else if spelling == b"INFINITY" {
                        present((scalar, if f64_ty { 0x7ff0000000000000u64 as u128 } else { 0x7f800000u64 as u128 }))
                    } else if spelling == b"NEG_INFINITY" {
                        present((scalar, if f64_ty { 0xfff0000000000000u64 as u128 } else { 0xff800000u64 as u128 }))
                    } else if spelling == b"DIGITS" {
                        present((Scalar.U32, if f64_ty { 15u128 } else { 6u128 }))
                    } else if spelling == b"MANTISSA_DIGITS" {
                        present((Scalar.U32, if f64_ty { 53u128 } else { 24u128 }))
                    } else if spelling == b"RADIX" {
                        present((Scalar.U32, 2u128))
                    } else if spelling == b"MIN_EXP" {
                        present((Scalar.I32, (if f64_ty { (-1021i32) as u32 } else { (-125i32) as u32 }) as u128))
                    } else if spelling == b"MAX_EXP" {
                        present((Scalar.I32, if f64_ty { 1024u128 } else { 128u128 }))
                    } else if spelling == b"MIN_10_EXP" {
                        present((Scalar.I32, (if f64_ty { (-307i32) as u32 } else { (-37i32) as u32 }) as u128))
                    } else if spelling == b"MAX_10_EXP" {
                        present((Scalar.I32, if f64_ty { 308u128 } else { 38u128 }))
                    } else { none }
                    if let present((res_scalar, val)) = float_const {
                        let result = present(ValueType.Concrete(res_scalar))
                        body.record(id, Fact(result, none, present(val)))
                        return result
                    }
                }
            }
            let expected_enum = match expected_value {
                present(ValueType.Enumeration(id)) => present(id),
                present(ValueType.Store(tid)) => store_enum_id(context, tid),
                _ => none
            }
            var enum_const: usize? = none
            // A generic enum named without arguments or an expected type takes its declared
            // defaults (`Defaulted.Empty`), materialized as for `Defaulted<...>.Empty`.
            let bare_enum = expected_enum.is_none() && base_node.kind.is(NodeKind.Name)
            let defaulted_enum = context.declarations[context.owner.module_index].enum_applications.get(base_node.span.begin)
            let resolved_owner = if bare_enum, let present(eid) = defaulted_enum { present(*eid) }
                else if bare_enum {
                    match capture enum_owner(context, body, base_node, expected_enum) {
                        success(o) => o,
                        failure(error) => {
                            if let CheckPhase.Feature = error.phase {
                                let spelling = try name(bytes, parsed, base_node)
                                if defaulted_enum_template(context, spelling) {
                                    body.product_demand = present(ProductDemand.GenericApplyProduct(context.owner.module_index, base, base_node.span))
                                }
                            }
                            throw error
                        }
                    }
                } else { try enum_owner(context, body, base_node, expected_enum) }
            if let present(owner) = resolved_owner {
                let enumeration = read context.declarations[owner.module_index].enumerations[owner.index]
                let member = node(parsed, child(parsed, item, 1u32))
                let spelling = try name(bytes, parsed, member)
                if let present(index) = enumeration.variant_indices.get(spelling) {
                    if !enumeration.copyable && !enumeration.value_eligible && enumeration.payload_layout.is_none() { throw unsupported_reason(item.span, CheckReason.UnsupportedEnumValue) }
                    let variant = read enumeration.variants[*index]
                    if !variant.types.is_empty() {
                        throw CheckError(CheckPhase.Type, member.span, "enum variant requires payload arguments")
                    }
                    let variant_binding = if enumeration.has_payloads { Binding.ConstructVariant(*index) }
                        else { Binding.EnumVariant(variant.discriminant_bits) }
                    let result = present(ValueType.Enumeration(owner))
                    body.record(id, Fact(result, present(variant_binding), none))
                    return result
                } else if let present(cidx) = try inherent_constant_lookup(context, InherentOwner.Enumeration(owner), spelling, item.span) {
                    enum_const = present(cidx)
                } else {
                    throw CheckError(CheckPhase.Name, member.span, "unknown enum variant")
                }
            }
            if let present(cidx) = enum_const {
                let constant = context.constants[cidx]
                let vt = match constant.ty {
                    ConstantType.Scalar(sc) => ValueType.Concrete(sc),
                    ConstantType.StaticText(_) => ValueType.Text(SliceBacking.Static),
                    ConstantType.Deferred(_) => try deferred_constant_type(context, constant, item.span),
                    _ => throw unsupported_reason(item.span, CheckReason.UnsupportedConstantType)
                }
                let result = present(vt)
                body.record(id, Fact(result, present(Binding.Constant(cidx)), none))
                return result
            }
        }
        let assoc_const = if qualified {
            try associated_constant_target(context, body, node(parsed, child(parsed, item, 0u32)), node(parsed, child(parsed, item, 1u32)), item.span)
        } else { none }
        let scope = if qualified && assoc_const.is_none() {
            try module_target(context, body, node(parsed, child(parsed, item, 0u32)), item.span)
        } else { context.owner.module_index }
        let identifier = try name(bytes, parsed, if qualified { node(parsed, child(parsed, item, 1u32)) } else { item })
        let local_found = if !qualified {
            if body.required_constant { resolve_local_binding(body, identifier) } else { context.resolve(body, identifier) }
        } else { none }
        let const_found = if local_found.is_none() {
            if let present(ac) = assoc_const { present(ac) }
            else { try constant_target(context, scope, identifier, item.span) }
        } else { none }
        if let present(found) = local_found {
            if context.format_parameter(found.binding) {
                throw CheckError(if body.checking_closure { CheckPhase.CapturedFormat } else { CheckPhase.Type }, item.span, "a 'format' parameter can only be forwarded to another 'format' parameter or used as a method receiver")
            }
            let empty = [0usize; 0]
            if let Binding.DirectCallbackParameter(_) | Binding.OptionalCellParameter(_, _) = found.binding {
                throw unsupported_reason(item.span, CheckReason.UnsupportedBindingValue)
            }
            let access = if !projecting && found.writable, let Binding.MutableAlias(_) = found.binding {
                LoanMode.Exclusive
            } else { LoanMode.Shared }
            // A default value only borrows an earlier parameter that needs no drop.
            let borrowed_default = body.default_argument && !has_destructor(context, found.scalar) &&
                !default_is_taken(context, item.span)
            if !projecting && !borrowed_default && value_is_owned(context, found.scalar) {
                return try take_owned_place(context, mut body, id, id, reachable, true)
            }
            if !projecting, let present(ValueType.MutableBytes(_)) = found.scalar {
                throw CheckError(CheckPhase.Ownership, item.span, "mutable byte slice requires a scoped reborrow")
            }
            if let present(ValueType.ExclusiveByteDescriptor(_, _)) = found.scalar {
                throw CheckError(CheckPhase.Ownership, item.span, "exclusive descriptor requires a scoped field reborrow")
            }
            if !projecting, let present(ValueType.AtomicPlace(_)) = found.scalar {
                throw CheckError(CheckPhase.Ownership, item.span, "cannot move out of borrowed atomic storage")
            }
            binding = if let Binding.MutableAlias(slot) = found.binding { present(Binding.Local(slot)) }
                else { present(found.binding) }
            found.scalar
        } else if let present(index) = const_found {
            let constant = context.constants[index]
            if constant.mutable && !body.unsafe_context && !is_immutable_static_decl(context, constant) {
                throw CheckError(CheckPhase.Unsafe, item.span, "operation requires an unsafe block or unsafe function")
            }
            if let ConstantType.StaticAtomic(scalar, slot) = constant.ty {
                if body.required_constant { throw unsupported_reason(item.span, CheckReason.UnsupportedRequiredConstant) }
                if !projecting { throw CheckError(CheckPhase.Ownership, item.span, "cannot move out of static storage") }
                binding = present(Binding.StaticAtomic(slot))
                present(ValueType.AtomicPlace(scalar))
            } else if let ConstantType.StaticOptionalCell(_, _) = constant.ty {
                throw CheckError(CheckPhase.Ownership, item.span, "cannot move out of static storage")
            } else if let ConstantType.StaticProduct(_, _, slot) = constant.ty {
                let sp_vt = try deferred_constant_type(context, constant, item.span)
                if !projecting && value_is_owned(context, present(sp_vt)) {
                    throw CheckError(CheckPhase.Ownership, item.span, "cannot move out of static storage")
                }
                if !body.required_constant, let present(storage) = slot {
                    binding = present(Binding.StaticAggregate(storage))
                } else { binding = present(Binding.Constant(index)) }
                present(sp_vt)
            } else if let ConstantType.Deferred(_) = constant.ty {
                let deferred_vt = try deferred_constant_type(context, constant, item.span)
                if body.required_constant {
                    if projecting, let ValueType.Product(pid) = deferred_vt,
                        !context.declarations[pid.module_index].products[pid.index].copyable {
                        throw CheckError(CheckPhase.Feature, item.span, "required projection of a non-Copy associated value is not implemented")
                    }
                    binding = present(Binding.Constant(index))
                    present(deferred_vt)
                } else if let ValueType.Concrete(Scalar.Unit) = deferred_vt {
                    binding = present(Binding.DirectCallbackArgument)
                    present(deferred_vt)
                } else if let ValueType.Concrete(_) = deferred_vt {
                    binding = present(Binding.Constant(index))
                    present(deferred_vt)
                } else if let ValueType.Enumeration(eid) = deferred_vt,
                    !context.declarations[eid.module_index].enumerations[eid.index].has_payloads {
                    let csrc = source_file(context.sources, constant.module_index)
                    let cnode = node(csrc.syntax, ungroup(csrc.syntax, constant.initializer))
                    if cnode.kind.is(NodeKind.Field) {
                        let mnode = node(csrc.syntax, child(csrc.syntax, cnode, 1u32))
                        let msp = try name(csrc.bytes.as_slice(), csrc.syntax, mnode)
                        let edef = read context.declarations[eid.module_index].enumerations[eid.index]
                        if let present(vi) = edef.variant_indices.get(msp) {
                            binding = present(Binding.EnumVariant(edef.variants[*vi].discriminant_bits))
                        }
                    }
                    if binding.is_none() { binding = present(Binding.Constant(index)) }
                    present(deferred_vt)
                } else {
                    if constant.is_static && !projecting && value_is_owned(context, present(deferred_vt)) {
                        throw CheckError(CheckPhase.Ownership, item.span, "cannot move out of static storage")
                    }
                    binding = present(Binding.Constant(index))
                    present(deferred_vt)
                }
            } else if let present(elements) = constant.elements {
                if !body.required_constant && elements.static_storage {
                    let sc = constant.ty.scalar()
                    if let ArrayOperand.Index = array_operand {
                        present(ValueType.ConstantArray(index))
                    } else if sc.is(Scalar.U8) {
                        binding = present(Binding.StaticArrayView(index))
                        present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static))
                    } else {
                        binding = present(Binding.StaticArrayView(index))
                        present(ValueType.TrackedSlice(SliceElement.Scalar(sc), SliceBacking.Static))
                    }
                } else {
                    if !body.required_constant {
                        let ArrayOperand.Index = array_operand else { throw unsupported_reason(item.span, CheckReason.UnsupportedArrayValue) }
                    }
                    present(ValueType.ConstantArray(index))
                }
            } else {
                let vt = constant.ty.value_type()
                binding = if !body.required_constant, let ValueType.Concrete(Scalar.Unit) = vt {
                    present(Binding.DirectCallbackArgument)
                } else if !body.required_constant, let ConstantType.StaticScalar(_, slot) = constant.ty {
                    present(Binding.StaticScalar(slot))
                } else { present(Binding.Constant(index)) }
                present(vt)
            }
        } else if !body.required_constant, let present(ValueType.Callable(contract)) = expected_value {
            let declaration = try function_target(context, scope, identifier, item.span)
            let present(index) = context.declarations[declaration.module_index].definition_ids[declaration.index] else {
                throw unsupported_reason(item.span, CheckReason.UnsupportedCallableValue)
            }
            let target = FunctionId(declaration.module_index, index)
            let signature = read context.declarations[target.module_index].functions[target.index]
            if !signature.format_parameters.is_empty() {
                throw CheckError(CheckPhase.Type, item.span, "a function with a 'format' parameter cannot be used as a value")
            }
            let expected = read context.declarations[0usize].callables[contract]
            if signature.unsafe_call && !expected.unsafe_call {
                throw CheckError(CheckPhase.Type, item.span, "expected fn, found unsafe fn")
            }
            if expected.c_abi != signature.c_symbol.is_present() {
                throw CheckError(CheckPhase.Type, item.span, "function item does not match the callable contract")
            }
            if let present(symbol) = signature.c_symbol.as_view(), expected.c_unwind != symbol.unwind {
                throw CheckError(CheckPhase.Type, item.span, "function item does not match the callable contract")
            }
            if let present(symbol) = signature.c_symbol.as_view(), symbol.variadic { throw unsupported_reason(item.span, CheckReason.UnsupportedForeignCall) }
            let fsrc = source_file(context.sources, declaration.module_index)
            let fdecl = node(fsrc.syntax, context.declarations[declaration.module_index].function_headers[declaration.index].declaration)
            var fi = 0u32
            let fc = fdecl.children.end - fdecl.children.begin
            while fi < fc {
                let fattr = node(fsrc.syntax, child(fsrc.syntax, fdecl, fi))
                if !fattr.kind.is(NodeKind.Attribute) { break }
                let fid = node(fsrc.syntax, child(fsrc.syntax, fattr, 0u32))
                let fsp = try name(fsrc.bytes.as_slice(), fsrc.syntax, fid)
                if fsp.as_slice() == b"target_feature" {
                    throw CheckError(CheckPhase.Type, item.span, "expected unsafe fn without target_feature, found unsafe fn")
                }
                fi += 1u32
            }
            if signature.track_caller || signature.is_c_import() ||
                signature.defaults.is_present() { throw unsupported_reason(item.span, CheckReason.UnsupportedCallableValue) }
            let effect_matches = match (signature.error, expected.error) {
                (none, none) => true,
                (present(actual), present(error)) => actual.is(context.types.store.copy_value_type(error)),
                _ => false
            }
            if !effect_matches || !signature.result.is(expected.result) ||
                signature.parameters.len() != expected.parameters.len() {
                throw CheckError(CheckPhase.Type, item.span, "function item does not match the callable contract")
            }
            for position in 0usize..expected.parameters.len() {
                if !signature.parameters[position].is(expected.parameters[position]) {
                    throw CheckError(CheckPhase.Type, item.span, "function item does not match the callable contract")
                }
            }
            binding = present(Binding.FunctionAddress(target))
            present(ValueType.Callable(contract))
        } else if !body.required_constant, let present(ValueType.Store(tid)) = expected_value,
            let present(pt) = context.types.store.thin_pointer_parts(tid),
            let PointerAccess.Read = pt.access, pt.is_scalar_pointee(Scalar.U8),
            context.declarations[scope].names.contains_key(identifier) {
            let declaration = try function_target(context, scope, identifier, item.span)
            let present(index) = context.declarations[declaration.module_index].definition_ids[declaration.index] else {
                throw unsupported_reason(item.span, CheckReason.UnsupportedFunctionValue)
            }
            let target = FunctionId(declaration.module_index, index)
            binding = present(Binding.FunctionAddress(target))
            expected_value
        } else if body.required_constant && context.declarations[scope].names.contains_key(identifier) {
            throw unsupported_constant_expression(item.span)
        } else if context.declarations[scope].names.contains_key(identifier) {
            if let success(declaration) = capture function_target(context, scope, identifier, item.span),
                let present(index) = context.declarations[declaration.module_index].definition_ids[declaration.index],
                !context.declarations[declaration.module_index].functions[index].format_parameters.is_empty() {
                throw CheckError(CheckPhase.Type, item.span, "a function with a 'format' parameter cannot be used as a value")
            }
            throw unsupported_reason(item.span, CheckReason.UnsupportedFunctionValue)
        } else if let present(nominal) = context.declarations[scope].type_names.get(identifier),
            let NominalType.Product(product) = *nominal,
            context.declarations[product.module_index].products[product.index].parameters.is_empty(),
            context.declarations[product.module_index].products[product.index].regions.is_empty(),
            context.layouts[product.module_index][product.index].fields.is_empty() {
            binding = present(Binding.Construct(product))
            present(ValueType.Product(product))
        } else {
            throw CheckError(CheckPhase.Name, item.span, "unresolved value", CheckReason.UnresolvedValue)
        }
    }
    finish_expression(mut body, id, scalar, binding, byte_view)
}

// A local closure has a distinct identity even when its signature is identical to
// another closure's. Borrowed places remain in the enclosing frame. A take
// capture gets its own slot, initialized when the closure is constructed.
fn closure_expression<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    id: NodeId, reachable: bool, expected: ValueType?): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let owner = context.owner.module_index
    if let present(env) = context.declarations[owner].closure_envs.get((context.owner.index, id.index)),
        let present(captures) = context.declarations[owner].closure_fn_captures.get(env.1.index) {
        for ci in 0usize..captures.1.len() {
            let captured = read captures.1[ci]
            let present(found) = context.resolve(body, captured.name) else { continue }
            let (parameter, source) = match found.binding {
                Binding.Parameter(index) => (true, index),
                Binding.Local(index) => (false, index),
                _ => { continue }
            }
            let owned = context.owns_value(found.scalar)
            let taking = if item.children.end > item.children.begin {
                let modifier = node(parsed, child(parsed, item, 0u32))
                modifier.kind.is(NodeKind.Modifier) &&
                    read bytes[modifier.span.begin as usize..modifier.span.end as usize] == b"take"
            } else { false }
            if taking && owned { let _ = body.taken_places.insert((parameter, source)) }
            body.captures.push(super.super.ClosureCapture(id, parameter, source, ci, taking && owned))
        }
        return finish_expression(mut body, id, present(ValueType.Product(env.0)), present(Binding.ClosureConstruct(env.0)), false)
    }
    let count = item.children.end - item.children.begin
    if count < 2u32 { throw unsupported_reason(item.span, CheckReason.UnsupportedClosure) }
    var is_async = false
    var taking = false
    var offset = 0u32
    while offset < count {
        let mod_node = node(parsed, child(parsed, item, offset))
        if !mod_node.kind.is(NodeKind.Modifier) { break }
        let mod_sp = read bytes[mod_node.span.begin as usize..mod_node.span.end as usize]
        if mod_sp == b"take" { taking = true }
        else if mod_sp == b"async" { is_async = true }
        else { throw unsupported_reason(item.span, CheckReason.UnsupportedClosure) }
        offset += 1u32
    }
    if offset >= count { throw unsupported_reason(item.span, CheckReason.UnsupportedClosure) }
    let next_child = node(parsed, child(parsed, item, offset))
    let has_params = next_child.kind.is(NodeKind.Parameters)
    let root = child(parsed, item, count - 1u32)
    if !node(parsed, root).kind.is(NodeKind.Block) { throw unsupported_reason(item.span, CheckReason.UnsupportedClosure) }
    if has_params {
        if count > offset + 3u32 { throw unsupported_reason(item.span, CheckReason.UnsupportedClosure) }
    } else if !is_async || count != offset + 1u32 {
        throw unsupported_reason(item.span, CheckReason.UnsupportedClosure)
    }
    let arity = if has_params { next_child.children.end - next_child.children.begin } else { 0u32 }
    let contract = if let present(ValueType.Callable(index)) = expected { present(index) } else { none }
    let store_callable = if let present(ValueType.Store(tid)) = expected, context.types.store.is_callable(tid) {
        present(tid)
    } else { none }
    if !is_async {
        if let present(index) = contract, context.declarations[0usize].callables[index].c_abi {
            throw CheckError(CheckPhase.Type, item.span, "closure is not compatible with a foreign function pointer")
        }
        if let present(index) = contract, context.declarations[0usize].callables[index].parameters.len() != arity as usize {
            throw CheckError(CheckPhase.Type, next_child.span, "closure or function is not compatible with the function pointer")
        }
        if let present(ctid) = store_callable, context.types.store.callable(ctid).parameters.len() != arity as usize {
            throw CheckError(CheckPhase.Type, next_child.span, "closure or function is not compatible with the function pointer")
        }
    }
    let mark = body.shadows.len()
    let boundary = body.local_count
    for pos in 0u32..arity {
        let param_id = child(parsed, next_child, pos)
        let param = node(parsed, param_id)
        let pattern = node(parsed, child(parsed, param, 0u32))
        if !pattern.kind.is(NodeKind.Name) { throw unsupported_reason(pattern.span, CheckReason.UnsupportedClosureParameter) }
        let ty = if param.children.end - param.children.begin == 2u32 {
            let syntax = node(parsed, child(parsed, param, 1u32))
            let sub_data: DataType? = if syntax.kind.is(NodeKind.TypeName) && syntax.children.end - syntax.children.begin == 1u32,
                let present(subs) = context.declarations[owner].member_substitutions.get(context.owner.index),
                let success(sp) = capture name(bytes, parsed, node(parsed, child(parsed, syntax, 0u32))),
                let present(ident) = subs.get(sp) {
                present(DataType.Store(ident.id()))
            } else { none }
            let base_data = if let present(sd) = sub_data { sd } else {
                try signature_type(context.types.store, context.sources, context.declarations, context.layouts, context.mounts,
                    context.libraries, owner, syntax, true, false, false, true)
            }
            let data = if let present(op) = param.operation {
                let osp = parsed.tokens[op as usize].span
                let mode_b = read bytes[osp.begin as usize..osp.end as usize]
                let access_opt: PointerAccess? = if mode_b == b"mut" { present(PointerAccess.Mut) }
                    else if mode_b == b"read" { present(PointerAccess.Read) } else { none }
                if let present(acc) = access_opt {
                    if let present(sc) = base_data.scalar() { context.types.store.place(Pointee.Scalar(sc), acc) }
                    else if let present(p) = context.types.store.product_of(base_data) { context.types.store.place(Pointee.Product(p), acc) }
                    else if let present(e) = context.types.store.enumeration_of(base_data) { context.types.store.place(Pointee.Enumeration(e), acc) }
                    else if let present(a) = context.types.store.array_of(base_data) { context.types.store.place(Pointee.Array(a), acc) }
                    else { base_data }
                } else { base_data }
            } else { base_data }
            if let present(index) = contract, !context.declarations[0usize].callables[index].parameters[pos as usize].is(data) {
                throw CheckError(CheckPhase.Type, param.span, "closure or function is not compatible with the function pointer")
            }
            ValueType.from_data(context.types.store, data)
        } else if let present(index) = contract {
            ValueType.from_data(context.types.store, context.declarations[0usize].callables[index].parameters[pos as usize])
        } else if let present(ctid) = store_callable {
            store_value_type(context, context.types.store.callable(ctid).parameters[pos as usize].ty)
        } else { body.integers.fresh() }
        let slot = body.local_count
        body.local_count += 1usize
        let mutable = if let present(op) = param.operation {
            let span = parsed.tokens[op as usize].span
            read bytes[span.begin as usize..span.end as usize] == b"mut"
        } else { false }
        body.bind_local(try name(bytes, parsed, pattern), super.super.Local(present(ty), Binding.Local(slot), mutable))
        body.record(param_id, Fact(present(ty), present(Binding.Local(slot)), none))
    }
    let annotation = if has_params && count == offset + 3u32 {
        var syntax = node(parsed, child(parsed, item, offset + 1u32))
        if syntax.kind.is(NodeKind.TypeBorrow) && syntax.children.end - syntax.children.begin == 1u32 {
            let inner = node(parsed, child(parsed, syntax, 0u32))
            if let success(_) = capture scalar_type(bytes, inner) { syntax = inner }
        }
        let data = try signature_type(context.types.store, context.sources, context.declarations, context.layouts, context.mounts,
            context.libraries, owner, syntax, true, true, false, true)
        present(ValueType.from_result(context.types.store, data))
    } else if !is_async, let present(index) = contract {
        present(ValueType.from_data(context.types.store, context.declarations[0usize].callables[index].result))
    } else if !is_async, let present(ctid) = store_callable {
        present(store_value_type(context, context.types.store.callable(ctid).result))
    } else { none }
    let enclosing_closure = body.checking_closure
    let enclosing_async = body.asynchronous
    body.checking_closure = true
    if is_async { body.asynchronous = true }
    let result = try expression(context, mut body, root, reachable, false, false, annotation)
    body.checking_closure = enclosing_closure
    body.asynchronous = enclosing_async
    if let present(ty) = annotation { try require_value_type(context, mut body, result, ty, node(parsed, root).span) }
    body.restore_scope(mark)

    var pending = List<(NodeId, bool)>()
    pending.push((root, false))
    var writes = false
    var captures = false
    var captured_borrows_local = false
    var last: usize? = none
    var slots = Map<(bool, usize), usize>()
    while let present((part_id, write)) = pending.pop() {
        let part = node(parsed, part_id)
        if part.kind.is(NodeKind.Closure) { continue }
        if part.kind.is(NodeKind.Name) || part.kind.is(NodeKind.Field) {
            var base = part_id
            while node(parsed, base).kind.is(NodeKind.Field) {
                base = child(parsed, node(parsed, base), 0u32)
            }
            if !node(parsed, base).kind.is(NodeKind.Name) {
                pending.push((base, false))
                continue
            }
            let present(fact) = super.super.checked_fact(body, base) else { continue }
            let present(binding) = fact.binding else { continue }
            let moved = if let Binding.TakeOwned(_, _) | Binding.TakeLocal(_) = binding { true }
                else if let present(field) = super.super.checked_fact(body, part_id),
                    let present(Binding.TakeProductField(_, _, _, _)) = field.binding { true }
                else { false }
            let source = match binding {
                Binding.TakeOwned(parameter, index) => super.loans.PlaceRoot(parameter, index),
                Binding.Local(index) | Binding.TakeLocal(index) => super.loans.PlaceRoot(false, index),
                Binding.Parameter(index) => super.loans.PlaceRoot(true, index),
                _ => { continue }
            }
            if !source.parameter && source.index >= boundary { continue }
            captures = true
            writes = writes || write
            if (!source.parameter && body.safe_view_locals.contains(source.index)) || (match fact.scalar {
                present(ValueType.ReadProduct(_) | ValueType.ScalarView(_, _) | ValueType.TrackedSlice(_, _) | ValueType.MutableBytes(_) | ValueType.RegionProduct(_, _)) => true,
                present(ValueType.Text(SliceBacking.Parameter(_) | SliceBacking.Temporary(_) | SliceBacking.Anonymous)) => true,
                present(ValueType.Store(stid)) => context.types.store.is_view(stid),
                _ => false
            }) {
                captured_borrows_local = true
            }
            if taking {
                let key = (source.parameter, source.index)
                let slot = if let present(slot) = slots.get(key) { *slot } else {
                    let slot = body.local_count
                    body.local_count += 1usize
                    let owned = value_is_owned(context, fact.scalar)
                    if owned { let _ = body.taken_places.insert((source.parameter, source.index)) }
                    body.captures.push(super.super.ClosureCapture(id, source.parameter, source.index, slot, owned))
                    let _ = slots.insert((source.parameter, source.index), slot + 0usize)
                    slot
                }
                if let present(field) = super.super.checked_fact(body, part_id),
                    let present(Binding.TakeProductField(_, _, member, split)) = field.binding {
                    body.record(base, Fact(fact.scalar, present(Binding.Local(slot)), none))
                    body.record(part_id, Fact(field.scalar, present(Binding.TakeProductField(false, slot, member, split)), none))
                } else {
                    let captured_binding = if moved { Binding.TakeOwned(false, slot) } else { Binding.Local(slot) }
                    body.record(base, Fact(fact.scalar, present(captured_binding), none))
                }
            } else {
                if moved {
                    throw CheckError(CheckPhase.Ownership, part.span, "moving a captured place requires a take closure")
                }
                if !source.parameter {
                    if let present(previous) = last, previous >= source.index {} else { last = present(source.index) }
                }
            }
            continue
        }
        let mutable = if part.kind.is(NodeKind.Unary) {
            let op = try operator_span(parsed, part)
            read bytes[op.begin as usize..op.end as usize] == b"mut"
        } else { false }
        var pos = part.children.end
        while pos > part.children.begin {
            pos -= 1u32
            let child_id = parsed.children[pos as usize]
            let through_view = if part.kind.is(NodeKind.Unary) && write,
                let present(fact) = super.super.checked_fact(body, part_id),
                let present(Binding.MutableAlias(_)) = fact.binding { true } else { false }
            let mutating = (part.kind.is(NodeKind.Assign) && pos == part.children.begin) ||
                mutable || through_view || (part.kind.is(NodeKind.Group) && write)
            pending.push((child_id, mutating))
        }
    }
    let borrows_outer = (captures && !taking) || captured_borrows_local
    if !is_async && !captures {
        for index in 0usize..context.declarations[0usize].callables.len() {
            if let present(wanted) = contract, wanted != index { continue }
            let signature = read context.declarations[0usize].callables[index]
            if signature.c_abi || signature.unsafe_call || signature.error.is_present() || signature.outcome.is_present() ||
                signature.parameters.len() != arity as usize { continue }
            let present(actual) = result else { continue }
            // A product or enumeration result is matched only against the expected contract.
            let result_data = if let present(scalar) = value_scalar(context, mut body, actual) {
                if !signature.result.is_scalar(scalar) { continue }
                DataType.from_scalar(scalar)
            } else if contract.is_present() && signature.result.scalar().is_none() &&
                store_unify(context, mut body, actual, ValueType.from_data(context.types.store, signature.result)) {
                signature.result
            } else { continue }
            var matches = true
            for pos in 0u32..arity {
                let input = super.super.checked_fact(body, child(parsed, next_child, pos)).or_panic().scalar.or_panic()
                let sig_param = signature.parameters[pos as usize]
                let param_ok = if let present(sc) = value_scalar(context, mut body, input) {
                    sig_param.is_scalar(sc) ||
                        (if let present((psc, _)) = context.types.store.scalar_place(sig_param) { psc.is(sc) } else { false })
                } else {
                    store_unify(context, mut body, input, ValueType.from_data(context.types.store, sig_param))
                }
                if !param_ok { matches = false; break }
            }
            if !matches { continue }
            let present(target) = context.declarations[owner].closure_bodies.get((context.owner.index, id.index)) else {
                body.closure_demand = present(super.super.ClosureDemand(id, root, result_data, present(index),
                    List<super.super.ClosureCaptureSpec>(), List<List<u8>>(), List<DataType>(), false, false))
                throw unsupported_reason(item.span, CheckReason.UnsupportedClosure)
            }
            return finish_expression(mut body, id, present(ValueType.Callable(index)), present(Binding.FunctionAddress(*target)), false)
        }
    }
    finish_expression(mut body, id, present(ValueType.Closure(id)), present(Binding.Closure(writes, borrows_outer, last)), false)
}
