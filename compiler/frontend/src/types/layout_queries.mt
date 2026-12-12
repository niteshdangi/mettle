import alloc.hash_map.Map;
import alloc.vec.{ List, with_capacity };
import core.iter.Iterator;
import mettle_foundation.Span;
import mettle_syntax.{ NodeKind, SyntaxNode };
import mettle_types.{ EffectPayload, FieldType, ObjectLayout, Pointee, PointerAccess, ProductLayout, Scalar, SliceBacking };
import mettle_types.TypeIdentity;
import mettle_types.{ TypeId, TypeStore };
import super.super.{ Body, CheckError, CheckPhase, Context, Declarations, GenericArgument, GenericLayouts, LayoutValue, NominalType,
    ProductState, child, const_array_count, has_byte_tail, name, node, source_file, unsupported };
import super.nominal_types.{ annotation_nominal, product_field_type, product_member, product_pointee, ref_cell_application };
import super.type_resolution.copy_payload_from_pointee;
import super.super.declaration.declaration_syntax.generic_parameter;
import super.super.generics.generic_bodies.generic_type_argument;
import super.super.resolution.intrinsics.unshadowed_core;
import super.super.generics.obligations.require_product_argument_bounds;

fn store_object_layout(read store: TypeStore, ty: TypeId, span: Span): ObjectLayout throws CheckError {
    let present(sl) = mettle_types.store.layout.object_layout(store, ty) else {
        throw CheckError(CheckPhase.Type, span, "unsized type has no static layout")
    }
    ObjectLayout(sl.size, sl.alignment)
}

fn optional_payload_copyable(read declarations: List<Declarations>, read store: TypeStore, payload: mettle_types.CopyPayload): bool {
    match payload {
        mettle_types.CopyPayload.Product(id) => declarations[id.module_index].products[id.index].copyable,
        mettle_types.CopyPayload.Enumeration(id) => declarations[id.module_index].enumerations[id.index].copyable,
        mettle_types.CopyPayload.Store(id) => store.is_copy(id),
        _ => true
    }
}

fn generic_layout_value<region r>(read context: Context<region r>, mut instances: GenericLayouts, scope: usize,
    read bindings: Map<List<u8>, LayoutValue>, annotation: SyntaxNode, depth: usize): LayoutValue throws CheckError {
    let source = source_file(context.sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let mounts = read context.package_mounts[context.sources[scope].package_index]
    if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32 {
        let spelling = try name(bytes, parsed, node(parsed, child(parsed, annotation, 0u32)))
        if let present(binding) = bindings.get(spelling) { return *binding }
    }
    if annotation.kind.is(NodeKind.TypeApply) {
        let base = node(parsed, child(parsed, annotation, 0u32))
        let present(NominalType.Product(origin)) = try annotation_nominal(context.sources, context.declarations, mounts,
            context.libraries, scope, base) else { throw unsupported(base.span) }
        let actuals = node(parsed, child(parsed, annotation, 1u32))
        let header = read context.declarations[origin.module_index].products[origin.index]
        if header.parameters.is_empty() || !header.regions.is_empty() { throw unsupported(annotation.span) }
        if depth == 128usize {
            throw CheckError(CheckPhase.Limit, annotation.span, "generic type expansion limit exceeded")
        }
        let count = (actuals.children.end - actuals.children.begin) as usize
        if count > header.parameters.len() {
            throw CheckError(CheckPhase.Type, actuals.span, "excess generic type arguments")
        }
        let defined = source_file(context.sources, origin.module_index)
        var substitutions = Map<List<u8>, LayoutValue>()
        var keys = with_capacity<(usize, usize, usize)>(header.parameters.len())
        for index in 0usize..header.parameters.len() {
            let parameter = read header.parameters[index]
            let (argument, span) = if index < count {
                let ty = try generic_type_argument(parsed, child(parsed, actuals, index as u32))
                (try generic_layout_value(context, mut instances, scope, bindings, ty, depth + 1usize), ty.span)
            } else {
                let present(default_type) = parameter.default_type else {
                    throw CheckError(CheckPhase.Type, actuals.span, "missing generic type argument")
                }
                (try generic_layout_value(context, mut instances, origin.module_index, substitutions, default_type, depth + 1usize),
                    annotation.span)
            }
            if let present(bound) = parameter.bound {
                try require_product_argument_bounds(context, origin.module_index, bound, argument, span)
            }
            let argument_key = argument.key
            keys.push(take argument_key)
            let _ = substitutions.insert(parameter.name.as_slice().to_vec(), take argument)
        }
        let key = (origin.module_index, origin.index, take keys)
        if let present(existing) = instances.indices.get(key) {
            let present(layout) = instances.values[*existing] else {
                throw CheckError(CheckPhase.Type, annotation.span, "recursive by-value product has no finite layout")
            }
            return layout
        }
        let index = instances.values.len()
        let slot = index
        let _ = instances.indices.insert(take key, take slot)
        instances.values.push(none)
        let layout = {
            var layout = ProductLayout.new()
            let members = header.members
            for position in members.children.begin..members.children.end {
                let id = defined.syntax.children[position as usize]
                if let present(destructor) = header.destructor, destructor.index == id.index { continue }
                let member = node(defined.syntax, id)
                let (_, field, _) = try product_member(defined.bytes.as_slice(), defined.syntax, member)
                let (size, copyable) = if field.kind.is(NodeKind.TypePointer) {
                    let pointee = node(defined.syntax, child(defined.syntax, field, 0u32))
                    if pointee.kind.is(NodeKind.TypeApply) { throw unsupported(pointee.span) }
                    let _ = try generic_layout_value(context, mut instances, origin.module_index, substitutions, pointee, depth + 1usize)
                    (ObjectLayout(8u64, 8u64), true)
                } else {
                    let value = try generic_layout_value(context, mut instances, origin.module_index, substitutions, field, depth + 1usize)
                    (value.layout, value.copyable)
                }
                if header.copyable && !copyable {
                    throw unsupported(field.span)
                }
                let present(_) = layout.append(size) else {
                    throw CheckError(CheckPhase.Type, field.span, "product size exceeds target address space")
                }
            }
            layout.finish()
        }
        let value = LayoutValue((3usize, index, 0usize), layout, header.copyable)
        instances.values[index] = present(value)
        return value
    }
    let pointee = try product_pointee(context.sources, context.declarations, mounts, context.libraries, scope, none, annotation)
    let (key, field, copyable) = match pointee {
        Pointee.Scalar(scalar) => ((0usize, scalar as usize, 0usize), FieldType.Scalar(scalar), true),
        Pointee.Product(id) => ((1usize, id.module_index, id.index), FieldType.Product(id),
            context.declarations[id.module_index].products[id.index].copyable),
        Pointee.Enumeration(id) => ((2usize, id.module_index, id.index), FieldType.Enumeration(id),
            context.declarations[id.module_index].enumerations[id.index].copyable),
        Pointee.Store(id) => (pointee.identity_key(), FieldType.Store(id), context.types.store.is_copy(id)),
        other => {
            let payload = other.optional_payload().or_panic()
            (other.identity_key(), FieldType.Optional(payload), optional_payload_copyable(context.declarations, context.types.store, payload))
        }
    }
    LayoutValue(key, try field_layout(context.layouts, context.declarations, context.types.store, field, annotation.span), copyable)
}

fn copy_payload_needs_drop(read declarations: List<Declarations>, read store: TypeStore, payload: mettle_types.CopyPayload): bool {
    match payload {
        mettle_types.CopyPayload.Product(p) => !declarations[p.module_index].products[p.index].copyable,
        mettle_types.CopyPayload.Enumeration(e) => !declarations[e.module_index].enumerations[e.index].copyable,
        mettle_types.CopyPayload.Store(id) => !store.is_copy(id),
        _ => false
    }
}

fn pointee_needs_drop(read declarations: List<Declarations>, read store: TypeStore, pointee: Pointee): bool {
    match pointee {
        Pointee.Product(p) => !declarations[p.module_index].products[p.index].copyable,
        Pointee.Enumeration(e) => !declarations[e.module_index].enumerations[e.index].copyable,
        Pointee.Optional(payload) => copy_payload_needs_drop(declarations, store, payload),
        Pointee.Store(id) => !store.is_copy(id),
        _ => false
    }
}

fn effect_payload_needs_drop(read declarations: List<Declarations>, read store: TypeStore, payload: EffectPayload): bool {
    match payload {
        EffectPayload.Value(inner) | EffectPayload.Optional(inner) => copy_payload_needs_drop(declarations, store, inner),
        _ => false
    }
}

fn field_type_needs_drop(read declarations: List<Declarations>, read store: TypeStore, field: FieldType): bool {
    match field {
        FieldType.Product(p) | FieldType.ErasedMutWrite(p, _) => !declarations[p.module_index].products[p.index].copyable,
        FieldType.Enumeration(e) => !declarations[e.module_index].enumerations[e.index].copyable,
        FieldType.Optional(payload) => !optional_payload_copyable(declarations, store, payload),
        FieldType.Store(id) => !store.is_copy(id),
        FieldType.Outcome(outcome) =>
            effect_payload_needs_drop(declarations, store, outcome.ok) || effect_payload_needs_drop(declarations, store, outcome.err),
        _ => false
    }
}

fn annotation_needs_drop<region r>(read context: Context<region r>, annotation: SyntaxNode): bool throws CheckError {
    let source = read context.source
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var current = annotation
    while current.kind.is(NodeKind.TypeGroup) {
        current = node(parsed, child(parsed, current, 0u32))
    }
    if current.kind.is(NodeKind.TypePointer) || current.kind.is(NodeKind.TypeCallable) ||
        current.kind.is(NodeKind.TypeBorrow) || current.kind.is(NodeKind.TypeSources) ||
        current.kind.is(NodeKind.TypeSlice) {
        return false
    }
    if current.kind.is(NodeKind.TypeArray) && current.children.end - current.children.begin == 2u32 {
        let count = try const_array_count(context, context.owner.module_index, node(parsed, child(parsed, current, 1u32)))
        return count != 0usize && try annotation_needs_drop(context, node(parsed, child(parsed, current, 0u32)))
    }
    if current.kind.is(NodeKind.TypeTuple) {
        for pos in current.children.begin..current.children.end {
            if try annotation_needs_drop(context, node(parsed, parsed.children[pos as usize])) { return true }
        }
        return false
    }
    if current.kind.is(NodeKind.TypeOptional) && current.children.end - current.children.begin == 1u32 {
        return try annotation_needs_drop(context, node(parsed, child(parsed, current, 0u32)))
    }
    if current.kind.is(NodeKind.TypeOutcome) && current.children.end - current.children.begin == 2u32 {
        let arguments = node(parsed, child(parsed, current, 1u32))
        if arguments.children.end - arguments.children.begin != 2u32 { throw unsupported(current.span) }
        let ok_node = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
        let err_node = try generic_type_argument(parsed, child(parsed, arguments, 1u32))
        return (try annotation_needs_drop(context, ok_node)) || (try annotation_needs_drop(context, err_node))
    }
    if current.kind.is(NodeKind.TypeName) && current.children.end - current.children.begin == 1u32 {
        let sp = try name(bytes, parsed, node(parsed, child(parsed, current, 0u32)))
        if !context.type_arguments.is_empty(),
            let origin = context.declarations[context.owner.module_index].parameter_owners[context.owner.index],
            origin < context.declarations[context.owner.module_index].function_headers.len(),
            let present(signature) = context.declarations[context.owner.module_index].function_headers[origin].generics.as_view(),
            let present(index) = try generic_parameter(bytes, parsed, current, signature.names) {
            return match context.type_arguments[index] {
                GenericArgument.Named(pt) | GenericArgument.Optional(pt) => pointee_needs_drop(context.declarations, context.types.store, pt),
                GenericArgument.Store(id) => !context.types.store.is_copy(id),
                _ => false
            }
        }
        if let present(subs) = context.declarations[context.owner.module_index].member_substitutions.get(context.owner.index),
            let present(ident) = subs.get(sp) {
            return match *ident {
                TypeIdentity.Named(pt) | TypeIdentity.Optional(pt) => pointee_needs_drop(context.declarations, context.types.store, pt),
                TypeIdentity.Store(id) => !context.types.store.is_copy(id),
                _ => false
            }
        }
    }
    if current.kind.is(NodeKind.TypeApply) &&
        context.declarations[context.owner.module_index].product_applications.get(current.span.begin).is_none() &&
        context.declarations[context.owner.module_index].enum_applications.get(current.span.begin).is_none() {
        if let present(_) = try ref_cell_application(context.sources, context.declarations, context.mounts,
            context.libraries, context.owner.module_index, current) {
            return true
        }
        let callee = node(parsed, child(parsed, current, 0u32))
        if let present(NominalType.Product(id)) = try annotation_nominal(context.sources, context.declarations,
            context.mounts, context.libraries, context.owner.module_index, callee),
            !context.declarations[id.module_index].products[id.index].parameters.is_empty() {
            return !context.declarations[id.module_index].products[id.index].copyable
        }
    }
    match capture product_field_type(context.sources, context.declarations, context.mounts, context.libraries,
        context.owner.module_index, none, current) {
        success(ft) => field_type_needs_drop(context.declarations, context.types.store, ft),
        failure(err) => {
            if let present(tid) = context.declarations[context.owner.module_index].typed_annotations.get(current.span.begin) {
                return !context.types.store.is_copy(*tid)
            }
            throw err
        }
    }
}

internal fn object_layout<region r>(read context: Context<region r>, read body: Body, callee: SyntaxNode,
    arguments: SyntaxNode): u64? throws CheckError {
    let source = read context.source
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let path = node(parsed, child(parsed, callee, 0u32))
    if !path.kind.is(NodeKind.Field) { return none }
    let base = node(parsed, child(parsed, path, 0u32))
    if !base.kind.is(NodeKind.Field) { return none }
    let root = node(parsed, child(parsed, base, 0u32))
    if !root.kind.is(NodeKind.Name) { return none }
    let spelling = try name(bytes, parsed, root)
    if !unshadowed_core(context, body, spelling) {
        return none
    }
    let namespace = try name(bytes, parsed, node(parsed, child(parsed, base, 1u32)))
    if namespace.as_slice() != b"mem" { return none }
    let operation = try name(bytes, parsed, node(parsed, child(parsed, path, 1u32)))
    let size = operation.as_slice() == b"size_of" || operation.as_slice() == b"size_of_val"
    let align_val = operation.as_slice() == b"align_of_val"
    let size_val = operation.as_slice() == b"size_of_val"
    let needs_drop = operation.as_slice() == b"needs_drop"
    if !size && !needs_drop && operation.as_slice() != b"align_of" && !align_val { return none }
    let generics = node(parsed, child(parsed, callee, 1u32))
    let expected_args = if size_val || align_val { 1u32 } else { 0u32 }
    if generics.children.end - generics.children.begin != 1u32 || arguments.children.end - arguments.children.begin != expected_args {
        throw CheckError(CheckPhase.Type, callee.span, "layout query requires exactly one type argument and no value arguments")
    }
    let argument = node(parsed, child(parsed, generics, 0u32))
    if !argument.kind.is(NodeKind.TypeArgument) || argument.children.end - argument.children.begin != 1u32 {
        throw unsupported(argument.span)
    }
    let annotation = node(parsed, child(parsed, argument, 0u32))
    if needs_drop {
        let owned = try annotation_needs_drop(context, annotation)
        return present(if owned { 0xfffffffffffffffe_u64 } else { 0xfffffffffffffffd_u64 })
    }
    let dynamic_val = size_val || align_val
    if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32 {
        let sp = try name(bytes, parsed, node(parsed, child(parsed, annotation, 0u32)))
        if !context.type_arguments.is_empty() {
            let scope = read context.declarations[context.owner.module_index]
            let origin = scope.parameter_owners[context.owner.index]
            if origin < scope.function_headers.len(),
                let present(signature) = scope.function_headers[origin].generics.as_view(),
                let present(ti) = try generic_parameter(bytes, parsed, annotation, signature.names) {
                let layout = match context.type_arguments[ti] {
                    GenericArgument.Named(Pointee.Scalar(s)) => s.hosted_layout(),
                    GenericArgument.Named(Pointee.Product(p)) => {
                        if let present(pl) = context.layouts[p.module_index][p.index].layout { pl }
                        else if dynamic_val { ObjectLayout(0u64, 1u64) }
                        else { throw CheckError(CheckPhase.Type, annotation.span, "unsized product has no static layout") }
                    },
                    GenericArgument.Named(Pointee.Enumeration(e)) => {
                        let en = read context.declarations[e.module_index].enumerations[e.index]
                        if !en.has_payloads { en.representation.hosted_layout() }
                        else if let present(el) = en.payload_layout { el }
                        else if dynamic_val { ObjectLayout(0u64, 1u64) }
                        else { throw unsupported(annotation.span) }
                    },
                    GenericArgument.Named(Pointee.Store(tid)) => {
                        if let present(sl) = mettle_types.store.layout.object_layout(context.types.store, tid) {
                            ObjectLayout(sl.size, sl.alignment)
                        } else if dynamic_val { ObjectLayout(0u64, 1u64) }
                        else { throw CheckError(CheckPhase.Type, annotation.span, "unsized type has no static layout") }
                    },
                    GenericArgument.Named(other) =>
                        try field_layout(context.layouts, context.declarations, context.types.store, FieldType.Optional(other.optional_payload().or_panic()), annotation.span),
                    GenericArgument.Optional(pointee) =>
                        try field_layout(context.layouts, context.declarations, context.types.store, FieldType.Optional(try copy_payload_from_pointee(pointee, annotation.span)), annotation.span),
                    GenericArgument.Erased(_) => {
                        if !dynamic_val { throw CheckError(CheckPhase.Type, annotation.span, "erased value has no static layout") }
                        // The operand supplies the actual layout at runtime.
                        ObjectLayout(0u64, 1u64)
                    },
                    GenericArgument.Text | GenericArgument.Slice(_) => ObjectLayout(16u64, 8u64),
                    GenericArgument.DirectCallback(_) | GenericArgument.Pointer(_, _) => ObjectLayout(8u64, 8u64),
                    GenericArgument.Store(tid) => {
                        if let present(sl) = mettle_types.store.layout.object_layout(context.types.store, tid) {
                            ObjectLayout(sl.size, sl.alignment)
                        } else if dynamic_val { ObjectLayout(0u64, 1u64) }
                        else { throw CheckError(CheckPhase.Type, annotation.span, "unsized type has no static layout") }
                    },
                    GenericArgument.Constant(_, _) => {
                        throw CheckError(CheckPhase.Type, annotation.span, "expected a type argument")
                    }
                }
                return present(if size { layout.size } else { layout.alignment })
            }
        }
        if let present(subs) = context.declarations[context.owner.module_index].member_substitutions.get(context.owner.index),
            let present(ident) = subs.get(sp) {
            let layout = match *ident {
                TypeIdentity.Named(Pointee.Scalar(s)) => s.hosted_layout(),
                TypeIdentity.Named(Pointee.Product(p)) => {
                    if let present(pl) = context.layouts[p.module_index][p.index].layout { pl }
                    else if dynamic_val { ObjectLayout(0u64, 1u64) }
                    else { throw CheckError(CheckPhase.Type, annotation.span, "unsized product has no static layout") }
                },
                TypeIdentity.Named(Pointee.Enumeration(e)) => {
                    let en = read context.declarations[e.module_index].enumerations[e.index]
                    if !en.has_payloads { en.representation.hosted_layout() }
                    else if let present(el) = en.payload_layout { el }
                    else if dynamic_val { ObjectLayout(0u64, 1u64) }
                    else { throw unsupported(annotation.span) }
                },
                TypeIdentity.Pointer(_, _) => ObjectLayout(8u64, 8u64),
                TypeIdentity.Optional(pointee) =>
                    try field_layout(context.layouts, context.declarations, context.types.store, FieldType.Optional(try copy_payload_from_pointee(pointee, annotation.span)), annotation.span),
                TypeIdentity.Named(Pointee.Store(tid)) => {
                    if let present(sl) = mettle_types.store.layout.object_layout(context.types.store, tid) {
                        ObjectLayout(sl.size, sl.alignment)
                    } else if dynamic_val { ObjectLayout(0u64, 1u64) }
                    else { throw CheckError(CheckPhase.Type, annotation.span, "unsized type has no static layout") }
                },
                TypeIdentity.Named(other) => try field_layout(context.layouts, context.declarations, context.types.store, FieldType.Optional(other.optional_payload().or_panic()), annotation.span),
                TypeIdentity.ErasedView(_) => {
                    if !dynamic_val { throw CheckError(CheckPhase.Type, annotation.span, "erased value has no static layout") }
                    ObjectLayout(0u64, 1u64)
                },
                TypeIdentity.Store(tid) => {
                    if let present(sl) = mettle_types.store.layout.object_layout(context.types.store, tid) {
                        ObjectLayout(sl.size, sl.alignment)
                    } else if dynamic_val { ObjectLayout(0u64, 1u64) }
                    else { throw CheckError(CheckPhase.Type, annotation.span, "unsized type has no static layout") }
                },
                TypeIdentity.Text | TypeIdentity.Slice(_) | TypeIdentity.Erased => ObjectLayout(16u64, 8u64)
            }
            return present(if size { layout.size } else { layout.alignment })
        }
    }
    if dynamic_val && (annotation.kind.is(NodeKind.TypeSlice) || annotation.kind.is(NodeKind.TypeErased)) {
        return present(0u64)
    }
    let field_type = if annotation.kind.is(NodeKind.TypeApply) &&
        (try ref_cell_application(context.sources, context.declarations, context.mounts, context.libraries,
            context.owner.module_index, annotation)).is_none() {
        let callee = node(parsed, child(parsed, annotation, 0u32))
        let arguments = node(parsed, child(parsed, annotation, 1u32))
        if let present(NominalType.Product(id)) = try annotation_nominal(context.sources, context.declarations,
            context.mounts, context.libraries, context.owner.module_index, callee),
            !context.declarations[id.module_index].products[id.index].parameters.is_empty() {
            var instances = GenericLayouts(Map<(usize, usize, List<(usize, usize, usize)>), usize>(), List<LayoutValue?>())
            var bindings = Map<List<u8>, LayoutValue>()
            if !context.type_arguments.is_empty() {
                let scope = read context.declarations[context.owner.module_index]
                let origin = scope.parameter_owners[context.owner.index]
                if origin < scope.function_headers.len(),
                    let present(signature) = scope.function_headers[origin].generics.as_view() {
                for ti in 0usize..signature.names.len() {
                    if ti >= context.type_arguments.len() { break }
                    let arg = context.type_arguments[ti]
                    if let GenericArgument.Constant(_, _) = arg { continue }
                    let (lay, cop) = match arg {
                        GenericArgument.Named(Pointee.Scalar(s)) => (s.hosted_layout(), true),
                        GenericArgument.Named(Pointee.Product(p)) => {
                            let present(pl) = context.layouts[p.module_index][p.index].layout else {
                                throw CheckError(CheckPhase.Type, annotation.span, "unsized product has no static layout")
                            }
                            (pl, context.declarations[p.module_index].products[p.index].copyable)
                        },
                        GenericArgument.Named(Pointee.Enumeration(e)) => {
                            let en = read context.declarations[e.module_index].enumerations[e.index]
                            let lay = if !en.has_payloads { en.representation.hosted_layout() } else {
                                let present(el) = en.payload_layout else { throw unsupported(annotation.span) }
                                el
                            }
                            (lay, en.copyable)
                        },
                        GenericArgument.Named(Pointee.Store(tid)) => {
                            let lay = try store_object_layout(context.types.store, tid, annotation.span)
                            (lay, context.types.store.is_copy(tid))
                        },
                        GenericArgument.Named(other) => {
                            let payload = other.optional_payload().or_panic()
                            (try field_layout(context.layouts, context.declarations, context.types.store, FieldType.Optional(payload), annotation.span),
                                optional_payload_copyable(context.declarations, context.types.store, payload))
                        },
                        GenericArgument.Optional(pointee) => {
                            let payload = try copy_payload_from_pointee(pointee, annotation.span)
                            (try field_layout(context.layouts, context.declarations, context.types.store, FieldType.Optional(payload), annotation.span),
                                optional_payload_copyable(context.declarations, context.types.store, payload))
                        },
                        GenericArgument.Erased(_) => { throw unsupported(annotation.span) },
                        GenericArgument.Text | GenericArgument.Slice(_) => (ObjectLayout(16u64, 8u64), true),
                        GenericArgument.DirectCallback(_) | GenericArgument.Pointer(_, _) => (ObjectLayout(8u64, 8u64), true),
                        GenericArgument.Store(tid) => {
                            let present(sl) = mettle_types.store.layout.object_layout(context.types.store, tid) else {
                                throw CheckError(CheckPhase.Type, annotation.span, "unsized type has no static layout")
                            }
                            (ObjectLayout(sl.size, sl.alignment), context.types.store.is_copy(tid))
                        },
                        GenericArgument.Constant(_, _) => {
                            throw CheckError(CheckPhase.Type, annotation.span, "expected a type argument")
                        }
                    }
                    let _ = bindings.insert(signature.names[ti].as_slice().to_vec(), LayoutValue(arg.key(), lay, cop))
                }
                }
            }
            if let present(subs) = context.declarations[context.owner.module_index].member_substitutions.get(context.owner.index) {
                for entry in subs {
                    if bindings.contains_key(entry.key) { continue }
                    let (key, lay, cop) = match entry.value {
                        TypeIdentity.Named(Pointee.Scalar(s)) => ((0usize, 0usize, s as u32 as usize), s.hosted_layout(), true),
                        TypeIdentity.Named(Pointee.Product(p)) => {
                            let present(pl) = context.layouts[p.module_index][p.index].layout else {
                                throw CheckError(CheckPhase.Type, annotation.span, "unsized product has no static layout")
                            }
                            ((1usize, p.module_index, p.index), pl, context.declarations[p.module_index].products[p.index].copyable)
                        },
                        TypeIdentity.Named(Pointee.Enumeration(e)) => {
                            let en = read context.declarations[e.module_index].enumerations[e.index]
                            let lay = if !en.has_payloads { en.representation.hosted_layout() } else {
                                let present(el) = en.payload_layout else { throw unsupported(annotation.span) }
                                el
                            }
                            ((2usize, e.module_index, e.index), lay, en.copyable)
                        },
                        TypeIdentity.Pointer(_, _) => ((3usize, 0usize, 0usize), ObjectLayout(8u64, 8u64), true),
                        TypeIdentity.Store(tid) | TypeIdentity.Named(Pointee.Store(tid)) => {
                            let lay = try store_object_layout(context.types.store, tid, annotation.span)
                            (entry.value.key(), lay, context.types.store.is_copy(tid))
                        },
                        TypeIdentity.Named(other) => {
                            let payload = other.optional_payload().or_panic()
                            (entry.value.key(), try field_layout(context.layouts, context.declarations, context.types.store, FieldType.Optional(payload), annotation.span),
                                optional_payload_copyable(context.declarations, context.types.store, payload))
                        },
                        TypeIdentity.Optional(pointee) => {
                            let payload = try copy_payload_from_pointee(pointee, annotation.span)
                            (entry.value.key(), try field_layout(context.layouts, context.declarations, context.types.store, FieldType.Optional(payload), annotation.span),
                                optional_payload_copyable(context.declarations, context.types.store, payload))
                        },
                        _ => ((4usize, 0usize, 0usize), ObjectLayout(16u64, 8u64), true)
                    }
                    let _ = bindings.insert(entry.key.as_slice().to_vec(), LayoutValue(key, lay, cop))
                }
            }
            let value = try generic_layout_value(context, mut instances, context.owner.module_index, bindings, annotation, 0usize)
            return present(if size { value.layout.size } else { value.layout.alignment })
        }
        let Pointee.Product(id) = try product_pointee(context.sources, context.declarations, context.mounts, context.libraries,
            context.owner.module_index, none, callee) else { throw unsupported(annotation.span) }
        let count = context.declarations[id.module_index].products[id.index].regions.len()
        if count == 0usize { throw unsupported(annotation.span) }
        if arguments.children.end - arguments.children.begin != count as u32 {
            throw CheckError(CheckPhase.Type, arguments.span, "generic argument count does not match its region parameters")
        }
        for position in arguments.children.begin..arguments.children.end {
            let actual = node(parsed, parsed.children[position as usize])
            if !actual.kind.is(NodeKind.TypeRegionArgument) || actual.children.end - actual.children.begin != 1u32 {
                throw unsupported(actual.span)
            }
            let source = node(parsed, child(parsed, actual, 0u32)).span
            if read bytes[source.begin as usize..source.end as usize] != b"static" { throw unsupported(source) }
        }
        FieldType.Product(id)
    } else {
        match capture product_field_type(context.sources, context.declarations, context.mounts, context.libraries,
            context.owner.module_index, none, annotation) {
            success(ft) => ft,
            failure(err) => {
                if let present(tid) = context.declarations[context.owner.module_index].typed_annotations.get(annotation.span.begin) {
                    FieldType.Store(*tid)
                } else {
                    throw err
                }
            }
        }
    }
    let layout = try field_layout(context.layouts, context.declarations, context.types.store, field_type, annotation.span)
    present(if size { layout.size } else { layout.alignment })
}

internal fn field_layout(read layouts: List<List<ProductState>>, read declarations: List<Declarations>,
    read store: TypeStore, field_type: FieldType, span: Span): ObjectLayout throws CheckError {
    match field_type {
        FieldType.Scalar(scalar) => scalar.hosted_layout(),
        FieldType.Array(array) => {
            let present(layout) = array.hosted_layout() else {
                throw CheckError(CheckPhase.Type, span, "array size exceeds target address space")
            }
            layout
        },
        FieldType.ThinPointer(_, pointee) => {
            if let Pointee.Product(target) = pointee, has_byte_tail(layouts[target.module_index][target.index]) {
                ObjectLayout(16u64, 8u64)
            } else {
                ObjectLayout(8u64, 8u64)
            }
        },
        FieldType.Callable(_) => ObjectLayout(8u64, 8u64),
        FieldType.RegionProduct(_, _, PointerAccess.Mut) => ObjectLayout(8u64, 8u64),
        FieldType.RegionProduct(target, _, PointerAccess.Read) =>
            if has_byte_tail(layouts[target.module_index][target.index]) { ObjectLayout(16u64, 8u64) }
            else { ObjectLayout(8u64, 8u64) },
        FieldType.Text(_) | FieldType.Slice(_, _) | FieldType.MutableRegionBytes | FieldType.ByteSlicePointer(_) | FieldType.ErasedPointer(_, _) =>
            ObjectLayout(16u64, 8u64),
        FieldType.Enumeration(target) => {
            let item = read declarations[target.module_index].enumerations[target.index]
            if !item.has_payloads { item.representation.hosted_layout() }
            else {
                let layout = item.payload_layout
                let present(layout) = layout else { throw unsupported(span) }
                layout
            }
        },
        FieldType.Product(target) | FieldType.ErasedMutWrite(target, _) => {
            let present(layout) = layouts[target.module_index][target.index].layout else {
                throw CheckError(CheckPhase.Type, span, "unsized product has no static layout")
            }
            layout
        },
        FieldType.ByteTail => { throw CheckError(CheckPhase.Type, span, "unsized byte slice has no static layout") },
        FieldType.Optional(payload) => {
            let data = match payload {
                mettle_types.CopyPayload.Scalar(scalar) => scalar.hosted_layout(),
                mettle_types.CopyPayload.Enumeration(target) => {
                    let item = read declarations[target.module_index].enumerations[target.index]
                    if !item.has_payloads { item.representation.hosted_layout() }
                    else { let layout = item.payload_layout; layout.or_panic() }
                },
                mettle_types.CopyPayload.Product(target) => {
                    let present(layout) = layouts[target.module_index][target.index].layout else {
                        throw CheckError(CheckPhase.Type, span, "optional payload must be sized")
                    }
                    layout
                },
                mettle_types.CopyPayload.ReadProduct(_) | mettle_types.CopyPayload.ReadEnumeration(_) => ObjectLayout(8u64, 8u64),
                mettle_types.CopyPayload.Callable(_) => ObjectLayout(8u64, 8u64),
                mettle_types.CopyPayload.Text | mettle_types.CopyPayload.Erased(_) => ObjectLayout(16u64, 8u64),
                mettle_types.CopyPayload.Store(id) => try store_object_layout(store, id, span)
            }
            let present(tagged) = data.tagged_optional() else {
                throw CheckError(CheckPhase.Type, span, "Optional size exceeds target address space")
            }
            tagged
        },
        FieldType.Store(id) => try store_object_layout(store, id, span),
        FieldType.Outcome(outcome) => {
            let ok = try effect_payload_layout(layouts, declarations, store, outcome.ok, span)
            let err = try effect_payload_layout(layouts, declarations, store, outcome.err, span)
            let present(tagged) = ok.tagged_outcome(err) else {
                throw CheckError(CheckPhase.Type, span, "Outcome size exceeds target address space")
            }
            tagged
        }
    }
}

fn effect_payload_layout(read layouts: List<List<ProductState>>, read declarations: List<Declarations>,
    read store: TypeStore, payload: EffectPayload, span: Span): ObjectLayout throws CheckError {
    match payload {
        EffectPayload.Value(inner) => match inner {
            mettle_types.CopyPayload.Scalar(scalar) => scalar.hosted_layout(),
            mettle_types.CopyPayload.Product(target) | mettle_types.CopyPayload.ReadProduct(target) => {
                let present(layout) = layouts[target.module_index][target.index].layout else {
                    throw CheckError(CheckPhase.Type, span, "Outcome payload must be sized")
                }
                layout
            },
            mettle_types.CopyPayload.Enumeration(target) | mettle_types.CopyPayload.ReadEnumeration(target) => {
                let item = read declarations[target.module_index].enumerations[target.index]
                if !item.has_payloads { item.representation.hosted_layout() }
                else {
                    let present(layout) = item.payload_layout else { throw unsupported(span) }
                    layout
                }
            },
            mettle_types.CopyPayload.Callable(_) => ObjectLayout(8u64, 8u64),
            mettle_types.CopyPayload.Text | mettle_types.CopyPayload.Erased(_) => ObjectLayout(16u64, 8u64),
            mettle_types.CopyPayload.Store(id) => try store_object_layout(store, id, span)
        },
        EffectPayload.Optional(inner) => match inner {
            mettle_types.CopyPayload.Scalar(scalar) => {
                let present(tagged) = scalar.hosted_layout().tagged_optional() else {
                    throw CheckError(CheckPhase.Type, span, "Optional size exceeds target address space")
                }
                tagged
            },
            mettle_types.CopyPayload.Product(target) => {
                let present(layout) = layouts[target.module_index][target.index].layout else {
                    throw CheckError(CheckPhase.Type, span, "optional payload must be sized")
                }
                let present(tagged) = layout.tagged_optional() else {
                    throw CheckError(CheckPhase.Type, span, "Optional size exceeds target address space")
                }
                tagged
            },
            mettle_types.CopyPayload.Enumeration(target) => {
                let layout = declarations[target.module_index].enumerations[target.index].representation.hosted_layout()
                let present(tagged) = layout.tagged_optional() else {
                    throw CheckError(CheckPhase.Type, span, "Optional size exceeds target address space")
                }
                tagged
            },
            mettle_types.CopyPayload.ReadProduct(_) | mettle_types.CopyPayload.ReadEnumeration(_) | mettle_types.CopyPayload.Callable(_) => ObjectLayout(16u64, 8u64),
            mettle_types.CopyPayload.Text | mettle_types.CopyPayload.Erased(_) => ObjectLayout(24u64, 8u64),
            mettle_types.CopyPayload.Store(id) => {
                let layout = try store_object_layout(store, id, span)
                let present(tagged) = layout.tagged_optional() else {
                    throw CheckError(CheckPhase.Type, span, "Optional size exceeds target address space")
                }
                tagged
            }
        },
        EffectPayload.Pointer(_) => ObjectLayout(8u64, 8u64),
        EffectPayload.BorrowedBytes | EffectPayload.ByteSlicePointer(_) => ObjectLayout(16u64, 8u64)
    }
}
