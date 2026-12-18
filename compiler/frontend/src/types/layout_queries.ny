import alloc.hash_map.Map;
import alloc.vec.{ List, with_capacity };
import core.iter.Iterator;
import nylon_foundation.Span;
import nylon_syntax.{ NodeKind, SyntaxNode };
import nylon_types.{ DataType, EffectPayload, FieldType, ObjectLayout, OutcomeType, Pointee, PointerAccess, ProductLayout, Scalar, SliceBacking };
import nylon_types.TypeIdentity;
import nylon_types.{ TypeId, TypeStore };
import super.super.{ Body, CheckError, CheckPhase, CheckReason, Context, Declarations, GenericArgument, GenericLayouts, LayoutValue, NominalType,
    ProductState, child, const_array_count, has_byte_tail, name, node, source_file, unsupported_reason };
import super.nominal_types.{ annotation_nominal, product_field_type, product_member, product_pointee, ref_cell_application };
import super.type_resolution.copy_payload_from_pointee;
import super.super.declaration.declaration_syntax.generic_parameter;
import super.super.generics.generic_bodies.body_helpers.{ generic_type_argument }
import super.super.resolution.intrinsics.unshadowed_core;
import super.super.generics.obligations.require_product_argument_bounds;
import super.type_resolution.copy_payload_copyable_resolved;

fn store_object_layout(read store: TypeStore, ty: TypeId, span: Span): ObjectLayout throws CheckError {
    if let present(sl) = nylon_types.store.layout.object_layout(store, ty) {
        return ObjectLayout(sl.size, sl.alignment)
    }
    if store.is_pointer(ty) || store.is_view(ty) {
        return ObjectLayout(16u64, 8u64)
    }
    throw CheckError(CheckPhase.Type, span, "unsized type has no static layout")
}

fn optional_payload_copyable(read declarations: List<Declarations>, read store: TypeStore, payload: nylon_types.CopyPayload): bool {
    copy_payload_copyable_resolved(declarations, store, payload)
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
            context.libraries, scope, base) else { throw unsupported_reason(base.span, CheckReason.UnsupportedGenericLayout) }
        let actuals = node(parsed, child(parsed, annotation, 1u32))
        let header = read context.declarations[origin.module_index].products[origin.index]
        if header.parameters.is_empty() || !header.regions.is_empty() { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericLayout) }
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
            let union_type = node(defined.syntax, header.declaration).kind.is(NodeKind.Union)
            let members = header.members
            for position in members.children.begin..members.children.end {
                let id = defined.syntax.children[position as usize]
                if let present(destructor) = header.destructor, destructor.index == id.index { continue }
                let member = node(defined.syntax, id)
                let (_, field, _) = try product_member(defined.bytes.as_slice(), defined.syntax, member)
                let (size, copyable) = if field.kind.is(NodeKind.TypePointer) {
                    let pointee = node(defined.syntax, child(defined.syntax, field, 0u32))
                    if pointee.kind.is(NodeKind.TypeApply) { throw unsupported_reason(pointee.span, CheckReason.UnsupportedGenericPointerLayout) }
                    let _ = try generic_layout_value(context, mut instances, origin.module_index, substitutions, pointee, depth + 1usize)
                    (ObjectLayout(8u64, 8u64), true)
                } else {
                    let value = try generic_layout_value(context, mut instances, origin.module_index, substitutions, field, depth + 1usize)
                    (value.layout, value.copyable)
                }
                if header.copyable && !copyable {
                    throw unsupported_reason(field.span, CheckReason.NonCopyGenericField)
                }
                if union_type {
                    let prior = layout.finish()
                    let widest = if prior.size > size.size { prior.size } else { size.size }
                    let alignment = if prior.alignment > size.alignment { prior.alignment } else { size.alignment }
                    layout = ProductLayout.new()
                    let present(_) = layout.append(ObjectLayout(widest, alignment)) else {
                        throw CheckError(CheckPhase.Type, field.span, "product size exceeds target address space")
                    }
                } else {
                    let present(_) = layout.append(size) else {
                        throw CheckError(CheckPhase.Type, field.span, "product size exceeds target address space")
                    }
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
        Pointee.Scalar(scalar) => ((0usize, scalar as usize, 0usize), FieldType.Store(DataType.from_scalar(scalar).id()), true),
        Pointee.Product(id) => ((1usize, id.module_index, id.index), FieldType.Store(context.types.store.product_data(id).id()),
            context.declarations[id.module_index].products[id.index].copyable),
        Pointee.Enumeration(id) => ((2usize, id.module_index, id.index), FieldType.Store(context.types.store.enumeration_data(id).id()),
            context.declarations[id.module_index].enumerations[id.index].copyable),
        Pointee.Array(array) => {
            let present(array_data) = context.types.store.find_array_data(array) else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedArrayLayout) }
            ((100usize, array.element as usize, array.count), FieldType.Store(array_data.id()), true)
        },
        Pointee.Store(id) => (pointee.identity_key(), FieldType.Store(id), context.types.store.is_copy(id)),
        other => {
            let payload = other.optional_payload().or_panic()
            let present(optional_data) = context.types.store.find_optional_data(payload) else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedOptionalType) }
            (other.identity_key(), FieldType.Store(optional_data.id()),
                optional_payload_copyable(context.declarations, context.types.store, payload))
        }
    }
    LayoutValue(key, try field_layout(context.layouts, context.declarations, context.types.store, field, annotation.span), copyable)
}

fn copy_payload_needs_drop(read declarations: List<Declarations>, read store: TypeStore, payload: nylon_types.CopyPayload): bool {
    match payload {
        nylon_types.CopyPayload.Product(p) => !declarations[p.module_index].products[p.index].copyable,
        nylon_types.CopyPayload.Enumeration(e) => !declarations[e.module_index].enumerations[e.index].copyable,
        nylon_types.CopyPayload.Store(id) => !store.is_copy(id),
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
    let id = field.id()
    let dt = DataType.Store(id)
    if let present((p, _)) = store.field_erased_mut_write_of(field) {
        return !declarations[p.module_index].products[p.index].copyable
    }
    if store.is_byte_tail_field(field) || store.is_mutable_region_bytes_field(field) ||
        store.field_region_product_of(field).is_present() || store.field_erased_pointer_of(field).is_present() ||
        store.field_slice_of(field).is_present() || store.text_backing_of(dt).is_present() ||
        store.byte_slice_pointer_of(dt).is_present() || store.callable_of(dt).is_present() ||
        store.array_of(dt).is_present() {
        return false
    }
    if let present(p) = store.product_of(dt) { return !declarations[p.module_index].products[p.index].copyable }
    if let present(e) = store.enumeration_of(dt) { return !declarations[e.module_index].enumerations[e.index].copyable }
    if let present(payload) = store.optional_payload_of(dt) { return !optional_payload_copyable(declarations, store, payload) }
    if let present(outcome) = store.outcome_of(dt) {
        return effect_payload_needs_drop(declarations, store, outcome.ok) || effect_payload_needs_drop(declarations, store, outcome.err)
    }
    !store.is_copy(id)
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
        if arguments.children.end - arguments.children.begin != 2u32 { throw unsupported_reason(current.span, CheckReason.InvalidOutcomeArguments) }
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
            return if let GenericArgument.Store(id) = context.type_arguments[index],
                let present(pt) = context.types.store.identity_pointee(TypeIdentity.Store(id)) {
                pointee_needs_drop(context.declarations, context.types.store, pt)
            } else { false }
        }
        if let present(subs) = context.declarations[context.owner.module_index].member_substitutions.get(context.owner.index),
            let present(ident) = subs.get(sp) {
            return if let present(pt) = context.types.store.identity_pointee(*ident) {
                pointee_needs_drop(context.declarations, context.types.store, pt)
            } else { false }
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
    match capture product_field_type(context.types.store, context.sources, context.declarations, context.mounts, context.libraries,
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
        throw unsupported_reason(argument.span, CheckReason.UnsupportedLayoutArgument)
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
                let arg = context.type_arguments[ti]
                let store = read context.types.store
                let layout = match arg {
                    GenericArgument.DirectCallback(_) => ObjectLayout(8u64, 8u64),
                    GenericArgument.Constant(_, _) => {
                        throw CheckError(CheckPhase.Type, annotation.span, "expected a type argument")
                    },
                    GenericArgument.Store(tid) => {
                        let ident = TypeIdentity.Store(tid)
                        if store.identity_is_text(ident) || store.identity_slice_element(ident).is_present() {
                            ObjectLayout(16u64, 8u64)
                        } else if store.identity_erased_shape(ident).is_present() {
                            if !dynamic_val { throw CheckError(CheckPhase.Type, annotation.span, "erased value has no static layout") }
                            ObjectLayout(0u64, 1u64)
                        } else if let present(cp) = store.identity_optional_payload(ident) {
                            try optional_payload_layout(context.layouts, context.declarations, store, cp, annotation.span)
                        } else if let present(pt) = store.identity_pointee(ident) {
                            match pt {
                                Pointee.Scalar(s) => s.hosted_layout(),
                                Pointee.Product(p) => {
                                    if let present(pl) = context.layouts[p.module_index][p.index].layout { pl }
                                    else if dynamic_val { ObjectLayout(0u64, 1u64) }
                                    else { throw CheckError(CheckPhase.Type, annotation.span, "unsized product has no static layout") }
                                },
                                Pointee.Enumeration(e) => {
                                    let en = read context.declarations[e.module_index].enumerations[e.index]
                                    if !en.has_payloads { en.representation.hosted_layout() }
                                    else if let present(el) = en.payload_layout { el }
                                    else if dynamic_val { ObjectLayout(0u64, 1u64) }
                                    else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedEnumerationLayout) }
                                },
                                Pointee.Store(id) => {
                                    if let present(sl) = nylon_types.store.layout.object_layout(store, id) {
                                        ObjectLayout(sl.size, sl.alignment)
                                    } else if dynamic_val { ObjectLayout(0u64, 1u64) }
                                    else { throw CheckError(CheckPhase.Type, annotation.span, "unsized type has no static layout") }
                                },
                                Pointee.Array(_) => try store_object_layout(store, tid, annotation.span),
                                other =>
                                    try optional_payload_layout(context.layouts, context.declarations, store, other.optional_payload().or_panic(), annotation.span)
                            }
                        } else {
                            if let present(sl) = nylon_types.store.layout.object_layout(store, tid) {
                                ObjectLayout(sl.size, sl.alignment)
                            } else if dynamic_val { ObjectLayout(0u64, 1u64) }
                            else { throw CheckError(CheckPhase.Type, annotation.span, "unsized type has no static layout") }
                        }
                    }
                }
                return present(if size { layout.size } else { layout.alignment })
            }
        }
        if let present(subs) = context.declarations[context.owner.module_index].member_substitutions.get(context.owner.index),
            let present(ident) = subs.get(sp) {
            let store = read context.types.store
            let layout = if store.identity_is_text(*ident) || store.identity_slice_element(*ident).is_present() || ident.is_unknown() {
                ObjectLayout(16u64, 8u64)
            } else if store.identity_erased_shape(*ident).is_present() {
                if !dynamic_val { throw CheckError(CheckPhase.Type, annotation.span, "erased value has no static layout") }
                ObjectLayout(0u64, 1u64)
            } else if let present(cp) = store.identity_optional_payload(*ident) {
                try optional_payload_layout(context.layouts, context.declarations, store, cp, annotation.span)
            } else if let present(pt) = store.identity_pointee(*ident) {
                match pt {
                    Pointee.Scalar(s) => s.hosted_layout(),
                    Pointee.Product(p) => {
                        if let present(pl) = context.layouts[p.module_index][p.index].layout { pl }
                        else if dynamic_val { ObjectLayout(0u64, 1u64) }
                        else { throw CheckError(CheckPhase.Type, annotation.span, "unsized product has no static layout") }
                    },
                    Pointee.Enumeration(e) => {
                        let en = read context.declarations[e.module_index].enumerations[e.index]
                        if !en.has_payloads { en.representation.hosted_layout() }
                        else if let present(el) = en.payload_layout { el }
                        else if dynamic_val { ObjectLayout(0u64, 1u64) }
                        else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedEnumerationLayout) }
                    },
                    Pointee.Store(tid) => {
                        if let present(sl) = nylon_types.store.layout.object_layout(store, tid) {
                            ObjectLayout(sl.size, sl.alignment)
                        } else if dynamic_val { ObjectLayout(0u64, 1u64) }
                        else { throw CheckError(CheckPhase.Type, annotation.span, "unsized type has no static layout") }
                    },
                    Pointee.Array(_) => try store_object_layout(store, ident.id(), annotation.span),
                    other => try optional_payload_layout(context.layouts, context.declarations, store, other.optional_payload().or_panic(), annotation.span)
                }
            } else {
                let tid = ident.id()
                if let present(sl) = nylon_types.store.layout.object_layout(store, tid) {
                    ObjectLayout(sl.size, sl.alignment)
                } else if dynamic_val { ObjectLayout(0u64, 1u64) }
                else { throw CheckError(CheckPhase.Type, annotation.span, "unsized type has no static layout") }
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
                    let store = read context.types.store
                    let (lay, cop) = match arg {
                        GenericArgument.DirectCallback(_) => (ObjectLayout(8u64, 8u64), true),
                        GenericArgument.Constant(_, _) => {
                            throw CheckError(CheckPhase.Type, annotation.span, "expected a type argument")
                        },
                        GenericArgument.Store(tid) => {
                            let ident = TypeIdentity.Store(tid)
                            if store.identity_erased_shape(ident).is_present() {
                                throw unsupported_reason(annotation.span, CheckReason.UnsupportedErasedLayout)
                            } else if store.identity_is_text(ident) || store.identity_slice_element(ident).is_present() {
                                (ObjectLayout(16u64, 8u64), true)
                            } else if let present(cp) = store.identity_optional_payload(ident) {
                                (try optional_payload_layout(context.layouts, context.declarations, store, cp, annotation.span),
                                    optional_payload_copyable(context.declarations, store, cp))
                            } else if let present(pt) = store.identity_pointee(ident) {
                                match pt {
                                    Pointee.Scalar(s) => (s.hosted_layout(), true),
                                    Pointee.Product(p) => {
                                        let present(pl) = context.layouts[p.module_index][p.index].layout else {
                                            throw CheckError(CheckPhase.Type, annotation.span, "unsized product has no static layout")
                                        }
                                        (pl, context.declarations[p.module_index].products[p.index].copyable)
                                    },
                                    Pointee.Enumeration(e) => {
                                        let en = read context.declarations[e.module_index].enumerations[e.index]
                                        let lay = if !en.has_payloads { en.representation.hosted_layout() } else {
                                            let present(el) = en.payload_layout else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedEnumerationLayout) }
                                            el
                                        }
                                        (lay, en.copyable)
                                    },
                                    Pointee.Store(id) => {
                                        let lay = try store_object_layout(store, id, annotation.span)
                                        (lay, store.is_copy(id))
                                    },
                                    Pointee.Array(_) => (try store_object_layout(store, tid, annotation.span), true),
                                    other => {
                                        let payload = other.optional_payload().or_panic()
                                        (try optional_payload_layout(context.layouts, context.declarations, store, payload, annotation.span),
                                            optional_payload_copyable(context.declarations, store, payload))
                                    }
                                }
                            } else {
                                let present(sl) = nylon_types.store.layout.object_layout(store, tid) else {
                                    throw CheckError(CheckPhase.Type, annotation.span, "unsized type has no static layout")
                                }
                                (ObjectLayout(sl.size, sl.alignment), store.is_copy(tid))
                            }
                        }
                    }
                    let _ = bindings.insert(signature.names[ti].as_slice().to_vec(), LayoutValue(arg.key(), lay, cop))
                }
                }
            }
            if let present(subs) = context.declarations[context.owner.module_index].member_substitutions.get(context.owner.index) {
                let store = read context.types.store
                for entry in subs {
                    if bindings.contains_key(entry.key) { continue }
                    let (key, lay, cop) = if let present(cp) = store.identity_optional_payload(entry.value) {
                        (entry.value.key(), try optional_payload_layout(context.layouts, context.declarations, store, cp, annotation.span),
                            optional_payload_copyable(context.declarations, store, cp))
                    } else if let present(pt) = store.identity_pointee(entry.value) {
                        match pt {
                            Pointee.Scalar(s) => ((0usize, 0usize, s as u32 as usize), s.hosted_layout(), true),
                            Pointee.Product(p) => {
                                let present(pl) = context.layouts[p.module_index][p.index].layout else {
                                    throw CheckError(CheckPhase.Type, annotation.span, "unsized product has no static layout")
                                }
                                ((1usize, p.module_index, p.index), pl, context.declarations[p.module_index].products[p.index].copyable)
                            },
                            Pointee.Enumeration(e) => {
                                let en = read context.declarations[e.module_index].enumerations[e.index]
                                let lay = if !en.has_payloads { en.representation.hosted_layout() } else {
                                    let present(el) = en.payload_layout else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedEnumerationLayout) }
                                    el
                                }
                                ((2usize, e.module_index, e.index), lay, en.copyable)
                            },
                            Pointee.Store(tid) => {
                                let lay = try store_object_layout(store, tid, annotation.span)
                                (entry.value.key(), lay, store.is_copy(tid))
                            },
                            Pointee.Array(_) => (entry.value.key(), try store_object_layout(store, entry.value.id(), annotation.span), true),
                            other => {
                                let payload = other.optional_payload().or_panic()
                                (entry.value.key(), try optional_payload_layout(context.layouts, context.declarations, store, payload, annotation.span),
                                    optional_payload_copyable(context.declarations, store, payload))
                            }
                        }
                    } else { ((4usize, 0usize, 0usize), ObjectLayout(16u64, 8u64), true) }
                    let _ = bindings.insert(entry.key.as_slice().to_vec(), LayoutValue(key, lay, cop))
                }
            }
            let value = try generic_layout_value(context, mut instances, context.owner.module_index, bindings, annotation, 0usize)
            return present(if size { value.layout.size } else { value.layout.alignment })
        }
        let Pointee.Product(id) = try product_pointee(context.sources, context.declarations, context.mounts, context.libraries,
            context.owner.module_index, none, callee) else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedRegionLayout) }
        let count = context.declarations[id.module_index].products[id.index].regions.len()
        if count == 0usize { throw unsupported_reason(annotation.span, CheckReason.UnsupportedRegionLayout) }
        if arguments.children.end - arguments.children.begin != count as u32 {
            throw CheckError(CheckPhase.Type, arguments.span, "generic argument count does not match its region parameters")
        }
        for position in arguments.children.begin..arguments.children.end {
            let actual = node(parsed, parsed.children[position as usize])
            if !actual.kind.is(NodeKind.TypeRegionArgument) || actual.children.end - actual.children.begin != 1u32 {
                throw unsupported_reason(actual.span, CheckReason.UnsupportedRegionLayout)
            }
            let source = node(parsed, child(parsed, actual, 0u32)).span
            if read bytes[source.begin as usize..source.end as usize] != b"static" { throw unsupported_reason(source, CheckReason.UnsupportedRegionLayout) }
        }
        FieldType.Store(context.types.store.product_data(id).id())
    } else {
        match capture product_field_type(context.types.store, context.sources, context.declarations, context.mounts, context.libraries,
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
    let id = field_type.id()
    let dt = DataType.Store(id)
    if let present(scalar) = dt.scalar() { return scalar.hosted_layout() }
    if store.is_unresolved_none(id) { return ObjectLayout(16u64, 8u64) }
    if let present(array) = store.array_of(dt) {
        let present(layout) = array.hosted_layout() else {
            throw CheckError(CheckPhase.Type, span, "array size exceeds target address space")
        }
        return layout
    }
    if store.callable_of(dt).is_present() { return ObjectLayout(8u64, 8u64) }
    if let present((target, access)) = store.product_place(dt) {
        return match access {
            PointerAccess.Mut => ObjectLayout(8u64, 8u64),
            PointerAccess.Read => if has_byte_tail(store, layouts[target.module_index][target.index]) { ObjectLayout(16u64, 8u64) }
                else { ObjectLayout(8u64, 8u64) }
        }
    }
    if let present((target, _, access)) = store.field_region_product_of(field_type) {
        return match access {
            PointerAccess.Mut => ObjectLayout(8u64, 8u64),
            PointerAccess.Read => if has_byte_tail(store, layouts[target.module_index][target.index]) { ObjectLayout(16u64, 8u64) }
                else { ObjectLayout(8u64, 8u64) }
        }
    }
    if store.text_backing_of(dt).is_present() || store.tracked_slice_of(dt).is_present() ||
        store.mutable_bytes_of(dt).is_present() || store.read_byte_product_of(dt).is_present() ||
        store.exclusive_byte_descriptor_of(dt).is_present() ||
        store.field_slice_of(field_type).is_present() ||
        store.is_mutable_region_bytes_field(field_type) || store.byte_slice_pointer_of(dt).is_present() ||
        store.field_erased_pointer_of(field_type).is_present() {
        return ObjectLayout(16u64, 8u64)
    }
    if let present((target, _)) = store.region_product_of(dt) {
        let present(layout) = layouts[target.module_index][target.index].layout else {
            throw CheckError(CheckPhase.Type, span, "unsized product has no static layout")
        }
        return layout
    }
    if let present(target) = store.enumeration_of(dt) {
        let item = read declarations[target.module_index].enumerations[target.index]
        if !item.has_payloads { return item.representation.hosted_layout() }
        let present(layout) = item.payload_layout else { throw unsupported_reason(span, CheckReason.UnsupportedEnumerationLayout) }
        return layout
    }
    if let present(target) = store.product_of(dt) {
        let present(layout) = layouts[target.module_index][target.index].layout else {
            throw CheckError(CheckPhase.Type, span, "unsized product has no static layout")
        }
        return layout
    }
    if let present((target, _)) = store.field_erased_mut_write_of(field_type) {
        let present(layout) = layouts[target.module_index][target.index].layout else {
            throw CheckError(CheckPhase.Type, span, "unsized product has no static layout")
        }
        return layout
    }
    if store.is_byte_tail_field(field_type) {
        throw CheckError(CheckPhase.Type, span, "unsized byte slice has no static layout")
    }
    if let present(payload) = store.optional_payload_of(dt) {
        return try optional_payload_layout(layouts, declarations, store, payload, span)
    }
    if let present(outcome) = store.outcome_of(dt) {
        return try outcome_layout(layouts, declarations, store, outcome, span)
    }
    if let present(pointer) = store.thin_pointer_parts(id),
        let Pointee.Product(target) = pointer.pointee,
        has_byte_tail(store, layouts[target.module_index][target.index]) {
        return ObjectLayout(16u64, 8u64)
    }
    try store_object_layout(store, id, span)
}

internal fn optional_payload_layout(read layouts: List<List<ProductState>>, read declarations: List<Declarations>,
    read store: TypeStore, payload: nylon_types.CopyPayload, span: Span): ObjectLayout throws CheckError {
    let data = match payload {
        nylon_types.CopyPayload.Scalar(scalar) => scalar.hosted_layout(),
        nylon_types.CopyPayload.Enumeration(target) => {
            let item = read declarations[target.module_index].enumerations[target.index]
            if !item.has_payloads { item.representation.hosted_layout() }
            else {
                let present(layout) = item.payload_layout else {
                    throw CheckError(CheckPhase.Type, span, "optional payload must be sized")
                }
                layout
            }
        },
        nylon_types.CopyPayload.Product(target) => {
            let present(layout) = layouts[target.module_index][target.index].layout else {
                throw CheckError(CheckPhase.Type, span, "optional payload must be sized")
            }
            layout
        },
        nylon_types.CopyPayload.ReadProduct(_) | nylon_types.CopyPayload.ReadEnumeration(_) => ObjectLayout(8u64, 8u64),
        nylon_types.CopyPayload.Callable(_) => ObjectLayout(8u64, 8u64),
        nylon_types.CopyPayload.Text | nylon_types.CopyPayload.Erased(_) => ObjectLayout(16u64, 8u64),
        nylon_types.CopyPayload.Store(inner_id) => try store_object_layout(store, inner_id, span)
    }
    let present(tagged) = data.tagged_optional() else {
        throw CheckError(CheckPhase.Type, span, "Optional size exceeds target address space")
    }
    tagged
}

internal fn outcome_layout(read layouts: List<List<ProductState>>, read declarations: List<Declarations>,
    read store: TypeStore, outcome: nylon_types.OutcomeType, span: Span): ObjectLayout throws CheckError {
    let ok = try effect_payload_layout(layouts, declarations, store, outcome.ok, span)
    let err = try effect_payload_layout(layouts, declarations, store, outcome.err, span)
    let present(tagged) = ok.tagged_outcome(err) else {
        throw CheckError(CheckPhase.Type, span, "Outcome size exceeds target address space")
    }
    tagged
}

fn effect_payload_layout(read layouts: List<List<ProductState>>, read declarations: List<Declarations>,
    read store: TypeStore, payload: EffectPayload, span: Span): ObjectLayout throws CheckError {
    match payload {
        EffectPayload.Value(inner) => match inner {
            nylon_types.CopyPayload.Scalar(scalar) => scalar.hosted_layout(),
            nylon_types.CopyPayload.Product(target) | nylon_types.CopyPayload.ReadProduct(target) => {
                let present(layout) = layouts[target.module_index][target.index].layout else {
                    throw CheckError(CheckPhase.Type, span, "Outcome payload must be sized")
                }
                layout
            },
            nylon_types.CopyPayload.Enumeration(target) | nylon_types.CopyPayload.ReadEnumeration(target) => {
                let item = read declarations[target.module_index].enumerations[target.index]
                if !item.has_payloads { item.representation.hosted_layout() }
                else {
                    let present(layout) = item.payload_layout else { throw unsupported_reason(span, CheckReason.UnsupportedEnumerationLayout) }
                    layout
                }
            },
            nylon_types.CopyPayload.Callable(_) => ObjectLayout(8u64, 8u64),
            nylon_types.CopyPayload.Text | nylon_types.CopyPayload.Erased(_) => ObjectLayout(16u64, 8u64),
            nylon_types.CopyPayload.Store(id) => try store_object_layout(store, id, span)
        },
        EffectPayload.Optional(inner) => match inner {
            nylon_types.CopyPayload.Scalar(scalar) => {
                let present(tagged) = scalar.hosted_layout().tagged_optional() else {
                    throw CheckError(CheckPhase.Type, span, "Optional size exceeds target address space")
                }
                tagged
            },
            nylon_types.CopyPayload.Product(target) => {
                let present(layout) = layouts[target.module_index][target.index].layout else {
                    throw CheckError(CheckPhase.Type, span, "optional payload must be sized")
                }
                let present(tagged) = layout.tagged_optional() else {
                    throw CheckError(CheckPhase.Type, span, "Optional size exceeds target address space")
                }
                tagged
            },
            nylon_types.CopyPayload.Enumeration(target) => {
                let layout = declarations[target.module_index].enumerations[target.index].representation.hosted_layout()
                let present(tagged) = layout.tagged_optional() else {
                    throw CheckError(CheckPhase.Type, span, "Optional size exceeds target address space")
                }
                tagged
            },
            nylon_types.CopyPayload.ReadProduct(_) | nylon_types.CopyPayload.ReadEnumeration(_) | nylon_types.CopyPayload.Callable(_) => ObjectLayout(16u64, 8u64),
            nylon_types.CopyPayload.Text | nylon_types.CopyPayload.Erased(_) => ObjectLayout(24u64, 8u64),
            nylon_types.CopyPayload.Store(id) => {
                let layout = try store_object_layout(store, id, span)
                let present(tagged) = layout.tagged_optional() else {
                    throw CheckError(CheckPhase.Type, span, "Optional size exceeds target address space")
                }
                tagged
            }
        },
        EffectPayload.BorrowedBytes | EffectPayload.ByteSlicePointer(_) => ObjectLayout(16u64, 8u64)
    }
}
