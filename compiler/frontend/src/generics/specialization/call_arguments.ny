import alloc.hash_map.{ Set }
import alloc.vec.{ List }
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode }
import nylon_types.{ DataType, EnumId, Pointee, PointerAccess, ProductId, Scalar, SliceBacking }
import nylon_types.TypeIdentity
import super.super.super.declaration.declaration_syntax.scalar_array_annotation
import super.super.super.types.type_resolution.tuple_key_from_values
import super.super.super.{ Binding, Body, CheckError, CheckPhase, CheckReason, Context, GenericArgument, NominalType, ValueType, child, has_byte_tail, name, node, primitive_scalar, unsupported_reason }
import super.super.super.types.nominal_types.{ annotation_nominal, product_pointee }
import super.super.super.declaration.declaration_syntax.{ generic_parameter, thin_pointer_access }
import super.super.generic_bodies.body_helpers.{ generic_type_argument }
import super.super.super.resolution.name_lookup.{ function_target, module_target, same_type_identity, static_method_path }
import super.super.super.checking.body_checking.expression
import super.super.super.checking.store_support.{ generic_arg_erased, generic_arg_is_text, identity_to_generic_arg, scalar_to_store }
import super.typed_calls.{ specialize_typed_call }
import super.unit_results.{ projection_unit_result }

internal fn generic_call_argument<region r>(read context: Context<region r>, annotation: SyntaxNode): GenericArgument throws CheckError {
    let owner = context.owner.module_index
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    if !context.type_arguments.is_empty() {
        let scope = read context.declarations[owner]
        let origin = scope.parameter_owners[context.owner.index]
        if origin < scope.function_headers.len(),
            let present(signature) = scope.function_headers[origin].generics.as_view(),
            let present(index) = try generic_parameter(bytes, parsed, annotation, signature.names) {
            return context.type_arguments[index]
        }
        // `F.Assoc` or `F.(I).Assoc` over a generic parameter: the argument's associated type.
        if origin < scope.function_headers.len(),
            let present(signature) = scope.function_headers[origin].generics.as_view(),
            let present(projected) = projection_unit_result(context, owner, signature, context.type_arguments, annotation) {
            return GenericArgument.Store(projected.id())
        }
    }
    if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32,
        let present(subs) = context.declarations[owner].member_substitutions.get(context.owner.index) {
        let sp = try name(bytes, parsed, node(parsed, child(parsed, annotation, 0u32)))
        if let present(ident) = subs.get(sp) {
            let present(arg) = identity_to_generic_arg(context, *ident) else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericTypeArgument) }
            return arg
        }
    }
    if annotation.kind.is(NodeKind.TypeApply),
        context.declarations[owner].product_applications.get(annotation.span.begin).is_none() {
        let head = node(parsed, child(parsed, annotation, 0u32))
        if let success(present(nom)) = capture annotation_nominal(context.sources, context.declarations,
            context.mounts, context.libraries, owner, head) {
            let args_node = node(parsed, child(parsed, annotation, 1u32))
            var wanted = List<TypeIdentity>()
            var all_ok = true
            for ai in args_node.children.begin..args_node.children.end {
                let targ = node(parsed, parsed.children[ai as usize])
                if targ.kind.is(NodeKind.TypeRegionArgument) { continue }
                let inner = if targ.kind.is(NodeKind.TypeArgument) && targ.children.end - targ.children.begin == 1u32 {
                    node(parsed, child(parsed, targ, 0u32))
                } else { targ }
                var resolved_ti: TypeIdentity? = none
                if let success(arg) = capture generic_call_argument(context, inner) {
                    resolved_ti = arg.find_identity(context.types.store)
                }
                if let present(ti) = resolved_ti { wanted.push(ti) }
                else { all_ok = false; break }
            }
            if all_ok {
                match nom {
                    NominalType.Product(target) => {
                        let origin_params = read context.declarations[target.module_index].products[target.index].parameters
                        let orig_mounts = read context.package_mounts[context.sources[target.module_index].package_index]
                        if wanted.len() < origin_params.len() {
                            for pi in wanted.len()..origin_params.len() {
                                let present(def_node) = origin_params[pi].default_type else { all_ok = false; break }
                                if let success(pt) = capture product_pointee(context.sources, context.declarations, orig_mounts,
                                    context.libraries, target.module_index, none, def_node),
                                    let present(dti) = context.types.store.find_identity_named(pt) {
                                    wanted.push(dti)
                                } else { all_ok = false; break }
                            }
                        }
                        if all_ok && wanted.len() == origin_params.len() {
                            let candidates = read context.declarations[target.module_index].products
                            for ci in 0usize..candidates.len() {
                                if let present(app) = candidates[ci].application.as_view(),
                                    app.origin.is(target) && app.arguments.len() == wanted.len() {
                                    var eq = true
                                    for pi in 0usize..wanted.len() {
                                        if !same_type_identity(app.arguments[pi], wanted[pi]) { eq = false; break }
                                    }
                                    if eq { return GenericArgument.Store(context.types.store.product_data(ProductId(target.module_index, ci)).id()) }
                                }
                            }
                        }
                    },
                    NominalType.Enumeration(target) => {
                        let origin_params = read context.declarations[target.module_index].enumerations[target.index].parameters
                        let orig_mounts = read context.package_mounts[context.sources[target.module_index].package_index]
                        if wanted.len() < origin_params.len() {
                            for pi in wanted.len()..origin_params.len() {
                                let present(def_node) = origin_params[pi].default_type else { all_ok = false; break }
                                if let success(pt) = capture product_pointee(context.sources, context.declarations, orig_mounts,
                                    context.libraries, target.module_index, none, def_node),
                                    let present(dti) = context.types.store.find_identity_named(pt) {
                                    wanted.push(dti)
                                } else { all_ok = false; break }
                            }
                        }
                        if all_ok && wanted.len() == origin_params.len() {
                            let candidates = read context.declarations[target.module_index].enumerations
                            for ci in 0usize..candidates.len() {
                                if let present(app) = candidates[ci].application.as_view(),
                                    app.origin.is(target) && app.arguments.len() == wanted.len() {
                                    var eq = true
                                    for pi in 0usize..wanted.len() {
                                        if !same_type_identity(app.arguments[pi], wanted[pi]) { eq = false; break }
                                    }
                                    if eq { return GenericArgument.Store(context.types.store.enumeration_data(EnumId(target.module_index, ci)).id()) }
                                }
                            }
                        }
                    },
                    _ => {}
                }
            }
        }
        if context.declarations[owner].member_substitutions.contains_key(context.owner.index) || !context.type_arguments.is_empty() {
            throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericApplication)
        }
    }
    if annotation.kind.is(NodeKind.TypePointer) {
        if !context.declarations[owner].member_substitutions.contains_key(context.owner.index),
            context.type_arguments.is_empty(),
            let present(tid) = context.declarations[owner].typed_annotations.get(annotation.span.begin) {
            return GenericArgument.Store(*tid)
        }
        let acc = try thin_pointer_access(bytes, parsed, annotation)
        let inner = node(parsed, child(parsed, annotation, 0u32))
        if let success(GenericArgument.Store(inner_tid)) = capture generic_call_argument(context, inner) {
            let inner_pt = context.types.store.identity_pointee(TypeIdentity.Store(inner_tid)).or(Pointee.Store(inner_tid))
            if let present(found) = context.types.store.find_thin_pointer(nylon_types.ThinPointer(acc, inner_pt)) {
                return GenericArgument.Store(found)
            }
            if let present(found) = context.types.store.find_thin_pointer(nylon_types.ThinPointer(acc, Pointee.Store(inner_tid))) {
                return GenericArgument.Store(found)
            }
        }
        let pt = try product_pointee(context.sources, context.declarations, context.mounts, context.libraries, owner, none, inner)
        let present(found) = context.types.store.find_thin_pointer(nylon_types.ThinPointer(acc, pt)) else {
            throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericPointerArgument)
        }
        return GenericArgument.Store(found)
    }
    if annotation.kind.is(NodeKind.TypeArray) {
        if let success(arr) = capture scalar_array_annotation(bytes, parsed, annotation),
            let present(DataType.Store(aid)) = context.types.store.find_array_data(arr) {
            return GenericArgument.Store(aid)
        }
        if let present(tid) = context.declarations[owner].typed_annotations.get(annotation.span.begin) {
            return GenericArgument.Store(*tid)
        }
    }
    if annotation.kind.is(NodeKind.TypeSlice) && annotation.children.end - annotation.children.begin == 1u32 {
        let element = node(parsed, child(parsed, annotation, 0u32))
        let pointee = try product_pointee(context.sources, context.declarations, context.mounts, context.libraries, owner, none, element)
        if let Pointee.Product(id) = pointee, has_byte_tail(context.types.store, context.layouts[id.module_index][id.index]) {
            throw CheckError(CheckPhase.Type, element.span, "slice element must be sized")
        }
        if let present(id) = context.types.store.find_identity_slice(pointee) {
            return GenericArgument.Store(id.id())
        }
        if let present(tid) = context.declarations[owner].typed_annotations.get(annotation.span.begin) {
            return GenericArgument.Store(*tid)
        }
        throw unsupported_reason(element.span, CheckReason.UnsupportedGenericSliceElement)
    }
    if annotation.kind.is(NodeKind.TypeOptional) {
        let inner = node(parsed, child(parsed, annotation, 0u32))
        let GenericArgument.Store(inner_id) = try generic_call_argument(context, inner) else {
            throw unsupported_reason(inner.span, CheckReason.UnsupportedGenericOptionalPayload)
        }
        let inner_ident = TypeIdentity.Store(inner_id)
        if context.types.store.identity_is_erased(inner_ident) || context.types.store.identity_is_text(inner_ident) ||
            context.types.store.identity_slice_element(inner_ident).is_present() {
            throw CheckError(CheckPhase.Type, inner.span, "Optional payload requires a sized type")
        }
        if nylon_types.store.layout.object_layout(context.types.store, inner_id).is_none() {
            throw CheckError(CheckPhase.Type, inner.span, "Optional payload requires a sized type")
        }
        if let present(pt) = context.types.store.identity_pointee(inner_ident) {
            let cp = if let Pointee.Optional(_) = pt {
                present(nylon_types.CopyPayload.Store(inner_id))
            } else {
                match capture super.super.super.types.type_resolution.copy_payload_from_pointee(pt, inner.span) {
                    success(payload) => present(payload),
                    failure(_) => none
                }
            }
            if let present(payload) = cp, let present(opt_id) = context.types.store.find_identity_optional(payload) {
                return GenericArgument.Store(opt_id.id())
            }
        }
        if let present(tid) = context.declarations[owner].typed_annotations.get(annotation.span.begin) {
            return GenericArgument.Store(*tid)
        }
        throw unsupported_reason(inner.span, CheckReason.UnsupportedGenericOptionalPayload)
    }
    if annotation.kind.is(NodeKind.TypeGroup) {
        return try generic_call_argument(context, node(parsed, child(parsed, annotation, 0u32)))
    }
    // A tuple naming the body's parameters (`(T, Flag)`) is the tuple of its resolved components.
    if annotation.kind.is(NodeKind.TypeTuple) && annotation.children.end > annotation.children.begin &&
        (!context.type_arguments.is_empty() || context.declarations[owner].member_substitutions.contains_key(context.owner.index)) {
        var components = List<ValueType>()
        for ci in annotation.children.begin..annotation.children.end {
            let component = try generic_call_argument(context, node(parsed, parsed.children[ci as usize]))
            let GenericArgument.Store(ctid) = component else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericTuple) }
            components.push(ValueType.from_data(context.types.store, DataType.Store(ctid)))
        }
        if let present(key) = tuple_key_from_values(context.types.store, components.as_slice()),
            let present(found) = context.tuples.get(key) {
            return GenericArgument.Store(context.types.store.product_data(*found).id())
        }
        throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericTuple)
    }
    if annotation.kind.is(NodeKind.TypeSources) || annotation.kind.is(NodeKind.TypeBorrow) {
        return GenericArgument.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(Scalar.U8))))
    }
    if annotation.kind.is(NodeKind.TypeName) {
        if annotation.children.end - annotation.children.begin == 1u32,
            let present(scalar) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]) {
            return GenericArgument.Store(scalar_to_store(scalar))
        }
        if let present(NominalType.Text) = try annotation_nominal(context.sources, context.declarations, context.mounts,
            context.libraries, owner, annotation),
            let present(text_id) = context.types.store.find_identity_text() {
            return GenericArgument.Store(text_id.id())
        }
    }
    if let success(pt) = capture product_pointee(context.sources, context.declarations, context.mounts,
        context.libraries, owner, none, annotation),
        let present(found) = context.types.store.find_identity_named(pt) {
        return GenericArgument.Store(found.id())
    }
    if let present(tid) = context.declarations[owner].typed_annotations.get(annotation.span.begin) {
        return GenericArgument.Store(*tid)
    }
    let pt = try product_pointee(context.sources, context.declarations, context.mounts, context.libraries, owner, none, annotation)
    let present(found) = context.types.store.find_identity_named(pt) else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericTypeIdentity) }
    GenericArgument.Store(found.id())
}

internal fn type_query_annotation(read parsed: Parsed, callee: SyntaxNode, arguments: SyntaxNode): SyntaxNode throws CheckError {
    let types = node(parsed, child(parsed, callee, 1u32))
    if types.children.end - types.children.begin != 1u32 {
        throw CheckError(CheckPhase.Type, callee.span, "primitive operation requires one type argument")
    }
    if arguments.children.begin != arguments.children.end {
        throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
    }
    try generic_type_argument(parsed, child(parsed, types, 0u32))
}

internal fn named_type_identity<region r>(read context: Context<region r>, annotation: SyntaxNode): TypeIdentity throws CheckError {
    let present(identity) = (try generic_call_argument(context, annotation)).identity(context.types.store) else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericTypeIdentity) }
    identity
}

internal fn checked_type_identity<region r>(read context: Context<region r>, annotation: SyntaxNode): TypeIdentity throws CheckError {
    let identity = try named_type_identity(context, annotation)
    let eligible = if let present(id) = context.types.store.product_of(DataType.Store(identity.id())) {
        let layout = read context.layouts[id.module_index][id.index]
        layout.value_eligible || layout.region_field.is_present() || has_byte_tail(context.types.store, layout)
    } else if let present(id) = context.types.store.enumeration_of(DataType.Store(identity.id())) {
        let nominal = read context.declarations[id.module_index].enumerations[id.index]
        nominal.copyable && nominal.regions.is_empty() && !nominal.variants.is_empty()
    } else if let present(Pointee.Product(id)) = context.types.store.identity_slice_element(identity) {
        let layout = read context.layouts[id.module_index][id.index]
        layout.value_eligible || layout.region_field.is_present() || has_byte_tail(context.types.store, layout)
    } else if let present(Pointee.Enumeration(id)) = context.types.store.identity_slice_element(identity) {
        let nominal = read context.declarations[id.module_index].enumerations[id.index]
        nominal.copyable && nominal.regions.is_empty() && !nominal.variants.is_empty()
    } else { true }
    if !eligible { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericTypeIdentity) }
    identity
}

internal fn static_argument<region r>(read context: Context<region r>, value: GenericArgument): bool {
    var pending = List<Pointee>()
    match take value {
        GenericArgument.Store(id) => {
            if generic_arg_erased(context.types.store, GenericArgument.Store(id)).is_present() { return false }
            if generic_arg_is_text(context.types.store, GenericArgument.Store(id)) { return true }
            if let present(elem) = context.types.store.identity_slice_element(TypeIdentity.Store(id)) {
                pending.push(elem)
            } else if let present(cp) = context.types.store.optional_payload_of(DataType.Store(id)) {
                pending.push(Pointee.from_optional(cp))
            } else if let present(pt) = context.types.store.identity_pointee(TypeIdentity.Store(id)) {
                pending.push(pt)
            } else {
                return !context.types.store.contains_views(id, true)
            }
        },
        GenericArgument.DirectCallback(_) | GenericArgument.Constant(_, _) => { return true }
    }
    var seen = Set<(usize, usize, usize)>()
    while let present(value) = pending.pop() {
        if !seen.insert(value.identity_key()) { continue }
        match value {
            Pointee.Optional(nylon_types.CopyPayload.Product(id)) => pending.push(Pointee.Product(id)),
            Pointee.Optional(nylon_types.CopyPayload.Enumeration(id)) => pending.push(Pointee.Enumeration(id)),
            Pointee.Optional(nylon_types.CopyPayload.ReadProduct(_)) => { return false },
            Pointee.Optional(nylon_types.CopyPayload.Store(id)) => {
                if context.types.store.contains_views(id, true) { return false }
            },
            Pointee.Scalar(_) => {},
            Pointee.Product(id) => {
                let header = read context.declarations[id.module_index].products[id.index]
                if !header.regions.is_empty() { return false }
                let store = read context.types.store
                for field in context.layouts[id.module_index][id.index].fields.as_slice() {
                    let ftid = field.field_type.id()
                    let dt = DataType.Store(ftid)
                    if let present((_, SliceBacking.Parameter(_))) = store.field_slice_of(field.field_type) { return false }
                    if let present(SliceBacking.Parameter(_)) = store.text_backing_of(dt) { return false }
                    if let present((_, _, PointerAccess.Read)) = store.field_region_product_of(field.field_type) { return false }
                    if store.is_mutable_region_bytes_field(field.field_type) { return false }
                    if let present(sub_p) = store.product_of(dt) {
                        pending.push(Pointee.Product(sub_p))
                    } else if let present(sub_e) = store.enumeration_of(dt) {
                        pending.push(Pointee.Enumeration(sub_e))
                    } else if let present(cp) = store.optional_payload_of(dt) {
                        match cp {
                            nylon_types.CopyPayload.Product(sub_p) => pending.push(Pointee.Product(sub_p)),
                            nylon_types.CopyPayload.Enumeration(sub_e) => pending.push(Pointee.Enumeration(sub_e)),
                            _ => {}
                        }
                    }
                }
            },
            Pointee.Enumeration(id) => {
                for variant in context.declarations[id.module_index].enumerations[id.index].variants.as_slice() {
                    for ty in variant.types.as_slice() {
                        if let present(id) = context.types.store.product_of(ty) {
                            pending.push(Pointee.Product(id))
                        } else if let present(id) = context.types.store.enumeration_of(ty) {
                            pending.push(Pointee.Enumeration(id))
                        } else if let present(payload) = context.types.store.optional_payload_of(ty) {
                            match payload {
                                nylon_types.CopyPayload.Product(id) =>
                                    pending.push(Pointee.Product(id)),
                                nylon_types.CopyPayload.Enumeration(id) =>
                                    pending.push(Pointee.Enumeration(id)),
                                _ => {}
                            }
                        }
                    }
                }
            },
            _ => {}
        }
    }
    true
}

pub parent fn consuming_place(read parsed: Parsed, read body: Body, argument: NodeId): bool {
    var id = argument
    loop {
        let item = node(parsed, id)
        if let present(fact) = body.expressions[id.index as usize - body.first] {
            match fact.binding {
                present(Binding.Local(_)) | present(Binding.Parameter(_)) => { return true },
                present(Binding.Constant(_)) => { return false },
                _ => {}
            }
        }
        if !(item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.Field) || item.kind.is(NodeKind.Index)) {
            return false
        }
        id = child(parsed, item, 0u32)
    }
}

internal fn specialize_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    path: SyntaxNode, types: SyntaxNode, arguments: SyntaxNode, reachable: bool, capturing: bool,
    projecting: bool, expected_value: ValueType? = none): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let declaration = if let present(method) = try static_method_path(context, body, path) { method } else {
        var module_index = context.owner.module_index
        var identifier = path
        if path.kind.is(NodeKind.Field) {
            module_index = try module_target(context, body, node(parsed, child(parsed, path, 0u32)), path.span)
            identifier = node(parsed, child(parsed, path, 1u32))
        } else if !path.kind.is(NodeKind.Name) { throw unsupported_reason(path.span, CheckReason.UnsupportedGenericCallTarget) }
        let spelling = try name(bytes, parsed, identifier)
        if path.kind.is(NodeKind.Name) && context.resolve(body, spelling).is_present() {
            throw CheckError(CheckPhase.Type, path.span, "expression is not callable")
        }
        try function_target(context, module_index, spelling, path.span)
    }
    let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
    let present(generic) = header.generics.as_view() else {
        throw CheckError(CheckPhase.Type, path.span, "function does not take type arguments")
    }
    if generic.implicit_read { throw unsupported_reason(types.span, CheckReason.UnsupportedGenericImplicitReadCall) }
    try specialize_typed_call(context, mut body, id, declaration, generic, present(types), arguments, reachable, capturing, projecting, expected_value)
}
