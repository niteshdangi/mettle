import alloc.hash_map.{ Map }
import alloc.vec.{ List }
import nylon_foundation.{ Span }
import nylon_syntax.{ NodeKind, SyntaxNode }
import nylon_types.{ DataType, EffectPayload, EnumId, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement }
import super.super.super.checking.patterns.arm_bindings.{ enum_type }
import super.super.super.interface_solving.interfaces
import super.super.super.interface_solving.interface_conformance.registration.{ interface_application }
import super.super.super.interface_solving.interface_signatures.typed_interface_signature
import super.super.super.{ CheckError, CheckPhase, CheckReason, Context, InherentOwner, NominalType, GenericMoves, GenericPayload, GenericSignature, GenericType, ValueType, child, name, node, primitive_scalar, ProductDemand, source_file }
import super.super.super.syntax_access.unsupported_reason
import super.super.super.types.nominal_types.{ annotation_nominal, product_pointee, receiver_borrow_payload, signature_type }
import super.super.super.declaration.declaration_syntax.{ enumeration, generic_parameter, parameter_annotation }
import super.super.super.resolution.name_lookup.{ inherent_instance_target, inherent_method_declaration, module_path_target, visible_nominal }
import super.super.obligations.{ require_abstract_interface }
import super.super.materialization.extension_members.{ has_generic_extension_member }
import super.super.super.checking.body_checking.{ expression }
import super.super.super.checking.store_support.{ scalar_to_store }
import super.bare_calls.{ check_bare_call }
import super.body_helpers.{ check_typed_plain_target, generic_type_argument, require_call_safety, require_generic_type }
import super.generic_values.{ check_generic_value }
import super.signatures.{ gt_any_product, gt_enum, gt_is_bytes, gt_is_never, gt_optional, gt_product, gt_read_product, gt_scalar }

pub parent fn check_generic_projection<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode,
    application: SyntaxNode, capturing: Span?): GenericType throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let base = node(parsed, child(parsed, application, 0u32))
    if base.kind.is(NodeKind.Name) {
        let spelling = try name(bytes, parsed, base)
        if moved.find_local(spelling.as_slice()).is_none() && !parameters.contains_key(spelling),
            let present(slot) = try generic_parameter(bytes, parsed, base, signature.names) {
            let annotation = node(parsed, child(parsed, application, 1u32))
            var positional = List<usize>()
            var concrete_positional = Map<usize, Pointee>()
            var supplied_generics = List<GenericType>()
            let contract = if annotation.kind.is(NodeKind.TypeApply) {
                let head = node(parsed, child(parsed, annotation, 0u32))
                let present(NominalType.Interface(bound_id)) = try annotation_nominal(context.sources, context.declarations,
                    context.mounts, context.libraries, context.owner.module_index, head) else {
                    throw CheckError(CheckPhase.Type, head.span, "expected an interface bound")
                }
                let arguments_node = node(parsed, child(parsed, annotation, 1u32))
                for offset in arguments_node.children.begin..arguments_node.children.end {
                    let raw = node(parsed, parsed.children[offset as usize])
                    if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                    let arg = try generic_type_argument(parsed, parsed.children[offset as usize])
                    let arg_index = supplied_generics.len()
                    if let present(arg_slot) = try generic_parameter(bytes, parsed, arg, signature.names) {
                        let pos_slot = arg_slot
                        let sup_slot = arg_slot
                        positional.push(pos_slot)
                        supplied_generics.push(GenericType.Store(context.types.store.find_generic_param(sup_slot).or_panic()))
                    } else {
                        let pt = try product_pointee(context.sources, context.declarations, context.mounts,
                            context.libraries, context.owner.module_index, none, arg)
                        let pt_copy = pt
                        positional.push(slot + 0usize)
                        let _ = concrete_positional.insert(arg_index, pt_copy)
                        let pt_val = match pt {
                            Pointee.Scalar(sc) => GenericType.Store(scalar_to_store(sc)),
                            Pointee.Product(p) => GenericType.Store(context.types.store.product_data(p).id()),
                            Pointee.Enumeration(e) => GenericType.Store(context.types.store.enumeration_data(e).id()),
                            _ => { throw unsupported_reason(arg.span, CheckReason.UnsupportedGenericArgument) }
                        }
                        supplied_generics.push(pt_val)
                    }
                }
                bound_id
            } else {
                let (bound_id, supplied) = try interface_application(context.sources, context.declarations, context.mounts,
                    context.libraries, context.owner.module_index, annotation)
                for s in 0usize..supplied.len() {
                    let k = s + 0usize
                    let v = supplied[s]
                    let v_match = supplied[s]
                    positional.push(slot + 0usize)
                    let _ = concrete_positional.insert(k, v)
                    supplied_generics.push(match v_match {
                        Pointee.Scalar(sc) => GenericType.Store(scalar_to_store(sc)),
                        Pointee.Product(p) => GenericType.Store(context.types.store.product_data(p).id()),
                        Pointee.Enumeration(e) => GenericType.Store(context.types.store.enumeration_data(e).id()),
                        _ => { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericArgument) }
                    })
                }
                bound_id
            }
            let regions = List<usize>()
            var equalities = Map<usize, Pointee>()
            try context.declarations[contract.module_index].interfaces.complete_bound_arguments(contract.index, slot + 0usize, mut positional, annotation.span)
            // A defaulted `Rhs = Self` parameter names the projected type parameter itself.
            for completed in supplied_generics.len()..positional.len() {
                let default_slot = positional[completed]
                supplied_generics.push(GenericType.Store(context.types.store.find_generic_param(default_slot).or_panic()))
            }
            try require_abstract_interface(signature.bounds[slot],
                super.super.super.InterfaceRequirement(slot + 0usize, contract, take positional, take concrete_positional,
                    take equalities, Map<usize, super.super.super.RegionalEquality>(), Map<usize, usize>()), regions.as_slice(), annotation.span)
            let member = node(parsed, child(parsed, application, 2u32))
            let method = try name(bytes, parsed, member)
            let table = read context.declarations[contract.module_index].interfaces
            let declaration = if let present(methods) = table.typed_methods(contract.index),
                let present(id) = methods.get(method) {
                *id
            } else if let present(abstract) = table.abstract_methods(contract.index).get(method) {
                abstract.declaration
            } else {
                throw CheckError(CheckPhase.Type, member.span, "method is not declared by this interface")
            }
            let source = source_file(context.sources, contract.module_index)
            let shape = try interfaces.method_shape(source.bytes.as_slice(), source.syntax, node(source.syntax, declaration))
            let has_receiver = match shape.receiver_mode {
                interfaces.Receiver.Static => false,
                interfaces.Receiver.Read | interfaces.Receiver.Mut | interfaces.Receiver.Take => true
            }
            let take_receiver = match shape.receiver_mode {
                interfaces.Receiver.Take => true,
                _ => false
            }
            try require_call_safety(shape.unsafe_call, moved.unsafe_context, member.span)
            if shape.type_binder.is_present() { throw unsupported_reason(member.span, CheckReason.UnsupportedGenericMethod) }
            if shape.error.is_present() && capturing.is_none() {
                throw CheckError(CheckPhase.Effects, item.span, "throwing call requires try or capture")
            }
            if let present(at) = capturing, shape.error.is_none() {
                throw CheckError(CheckPhase.Effects, at, "try/capture requires a typed throwing expression")
            }
            let arguments = node(parsed, child(parsed, item, 1u32))
            let arg_offset = if has_receiver { 1usize } else { 0usize }
            if (arguments.children.end - arguments.children.begin) as usize != shape.parameters.len() + arg_offset {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            if has_receiver {
                let recv_op = child(parsed, arguments, 0u32)
                let recv_actual = try check_generic_value(context, signature, parameters, mut moved, recv_op, false, take_receiver)
                let expected_recv = match shape.receiver_mode {
                    interfaces.Receiver.Read => if let GenericType.Store(rtid) = recv_actual, let present(s) = context.types.store.read_generic_param_slot(rtid), s == slot { GenericType.Store(context.types.store.find_read_generic_param(slot).or_panic()) }
                        else if let GenericType.Store(rtid) = recv_actual, let present(s) = context.types.store.mut_generic_param_slot(rtid), s == slot { GenericType.Store(context.types.store.find_mut_generic_param(slot).or_panic()) }
                        else { GenericType.Store(context.types.store.find_generic_param(slot).or_panic()) },
                    interfaces.Receiver.Mut => if let GenericType.Store(rtid) = recv_actual, let present(s) = context.types.store.mut_generic_param_slot(rtid), s == slot { GenericType.Store(context.types.store.find_mut_generic_param(slot).or_panic()) }
                        else { GenericType.Store(context.types.store.find_generic_param(slot).or_panic()) },
                    _ => GenericType.Store(context.types.store.find_generic_param(slot).or_panic())
                }
                try require_generic_type(context.types.store, recv_actual, expected_recv, node(parsed, recv_op).span)
            }
            for position in 0usize..shape.parameters.len() {
                let formal = node(source.syntax, shape.parameters[position])
                let formal_ann = node(source.syntax, child(source.syntax, formal, parameter_annotation(source.syntax, formal)))
                let (is_mut_param, is_read_param, taking_param) = if let present(op) = formal.operation {
                    let op_span = source.syntax.tokens[op as usize].span
                    let op_b = read source.bytes[op_span.begin as usize..op_span.end as usize]
                    (op_b == b"mut", op_b == b"read", op_b == b"take")
                } else { (false, false, false) }
                let self_formal = read source.bytes[formal_ann.span.begin as usize..formal_ann.span.end as usize] == b"Self"
                let required = if self_formal {
                    GenericType.Store(context.types.store.find_generic_param(slot).or_panic())
                } else if formal_ann.kind.is(NodeKind.TypeName) && formal_ann.children.end - formal_ann.children.begin == 1u32,
                    let present(param_slot) = table.parameter_slot(contract.index, try name(source.bytes.as_slice(), source.syntax, formal_ann)),
                    param_slot < supplied_generics.len() {
                    if let GenericType.Store(tid) = supplied_generics[param_slot],
                        let present(slot) = context.types.store.generic_param_slot(tid) {
                        if is_read_param { GenericType.Store(context.types.store.find_read_generic_param(slot).or_panic()) }
                        else if is_mut_param { GenericType.Store(context.types.store.find_mut_generic_param(slot).or_panic()) }
                        else { supplied_generics[param_slot] }
                    } else { supplied_generics[param_slot] }
                } else if formal_ann.kind.is(NodeKind.TypeName),
                    let present(sc) = primitive_scalar(read source.bytes[formal_ann.span.begin as usize..formal_ann.span.end as usize]) {
                    GenericType.Store(scalar_to_store(sc))
                } else {
                    match try product_pointee(context.sources, context.declarations, context.package_mounts[context.sources[contract.module_index].package_index],
                        context.libraries, contract.module_index, none, formal_ann) {
                        Pointee.Scalar(sc) => GenericType.Store(scalar_to_store(sc)),
                        Pointee.Product(pid) => {
                            if is_mut_param { GenericType.Store(context.types.store.place(Pointee.Product(pid), PointerAccess.Mut).id()) }
                            else if is_read_param { GenericType.Store(context.types.store.place(Pointee.Product(pid), PointerAccess.Read).id()) }
                            else { GenericType.Store(context.types.store.product_data(pid).id()) }
                        },
                        Pointee.Enumeration(eid) => GenericType.Store(context.types.store.enumeration_data(eid).id()),
                        _ => { throw unsupported_reason(formal_ann.span, CheckReason.UnsupportedGenericArgument) }
                    }
                }
                let operand = child(parsed, arguments, (position + arg_offset) as u32)
                let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, taking_param,
                    if let present(scalar) = gt_scalar(required) { present(scalar) } else { none })
                // A `read other: Self` (or `mut`) parameter also takes the projected parameter's own view.
                let accepted = if self_formal && is_read_param, let GenericType.Store(atid) = actual,
                    let present(view_slot) = context.types.store.read_generic_param_slot(atid), view_slot == slot {
                    actual
                } else if self_formal && is_mut_param, let GenericType.Store(atid) = actual,
                    let present(view_slot) = context.types.store.mut_generic_param_slot(atid), view_slot == slot {
                    actual
                } else { required }
                try require_generic_type(context.types.store, actual, accepted, node(parsed, operand).span)
            }
            let result = node(source.syntax, shape.result)
            let ok_type = if read source.bytes[result.span.begin as usize..result.span.end as usize] == b"Self" {
                GenericType.Store(context.types.store.find_generic_param(slot).or_panic())
            } else if result.kind.is(NodeKind.TypeName) && result.children.end - result.children.begin == 1u32,
                let present(param_slot) = table.parameter_slot(contract.index, try name(source.bytes.as_slice(), source.syntax, result)),
                param_slot < supplied_generics.len() {
                supplied_generics[param_slot]
            } else if result.kind.is(NodeKind.TypeName),
                let present(sc) = primitive_scalar(read source.bytes[result.span.begin as usize..result.span.end as usize]) {
                GenericType.Store(scalar_to_store(sc))
            } else if result.kind.is(NodeKind.TypeOptional),
                let success(dt) = capture signature_type(context.types.store, context.sources,
                    context.declarations, context.layouts, context.package_mounts[context.sources[contract.module_index].package_index],
                    context.libraries, contract.module_index, result, true, true, false, true) {
                GenericType.Store(dt.id())
            } else {
                match try product_pointee(context.sources, context.declarations, context.package_mounts[context.sources[contract.module_index].package_index],
                    context.libraries, contract.module_index, none, result) {
                    Pointee.Scalar(sc) => GenericType.Store(scalar_to_store(sc)),
                    Pointee.Product(id) => GenericType.Store(context.types.store.product_data(id).id()),
                    Pointee.Enumeration(id) => GenericType.Store(context.types.store.enumeration_data(id).id()),
                    _ => { throw unsupported_reason(result.span, CheckReason.UnsupportedGenericResult) }
                }
            }
            if let present(err_id) = shape.error {
                let err_node = node(source.syntax, err_id)
                let err_payload = match try product_pointee(context.sources, context.declarations, context.package_mounts[context.sources[contract.module_index].package_index],
                    context.libraries, contract.module_index, none, err_node) {
                    Pointee.Scalar(sc) => EffectPayload.Value(nylon_types.CopyPayload.Scalar(sc)),
                    Pointee.Product(id) => EffectPayload.Value(nylon_types.CopyPayload.Product(id)),
                    Pointee.Enumeration(id) => EffectPayload.Value(nylon_types.CopyPayload.Enumeration(id)),
                    _ => { throw unsupported_reason(err_node.span, CheckReason.UnsupportedGenericFailure) }
                }
                let ok_payload = if let GenericType.Store(otid) = ok_type, let present(ps) = context.types.store.generic_param_slot(otid) {
                    GenericPayload.Parameter(ps)
                } else if let present(sc) = gt_scalar(ok_type) {
                    GenericPayload.Concrete(EffectPayload.Value(nylon_types.CopyPayload.Scalar(sc)))
                } else if let present(pid) = gt_product(context.types.store, ok_type) {
                    GenericPayload.Concrete(EffectPayload.Value(nylon_types.CopyPayload.Product(pid)))
                } else if let present(eid) = gt_enum(context.types.store, ok_type) {
                    GenericPayload.Concrete(EffectPayload.Value(nylon_types.CopyPayload.Enumeration(eid)))
                } else {
                    throw unsupported_reason(result.span, CheckReason.UnsupportedGenericCapture)
                }
                return GenericType.CapturedOutcome(ok_payload, GenericPayload.Concrete(err_payload))
            }
            return ok_type
        }
    }
    let present((scope, identifier)) = try generic_nominal_scope(context, signature, parameters, moved, base) else {
        throw unsupported_reason(base.span, CheckReason.UnsupportedGenericProjection)
    }
    let spelling = try name(bytes, parsed, identifier)
    let receiver_type = match try visible_nominal(context, scope, spelling, base.span) {
        present(NominalType.Product(product)) => interfaces.Target.Product(product),
        present(NominalType.Enumeration(id)) => interfaces.Target.Enumeration(id),
        _ => {
            let present(scalar) = primitive_scalar(spelling.as_slice()) else { throw unsupported_reason(base.span, CheckReason.UnsupportedGenericProjection) }
            interfaces.Target.Scalar(scalar)
        }
    }
    let annotation = node(parsed, child(parsed, application, 1u32))
    let method = try name(bytes, parsed, node(parsed, child(parsed, application, 2u32)))
    let (bound, supplied) = try interface_application(context.sources, context.declarations, context.mounts,
        context.libraries, context.owner.module_index, annotation)
    let target = try context.declarations[bound.module_index].interfaces.select(bound.index, receiver_type,
        take supplied, method, application.span)
    let arguments = node(parsed, child(parsed, item, 1u32))
    let present(result) = try check_typed_plain_target(context, signature, parameters, mut moved, target, arguments, item.span) else {
        throw unsupported_reason(item.span, CheckReason.UnsupportedGenericMethod)
    }
    result
}

pub parent fn check_generic_variant<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves,
    id: nylon_types.EnumId, member: SyntaxNode, arguments: SyntaxNode): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let spelling = try name(context.source.bytes.as_slice(), parsed, member)
    let enumeration = read context.declarations[id.module_index].enumerations[id.index]
    let present(index) = enumeration.variant_indices.get(spelling) else {
        throw CheckError(CheckPhase.Name, member.span, "unknown enum variant")
    }
    let fields = read enumeration.variants[*index].types
    if arguments.children.end - arguments.children.begin != fields.len() as u32 {
        throw CheckError(CheckPhase.Type, arguments.span, "variant argument count does not match its payload")
    }
    for i in 0usize..fields.len() {
        let argument = child(parsed, arguments, i as u32)
        let at = node(parsed, argument).span
        let field = fields[i]
        let described = if let present(product) = context.types.store.product_of(field) { present(GenericType.Store(context.types.store.product_data(product).id())) }
            else { concrete_generic_type_data(context.types.store, field) }
        let present(required) = described else { throw unsupported_reason(at, CheckReason.UnsupportedGenericArgument) }
        let expected = if let present(scalar) = gt_scalar(required) { present(scalar) } else { none }
        let consuming = context.owns_value(present(ValueType.from_data(context.types.store, field)))
        let actual = try check_generic_value(context, signature, parameters, mut moved, argument, false, consuming, expected)
        if gt_is_never(actual) { return actual }
        try require_generic_type(context.types.store, actual, required, at)
    }
    GenericType.Store(context.types.store.enumeration_data(id).id())
}

pub parent fn generic_enum_owner<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, read moved: GenericMoves, base: SyntaxNode): nylon_types.EnumId? throws CheckError {
    let present((scope, identifier)) = try generic_nominal_scope(context, signature, parameters, moved, base) else { return none }
    try enum_type(context, scope, identifier)
}

fn generic_nominal_scope<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, read moved: GenericMoves, base: SyntaxNode): (usize, SyntaxNode)? throws CheckError {
    if (try generic_place_root(context, signature, parameters, moved, base)).is_present() { return none }
    if base.kind.is(NodeKind.Name) { return present((context.owner.module_index, base)) }
    if !base.kind.is(NodeKind.Field) { return none }
    let parsed = read context.source.syntax
    var parts = List<SyntaxNode>()
    let identifier = node(parsed, child(parsed, base, 1u32))
    var head = node(parsed, child(parsed, base, 0u32))
    while head.kind.is(NodeKind.Field) {
        parts.push(node(parsed, child(parsed, head, 1u32)))
        head = node(parsed, child(parsed, head, 0u32))
    }
    if !head.kind.is(NodeKind.Name) { return none }
    parts.push(head)
    parts.reverse()
    let success(scope) = capture module_path_target(context, parts.as_slice(), base.span) else { return none }
    present((scope, identifier))
}

pub parent fn generic_place_root<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, read moved: GenericMoves, base: SyntaxNode): usize? throws CheckError {
    let parsed = read context.source.syntax
    var item = base
    while item.kind.is(NodeKind.Field) || item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.Index) {
        item = node(parsed, child(parsed, item, 0u32))
    }
    if !item.kind.is(NodeKind.Name) { return none }
    let spelling = try name(context.source.bytes.as_slice(), parsed, item)
    if let present(index) = moved.find_local(spelling.as_slice()) { return present(signature.parameters.len() + index) }
    if let present(slot) = parameters.get(spelling) { return present(*slot) }
    none
}

pub parent fn check_generic_view_method<region r>(read context: Context<region r>, mut moved: GenericMoves,
    value: GenericType, root: usize, member: SyntaxNode): GenericType throws CheckError {
    let present(owner) = gt_any_product(context.types.store, value) else {
        throw unsupported_reason(member.span, CheckReason.UnsupportedGenericMethod)
    }
    let present(target) = try inherent_method_declaration(context, InherentOwner.Product(owner), member, true) else {
        let spelling = try name(context.source.bytes.as_slice(), context.source.syntax, member)
        if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
            context.libraries, owner, spelling, false) {
            moved.product_demand = present(ProductDemand.GenericMethod(owner, take spelling, member.span))
            throw unsupported_reason(member.span, CheckReason.GenericMethodDemand)
        }
        throw unsupported_reason(member.span, CheckReason.MissingOwnerMethod)
    }
    let declarations = read context.declarations[target.module_index]
    let present(index) = declarations.definition_ids[target.index] else { throw unsupported_reason(member.span, CheckReason.UnsupportedGenericMethod) }
    let function = read declarations.functions[index]
    try require_call_safety(function.unsafe_call, moved.unsafe_context, member.span)
    if function.parameters.len() != 1usize || function.error.is_present() ||
        (!function.parameters[0usize].is(context.types.store.place(Pointee.Product(owner), PointerAccess.Read)) &&
            !function.parameters[0usize].is(context.types.store.read_byte_product(owner))) { throw unsupported_reason(member.span, CheckReason.UnsupportedGenericMethod) }
    if let present(scalar) = function.result.scalar() { return GenericType.Store(scalar_to_store(scalar)) }
    let header = read declarations.function_headers[target.index]
    let source = source_file(context.sources, target.module_index)
    let result = node(source.syntax, header.result)
    if (try receiver_borrow_payload(source.bytes.as_slice(), source.syntax, result)).is_none() { throw unsupported_reason(member.span, CheckReason.UnsupportedGenericResult) }
    let origin = if let GenericType.BorrowedProduct(_, origin) = value { origin } else { moved.borrow_origin(root) }
    if let present((product, place_access)) = context.types.store.product_place(function.result), let PointerAccess.Read = place_access { GenericType.BorrowedProduct(product, origin) } else if let present(product) = context.types.store.read_byte_product_of(function.result) { GenericType.BorrowedProduct(product, origin) } else if let present(SliceBacking.Anonymous) = context.types.store.text_backing_of(function.result) { GenericType.BorrowedText(origin) } else if let present((SliceElement.Byte, SliceBacking.Anonymous)) = context.types.store.tracked_slice_of(function.result) { GenericType.BorrowedBytes(origin) } else { throw unsupported_reason(member.span, CheckReason.UnsupportedGenericResult) }
}

pub parent fn check_concrete_plain_method<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, root: usize?, receiver_value: GenericType,
    writable: bool, owner: ProductId,
    method: SyntaxNode, arguments: SyntaxNode): GenericType? throws CheckError {
    let span = method.span
    if let present(declaration) = try inherent_method_declaration(context, InherentOwner.Product(owner), method, true) {
        let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
        if let present(contract) = header.generics.as_view(), contract.implicit_read {
            let present(formal) = header.method_receiver else { throw unsupported_reason(span, CheckReason.MissingOwnerSignature) }
            if let interfaces.Receiver.Read = formal.access {
                return present(try check_bare_call(context, signature, parameters, mut moved, declaration, arguments, span,
                    false, root))
            }
        }
    }
    let present(target) = try inherent_instance_target(context, InherentOwner.Product(owner), method) else {
        let spelling = try name(context.source.bytes.as_slice(), context.source.syntax, method)
        if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
            context.libraries, owner, spelling, false) {
            moved.product_demand = present(ProductDemand.GenericMethod(owner, take spelling, span))
            throw unsupported_reason(span, CheckReason.GenericMethodDemand)
        }
        return none
    }
    let function = read context.declarations[target.module_index].functions[target.index]
    if function.parameters.is_empty() || context.types.store.is_receiver_borrow(function.result) || function.result_source.is_present() { return none }
    if let present((SliceElement.Byte, SliceBacking.Anonymous)) = context.types.store.tracked_slice_of(function.result) { return none }
    if let present(SliceBacking.Anonymous) = context.types.store.text_backing_of(function.result) { return none }
    if function.error.is_present() { throw CheckError(CheckPhase.Effects, span, "throwing call requires try or capture") }
    let input = function.parameters[0usize]
    let mutable = input.is(context.types.store.place(Pointee.Product(owner), PointerAccess.Mut))
    let exclusive_root = if mutable {
        if !writable {
            throw CheckError(CheckPhase.Ownership, span, "mutable method requires a mutable place")
        }
        let present(_) = gt_product(context.types.store, receiver_value) else {
            throw CheckError(CheckPhase.Ownership, span, "cannot borrow a readonly place as mutable")
        }
        let present(slot) = root else { throw unsupported_reason(span, CheckReason.UnsupportedGenericMethod) }
        try moved.require_exclusive_view(slot, span)
        slot
    } else {
        if !input.is(context.types.store.place(Pointee.Product(owner), PointerAccess.Read)) && !input.is(context.types.store.read_byte_product(owner)) { return none }
        moved.slots.len()
    }
    let output = if let present(product) = context.types.store.mut_product_place(function.result) {
        if !mutable { return none }
        let origin = moved.borrow_origin(exclusive_root)
        GenericType.BorrowedMutProduct(product, origin)
    } else {
        let present(value) = concrete_generic_type_data(context.types.store, function.result) else { return none }
        value
    }
    if arguments.children.end - arguments.children.begin + 1u32 != function.parameters.len() as u32 {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    try require_call_safety(function.unsafe_call, moved.unsafe_context, span)
    let parsed = read context.source.syntax
    for position in 1usize..function.parameters.len() {
        let argument = child(parsed, arguments, (position - 1usize) as u32)
        let at = node(parsed, argument).span
        let parameter = function.parameters[position]
        let present(required) = concrete_generic_type_data(context.types.store, parameter) else { throw unsupported_reason(at, CheckReason.UnsupportedGenericArgument) }
        let scalar = if let present(value) = gt_scalar(required) { present(value) } else { none }
        let consuming = context.owns_value(present(ValueType.from_data(context.types.store, parameter)))
        let actual = try check_generic_value(context, signature, parameters, mut moved, argument, false, consuming, scalar)
        if gt_is_never(actual) { return present(actual) }
        if gt_is_bytes(context.types.store, required), let GenericType.BorrowedBytes(origin) = actual,
            !mutable || !moved.origins[origin].contains(exclusive_root) { continue }
        if let present(SliceBacking.Anonymous) = context.types.store.text_backing_of(parameter), let GenericType.BorrowedText(origin) = actual,
            !mutable || !moved.origins[origin].contains(exclusive_root) { continue }
        if generic_read_product_matches(context.types.store, actual, required) {
            if mutable, let GenericType.BorrowedProduct(_, origin) = actual, moved.origins[origin].contains(exclusive_root) {
                throw CheckError(CheckPhase.Ownership, at, "read argument conflicts with the mutable receiver")
            }
            continue
        }
        if gt_is_bytes(context.types.store, required), let GenericType.ByteView(source, false) = actual {
            if moved.slots[source] || (mutable && source == exclusive_root) {
                throw CheckError(CheckPhase.Ownership, at, "readonly slice conflicts with a mutable receiver")
            }
            continue
        }
        try require_generic_type(context.types.store, actual, required, at)
    }
    present(output)
}

pub parent fn generic_optional_method<region r>(read context: Context<region r>, mut moved: GenericMoves, value: GenericType,
    read method: List<u8>, span: Span, root: usize?): GenericType? throws CheckError {
    if (if let GenericType.Store(vtid) = value { context.types.store.optional_generic_param_slot(vtid).is_present() } else { false }) ||
        (if let GenericType.DeferredResult(_) = value { true } else { false }) {
        if method.as_slice() == b"is_none" || method.as_slice() == b"is_present" {
            return present(GenericType.Store(scalar_to_store(Scalar.Bool)))
        }
        if method.as_slice() == b"`take`" || method.as_slice() == b"take" || method.as_slice() == b"take_value" {
            return present(value)
        }
        return none
    }
    let present(payload) = gt_optional(context.types.store, value) else { return none }
    if method.as_slice() == b"is_none" || method.as_slice() == b"is_present" {
        return present(GenericType.Store(scalar_to_store(Scalar.Bool)))
    }
    if method.as_slice() == b"`take`" || method.as_slice() == b"take" || method.as_slice() == b"take_value" {
        return present(value)
    }
    if method.as_slice() != b"or_panic" { return none }
    let concrete = context.types.store.copy_value_type(payload)
    if context.owns_value(present(ValueType.from_data(context.types.store, concrete))), let present(root) = root {
        try moved.require_exclusive_view(root, span)
        moved.slots[root] = true
    }
    concrete_generic_type_data(context.types.store, concrete)
}

pub parent fn concrete_generic_type_data(read store: nylon_types.TypeStore, value: DataType): GenericType? {
    if store.erased_of(value).is_present() || store.callable_of(value).is_present() || store.optional_cell_of(value).is_present() ||
        store.is_raw_byte_pointer(value) {
        return none
    }
    if let present((eb, _)) = store.exclusive_byte_descriptor_of(value) {
        return present(GenericType.Store(store.product_data(eb).id()))
    }
    if store.mutable_bytes_of(value).is_present() {
        return present(GenericType.Store(store.byte_slice_pointer(PointerAccess.Mut).id()))
    }
    if let present((rp, _)) = store.region_product_of(value) {
        return present(GenericType.Store(store.product_data(rp).id()))
    }
    if let present((id, PointerAccess.Read)) = store.enumeration_place(value) {
        return present(GenericType.Store(store.enumeration_data(id).id()))
    }
    if store.text_backing_of(value).is_present() {
        return present(GenericType.Store(store.find_text_data(SliceBacking.Static).or_panic().id()))
    }
    if let present((se, _)) = store.tracked_slice_of(value) {
        return match se {
            SliceElement.Byte => present(GenericType.Store(store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic().id())),
            _ => present(GenericType.Store(store.find_backing_view(SliceBacking.Anonymous, se).or_panic().id()))
        }
    }
    present(GenericType.Store(value.id()))
}

pub parent fn generic_read_product_matches(read store: nylon_types.TypeStore, actual: GenericType, required: GenericType): bool {
    let present(product) = gt_read_product(store, required) else { return false }
    let present(id) = gt_any_product(store, actual) else { return false }
    product.module_index == id.module_index && product.index == id.index
}

pub parent fn check_local_effect_method<region r>(read context: Context<region r>, mut moved: GenericMoves,
    index: usize, owner: ProductId, method: SyntaxNode, span: Span): GenericType throws CheckError {
    let inherent = try inherent_instance_target(context, InherentOwner.Product(owner), method)
    let (receiver_type, output, error) = if let present(target) = inherent {
        let function = read context.declarations[target.module_index].functions[target.index]
        try require_call_safety(function.unsafe_call, moved.unsafe_context, method.span)
        if function.parameters.len() != 1usize || function.result_source.is_present() { throw unsupported_reason(method.span, CheckReason.UnsupportedGenericMethod) }
        (function.parameters[0usize], function.result, function.error)
    } else {
        let spelling = try name(context.source.bytes.as_slice(), context.source.syntax, method)
        let module_index = owner.module_index
        let contract = try context.declarations[module_index].interfaces.typed_instance_contract(owner, spelling, method.span)
        let present((declaration, contract_index, instance)) = contract else { throw unsupported_reason(method.span, CheckReason.MissingOwnerMethod) }
        let source = source_file(context.sources, module_index)
        let shape = try interfaces.method_shape(source.bytes.as_slice(), source.syntax, node(source.syntax, declaration))
        let access = shape.receiver_mode
        if let interfaces.Receiver.Read | interfaces.Receiver.Mut = access {} else { throw unsupported_reason(method.span, CheckReason.UnsupportedGenericMethod) }
        try require_call_safety(shape.unsafe_call, moved.unsafe_context, method.span)
        let (inputs, output, error, source) = try typed_interface_signature(context.types.store, context.sources, context.declarations,
            context.layouts, context.package_mounts, context.libraries, module_index, present(interfaces.Target.Product(owner)),
            shape, present((interfaces.InterfaceId(module_index, contract_index), instance)))
        if inputs.len() != 1usize || source.is_present() { throw unsupported_reason(method.span, CheckReason.UnsupportedGenericMethod) }
        (inputs[0usize], output, error)
    }
    if context.types.store.is_receiver_borrow(output) { throw unsupported_reason(method.span, CheckReason.UnsupportedGenericResult) }
    if receiver_type.is(context.types.store.place(Pointee.Product(owner), PointerAccess.Mut)) {
        if !moved.locals[index].writable {
            throw CheckError(CheckPhase.Ownership, span, "mutable method requires a mutable place")
        }
        if gt_product(context.types.store, moved.locals[index].value).is_none() {
            throw CheckError(CheckPhase.Ownership, span, "cannot borrow a readonly place as mutable")
        }
        let root = moved.slots.len() - moved.locals.len() + index
        try moved.require_exclusive_view(root, span)
    } else if !receiver_type.is(context.types.store.place(Pointee.Product(owner), PointerAccess.Read)) && !receiver_type.is(context.types.store.read_byte_product(owner)) {
        throw unsupported_reason(method.span, CheckReason.UnsupportedGenericMethod)
    }
    let present(error) = error else {
        throw CheckError(CheckPhase.Effects, span, "try/capture requires a typed throwing expression")
    }
    if context.types.store.is_receiver_borrow(error) { throw unsupported_reason(method.span, CheckReason.UnsupportedGenericFailure) }
    let present(ok) = context.types.store.effect_payload(output) else { throw unsupported_reason(method.span, CheckReason.UnsupportedGenericCapture) }
    let present(err) = context.types.store.effect_payload(error) else { throw unsupported_reason(method.span, CheckReason.UnsupportedGenericCapture) }
    GenericType.CapturedOutcome(GenericPayload.Concrete(ok), GenericPayload.Concrete(err))
}
