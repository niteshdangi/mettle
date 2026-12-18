import alloc.hash_map.{ Map }
import alloc.vec.{ List, with_capacity }
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode }
import nylon_types.{ DataType, EnumId, ProductId, Scalar, ScalarArray, SliceElement }
import super.super.super.{ CallbackBound, CallbackOutput, CheckError, CheckPhase, CheckReason, GenericBounds, ConstParameter, GenericObligations, GenericSignature, GenericType, child, name, node, primitive_scalar }
import super.super.super.syntax_access.unsupported_reason
import super.super.super.types.nominal_types.{ byte_slice_annotation, single_read_payload }
import super.super.super.declaration.declaration_syntax.{ contains_generic_parameter, dependent_pointer, generic_parameter, parameter_annotation }
import super.super.super.checking.store_support.{ scalar_to_store, store_scalar }
import super.body_helpers.{ const_array_type, generic_region, generic_type_argument }

pub parent fn gt_is_never(value: GenericType): bool {
    if let GenericType.Store(tid) = value { tid.same(nylon_types.store.records.TypeId.never()) } else { false }
}

pub parent fn gt_scalar(value: GenericType): Scalar? {
    if let GenericType.Store(tid) = value { store_scalar(tid) } else { none }
}

pub parent fn gt_product(read store: nylon_types.TypeStore, value: GenericType): ProductId? {
    if let GenericType.Store(tid) = value { store.product_of(DataType.Store(tid)) } else { none }
}

pub parent fn gt_read_product(read store: nylon_types.TypeStore, value: GenericType): ProductId? {
    let GenericType.Store(tid) = value else { return none }
    let dt = DataType.Store(tid)
    if let present(p) = store.read_product_place(dt) { return present(p) }
    store.read_byte_product_of(dt)
}

pub parent fn gt_any_product(read store: nylon_types.TypeStore, value: GenericType): ProductId? {
    if let GenericType.BorrowedProduct(p, _) = value { return present(p) }
    let GenericType.Store(tid) = value else { return none }
    let dt = DataType.Store(tid)
    if let present(p) = store.product_or_place(dt) { return present(p) }
    if let present((p, _)) = store.region_product_of(dt) { return present(p) }
    store.read_byte_product_of(dt)
}

pub parent fn gt_mut_product(read store: nylon_types.TypeStore, value: GenericType): ProductId? {
    if let GenericType.Store(tid) = value { store.mut_product_place(DataType.Store(tid)) } else { none }
}

pub parent fn gt_mut_scalar(read store: nylon_types.TypeStore, value: GenericType): Scalar? {
    if let GenericType.Store(tid) = value { store.mut_scalar_place(DataType.Store(tid)) } else { none }
}

pub parent fn gt_enum(read store: nylon_types.TypeStore, value: GenericType): EnumId? {
    if let GenericType.Store(tid) = value { store.enumeration_of(DataType.Store(tid)) } else { none }
}

pub parent fn gt_optional(read store: nylon_types.TypeStore, value: GenericType): nylon_types.CopyPayload? {
    if let GenericType.Store(tid) = value { store.optional_payload_of(DataType.Store(tid)) } else { none }
}

pub parent fn gt_is_text(read store: nylon_types.TypeStore, value: GenericType): bool {
    if let GenericType.Store(tid) = value { store.is_text_data(DataType.Store(tid)) } else { false }
}

pub parent fn gt_is_bytes(read store: nylon_types.TypeStore, value: GenericType): bool {
    if let GenericType.Store(tid) = value,
        let present((SliceElement.Byte, _)) = store.tracked_slice_of(DataType.Store(tid)) { true } else { false }
}

pub parent fn gt_slice_element(read store: nylon_types.TypeStore, value: GenericType): SliceElement? {
    if let GenericType.Store(tid) = value,
        let present((se, _)) = store.tracked_slice_of(DataType.Store(tid)) { present(se) } else { none }
}

pub parent fn gt_array(read store: nylon_types.TypeStore, value: GenericType): ScalarArray? {
    if let GenericType.FixedArray(array) = value { return present(array) }
    if let GenericType.Store(tid) = value { store.array_of(DataType.Store(tid)) } else { none }
}

internal fn generic_signature(mut store: nylon_types.TypeStore, read bytes: [u8], read parsed: Parsed, generics: SyntaxNode,
    read parameters: List<NodeId>, result: NodeId, error: NodeId?, constant: bool,
    constraints: NodeId? = none): GenericSignature throws CheckError {
    var regions = List<List<u8>>()
    var names = List<List<u8>>()
    var bounds = List<GenericBounds>()
    var const_parameters = Map<usize, ConstParameter>()
    for at in generics.children.begin..generics.children.end {
        let parameter = node(parsed, parsed.children[at as usize])
        let count = parameter.children.end - parameter.children.begin
        let identifier = try name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32)))
        if let present(operation) = parameter.operation {
            let marker = parsed.tokens[operation as usize].span
            let word = read bytes[marker.begin as usize..marker.end as usize]
            if word == b"region" {
                if count != 1u32 { throw unsupported_reason(parameter.span, CheckReason.UnsupportedGenericSignature) }
                for existing in regions.as_slice() {
                    if existing.as_slice() == identifier.as_slice() {
                        throw CheckError(CheckPhase.Name, parameter.span, "duplicate region parameter")
                    }
                }
                regions.push(take identifier)
                continue
            } else if word == b"const" {
                if count < 2u32 || count > 3u32 { throw unsupported_reason(parameter.span, CheckReason.UnsupportedGenericSignature) }
                let annotation = node(parsed, child(parsed, parameter, 1u32))
                let present(scalar) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]) else {
                    throw CheckError(CheckPhase.Type, parameter.span, "const parameter requires a supported scalar type")
                }
                if scalar.integer_width() == 0u32 && !scalar.is(Scalar.Bool) && !scalar.is(Scalar.Char) {
                    throw CheckError(CheckPhase.Type, parameter.span, "const parameter requires a supported scalar type")
                }
                for existing in names.as_slice() {
                    if existing.as_slice() == identifier.as_slice() {
                        throw CheckError(CheckPhase.Name, parameter.span, "duplicate generic parameter")
                    }
                }
                let _ = const_parameters.insert(names.len(), ConstParameter(scalar,
                    if count == 3u32 { present(child(parsed, parameter, 2u32)) } else { none }))
                names.push(take identifier)
                bounds.push(GenericBounds(none, false, GenericObligations.Unresolved(List<NodeId>()), none, false, false, false, false, false, false))
                continue
            } else { throw unsupported_reason(parameter.span, CheckReason.UnsupportedGenericSignature) }
        }
        if count > 2u32 { throw unsupported_reason(parameter.span, CheckReason.UnsupportedGenericSignature) }
        for existing in names.as_slice() {
            if existing.as_slice() == identifier.as_slice() {
                throw CheckError(CheckPhase.Name, parameter.span, "duplicate type parameter")
            }
        }
        names.push(take identifier)
        var static_bound: NodeId? = none
        var unsized = false
        var nominal = List<NodeId>()
        var callback: CallbackBound? = none
        var copyable = false
        var transferable = false
        var shareable = false
        var thin = false
        var unpin = false
        var freeze = false
        if count == 2u32 {
            let list = node(parsed, child(parsed, parameter, 1u32))
            if !list.kind.is(NodeKind.Bounds) { throw unsupported_reason(list.span, CheckReason.UnsupportedGenericBounds) }
            for position in list.children.begin..list.children.end {
                let id = parsed.children[position as usize]
                let raw_bound = node(parsed, id)
                let bound = if raw_bound.kind.is(NodeKind.TypeFor) && raw_bound.children.end > raw_bound.children.begin {
                    node(parsed, child(parsed, raw_bound, raw_bound.children.end - raw_bound.children.begin - 1u32))
                } else { raw_bound }
                if bound.kind.is(NodeKind.TypeCallable) {
                    let arity = bound.children.end - bound.children.begin
                    if callback.is_present() || arity < 2u32 { throw unsupported_reason(bound.span, CheckReason.UnsupportedGenericCallable) }
                    var taking = false
                    var mutable = false
                    var cursor = 0u32
                    while cursor < arity {
                        let part = node(parsed, child(parsed, bound, cursor))
                        if part.kind.is(NodeKind.TypeBinders) {
                            cursor += 1u32
                            continue
                        }
                        if part.kind.is(NodeKind.TypeModifier) || part.kind.is(NodeKind.Modifier) {
                            let word = read bytes[part.span.begin as usize..part.span.end as usize]
                            if word == b"take" { taking = true }
                            else if word == b"mut" { mutable = true }
                            else if word != b"unsafe" && word != b"async" && word != b"extern" { throw unsupported_reason(part.span, CheckReason.UnsupportedGenericCallable) }
                            cursor += 1u32
                            continue
                        }
                        break
                    }
                    if cursor + 2u32 > arity { throw unsupported_reason(bound.span, CheckReason.UnsupportedGenericCallable) }
                    let inputs_id = child(parsed, bound, cursor)
                    let inputs = node(parsed, inputs_id)
                    let output_id = child(parsed, bound, cursor + 1u32)
                    let output = node(parsed, output_id)
                    if !inputs.kind.is(NodeKind.TypeParameters) {
                        throw unsupported_reason(bound.span, CheckReason.UnsupportedGenericCallable)
                    }
                    let result = if let present(slot) = try generic_parameter(bytes, parsed, output, names) {
                        if slot >= bounds.len() || bounds[slot].callback.is_present() || bounds[slot].unsized {
                            throw unsupported_reason(output.span, CheckReason.UnsupportedGenericCallable)
                        }
                        CallbackOutput.Parameter(slot)
                    } else if let present(scalar) = primitive_scalar(read bytes[output.span.begin as usize..output.span.end as usize]) {
                        CallbackOutput.Scalar(scalar)
                    } else {
                        CallbackOutput.Deferred(output_id)
                    }
                    callback = present(CallbackBound(inputs_id, result, taking, mutable))
                    continue
                }
                if !bound.kind.is(NodeKind.TypeName) && !bound.kind.is(NodeKind.TypeApply) {
                    throw unsupported_reason(bound.span, CheckReason.UnsupportedGenericBounds)
                }
                let spelling = read bytes[bound.span.begin as usize..bound.span.end as usize]
                if spelling == b"Static" { static_bound = present(id) }
                else if spelling == b"unsized" { unsized = true }
                else if spelling == b"Transferable" { transferable = true }
                else if spelling == b"Shareable" { shareable = true }
                else if spelling == b"Thin" { thin = true }
                else if spelling == b"Unpin" || spelling == b"core.marker.Unpin" { unpin = true }
                else if spelling == b"Freeze" { freeze = true }
                else if spelling == b"Copy" { copyable = true; nominal.push(id) }
                else { nominal.push(id) }
            }
        }
        if callback.is_present() && unsized {
            throw unsupported_reason(parameter.span, CheckReason.UnsupportedGenericCallable)
        }
        bounds.push(GenericBounds(static_bound, unsized, GenericObligations.Unresolved(take nominal), callback, copyable, transferable, shareable, thin, unpin, freeze))
    }
    if names.is_empty() { throw unsupported_reason(generics.span, CheckReason.UnsupportedGenericSignature) }
    if let present(where_id) = constraints {
        let clause = node(parsed, where_id)
        for at in clause.children.begin..clause.children.end {
            let entry = node(parsed, parsed.children[at as usize])
            if !entry.kind.is(NodeKind.Constraint) || entry.children.end - entry.children.begin != 2u32 {
                throw unsupported_reason(entry.span, CheckReason.UnsupportedGenericBounds)
            }
            let subject = node(parsed, child(parsed, entry, 0u32))
            if subject.kind.is(NodeKind.Modifier) { continue }
            let list = node(parsed, child(parsed, entry, 1u32))
            if !list.kind.is(NodeKind.Bounds) { continue }
            if let present(slot) = try generic_parameter(bytes, parsed, subject, names) {
                for position in list.children.begin..list.children.end {
                    let id = parsed.children[position as usize]
                    let bound = node(parsed, id)
                    let spelling = read bytes[bound.span.begin as usize..bound.span.end as usize]
                    if spelling == b"Static" { bounds[slot].static_bound = present(id) }
                    else if spelling == b"unsized" { bounds[slot].unsized = true }
                    else if spelling == b"Transferable" { bounds[slot].transferable = true }
                    else if spelling == b"Shareable" { bounds[slot].shareable = true }
                    else if spelling == b"Thin" { bounds[slot].thin = true }
                    else if spelling == b"Unpin" || spelling == b"core.marker.Unpin" { bounds[slot].unpin = true }
                    else if spelling == b"Freeze" { bounds[slot].freeze = true }
                    else {
                        if spelling == b"Copy" { bounds[slot].copyable = true }
                        let existing = core.mem.replace(mut bounds[slot].nominal, GenericObligations.Unresolved(List<NodeId>()))
                        bounds[slot].nominal = match take existing {
                            GenericObligations.Unresolved(nominal) => {
                                var list = take nominal
                                list.push(id)
                                GenericObligations.Unresolved(take list)
                            },
                            other => take other
                        }
                    }
                }
            }
        }
    }
    var types = with_capacity<GenericType>(parameters.len())
    var takes = with_capacity<bool>(parameters.len())
    for id in parameters.as_slice() {
        let parameter = node(parsed, id)
        let offset = parameter_annotation(parsed, parameter)
        let annotation_id = child(parsed, parameter, offset)
        let annotation = node(parsed, annotation_id)
        if offset == 2u32 {
            types.push(GenericType.DeferredFormatParameter(annotation_id, node(parsed, child(parsed, parameter, 0u32)).span))
            takes.push(false)
            continue
        }
        if annotation.kind.is(NodeKind.TypeSources) && annotation.children.end - annotation.children.begin == 2u32,
            let present(mode) = parameter.operation {
            let access = parsed.tokens[mode as usize].span
            let view = node(parsed, child(parsed, annotation, 0u32))
            if read bytes[access.begin as usize..access.end as usize] == b"read" &&
                view.kind.is(NodeKind.TypeSlice) && view.children.end - view.children.begin == 1u32 {
                let element = node(parsed, child(parsed, view, 0u32))
                let present(slot) = try generic_parameter(bytes, parsed, element, names) else { throw unsupported_reason(element.span, CheckReason.UnsupportedGenericSliceArgument) }
                if bounds[slot].unsized {
                    throw CheckError(CheckPhase.Type, element.span, "slice element requires a sized type")
                }
                let origin = node(parsed, child(parsed, annotation, 1u32))
                let region_slot = try generic_region(bytes, parsed, origin, regions)
                types.push(GenericType.Store(store.read_slice_generic_param(slot, region_slot)))
                takes.push(false)
                continue
            }
            if read bytes[access.begin as usize..access.end as usize] == b"read",
                let present(slot) = try generic_parameter(bytes, parsed, view, names) {
                types.push(GenericType.Store(store.read_generic_param(slot)))
                takes.push(false)
                continue
            }
            if read bytes[access.begin as usize..access.end as usize] == b"mut",
                let present(slot) = try generic_parameter(bytes, parsed, view, names) {
                types.push(GenericType.Store(store.mut_generic_param(slot)))
                takes.push(false)
                continue
            }
        }
        if let present(mode) = parameter.operation, byte_slice_annotation(bytes, parsed, annotation) {
            let access = parsed.tokens[mode as usize].span
            if read bytes[access.begin as usize..access.end as usize] == b"read" {
                types.push(GenericType.DeferredParameter(annotation_id, true))
                takes.push(false)
                continue
            }
        }
        var ty = if let present((element, slot)) = try const_array_type(bytes, parsed, annotation, names, const_parameters) {
            GenericType.ConstArray(element, slot, 0u8)
        } else if annotation.kind.is(NodeKind.TypeOutcome) {
            let arguments = node(parsed, child(parsed, annotation, 1u32))
            if arguments.children.end - arguments.children.begin != 2u32 { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericTypeArgument) }
            let ok = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
            let present(slot) = try generic_parameter(bytes, parsed, ok, names) else { throw unsupported_reason(ok.span, CheckReason.UnsupportedGenericTypeArgument) }
            if bounds[slot].unsized {
                throw CheckError(CheckPhase.Type, ok.span, "Outcome payload requires a sized type")
            }
            let err_argument = child(parsed, arguments, 1u32)
            let err = try generic_type_argument(parsed, err_argument)
            if (try generic_parameter(bytes, parsed, err, names)).is_present() { throw unsupported_reason(err.span, CheckReason.UnsupportedGenericTypeArgument) }
            GenericType.DeferredOutcome(slot, child(parsed, node(parsed, err_argument), 0u32))
        } else if let present(slot) = try generic_parameter(bytes, parsed, annotation, names) {
            GenericType.Store(store.generic_param(slot))
        } else if let present(pointer) = try dependent_pointer(mut store, bytes, parsed, annotation, names) {
            pointer
        } else if let present(scalar) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]) {
            GenericType.Store(scalar_to_store(scalar))
        } else if annotation.kind.is(NodeKind.TypeName) || annotation.kind.is(NodeKind.TypePointer) ||
            annotation.kind.is(NodeKind.TypeApply) || annotation.kind.is(NodeKind.TypeOptional) ||
            annotation.kind.is(NodeKind.TypeTuple) || annotation.kind.is(NodeKind.TypeSources) ||
            annotation.kind.is(NodeKind.TypeErased) || annotation.kind.is(NodeKind.TypeOwner) ||
            annotation.kind.is(NodeKind.TypePinned) ||
            annotation.kind.is(NodeKind.TypeSlice) || annotation.kind.is(NodeKind.TypeArray) ||
            annotation.kind.is(NodeKind.TypeGroup) || annotation.kind.is(NodeKind.TypeBorrow) ||
            annotation.kind.is(NodeKind.TypeProjection) {
            GenericType.DeferredParameter(annotation_id, false)
        } else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericArgument) }
        var owned = false
        if let present(mode) = parameter.operation {
            let span = parsed.tokens[mode as usize].span
            let access = read bytes[span.begin as usize..span.end as usize]
            owned = access == b"take"
            if access == b"read" {
                ty = match ty {
                    GenericType.Store(tid) => {
                        if let present(index) = store.generic_param_slot(tid) {
                            GenericType.Store(store.read_generic_param(index))
                        } else {
                            // `read value: i32` beside type parameters resolves like a read of a scalar alias.
                            let present(scalar) = store_scalar(tid) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericArgument) }
                            if !scalar.has_scalar_storage() { throw unsupported_reason(span, CheckReason.UnsupportedGenericArgument) }
                            GenericType.DeferredParameter(annotation_id, true)
                        }
                    },
                    GenericType.ConstArray(element, slot, _) => GenericType.ConstArray(element, slot, 1u8),
                    GenericType.DeferredParameter(annotation, _) => GenericType.DeferredParameter(annotation, true),
                    _ => { throw unsupported_reason(span, CheckReason.UnsupportedGenericArgument) }
                }
            }
            else if access == b"mut" && (annotation.kind.is(NodeKind.TypeName) || annotation.kind.is(NodeKind.TypeApply) ||
                annotation.kind.is(NodeKind.TypeSources) || annotation.kind.is(NodeKind.TypeErased) ||
                annotation.kind.is(NodeKind.TypeOwner) || annotation.kind.is(NodeKind.TypePinned) ||
                annotation.kind.is(NodeKind.TypeSlice) || annotation.kind.is(NodeKind.TypeArray)) {
                ty = match ty {
                    GenericType.ConstArray(element, slot, _) => GenericType.ConstArray(element, slot, 2u8),
                    GenericType.Store(tid) => {
                        if let present(index) = store.generic_param_slot(tid) {
                            GenericType.Store(store.mut_generic_param(index))
                        } else {
                            let present(scalar) = store_scalar(tid) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericArgument) }
                            if !scalar.has_scalar_storage() { throw unsupported_reason(span, CheckReason.UnsupportedGenericArgument) }
                            GenericType.DeferredMutParameter(annotation_id)
                        }
                    },
                    GenericType.DeferredParameter(id, _) => GenericType.DeferredMutParameter(id),
                    _ => { throw unsupported_reason(span, CheckReason.UnsupportedGenericArgument) }
                }
            }
            else if !owned { throw unsupported_reason(span, CheckReason.UnsupportedGenericArgument) }
        }
        if let GenericType.Store(tid) = ty, let present(index) = store.generic_param_slot(tid), bounds[index].unsized {
            throw CheckError(CheckPhase.Type, annotation.span, "by-value parameter requires a sized type")
        }
        if let present(slot) = try generic_parameter(bytes, parsed, annotation, names),
            let present(callback) = bounds[slot].callback {
            let borrowed_callback = if let GenericType.Store(tid) = ty {
                store.mut_generic_param_slot(tid).is_present() || store.read_generic_param_slot(tid).is_present()
            } else { false }
            if (!owned && !borrowed_callback) || constant { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericCallable) }
            ty = GenericType.DirectCallback(slot, callback)
        }
        if let GenericType.DeferredOutcome(_, _) = ty, !owned { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericEffectPayload) }
        types.push(ty)
        takes.push(owned)
    }
    let annotation = node(parsed, result)
    let result_type = if annotation.kind.is(NodeKind.Block) {
        GenericType.Store(nylon_types.store.records.TypeId.unit())
    } else if let present((element, slot)) = try const_array_type(bytes, parsed, annotation, names, const_parameters) {
        GenericType.ConstArray(element, slot, 0u8)
    } else if let present(index) = try generic_parameter(bytes, parsed, annotation, names) {
        if bounds[index].callback.is_present() { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericCallable) }
        if bounds[index].unsized {
            throw CheckError(CheckPhase.Type, annotation.span, "function result requires a sized type")
        }
        GenericType.Store(store.generic_param(index))
    } else if let present(pointer) = try dependent_pointer(mut store, bytes, parsed, annotation, names) {
        pointer
    } else if let present(scalar) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]) {
        GenericType.Store(scalar_to_store(scalar))
    } else if annotation.kind.is(NodeKind.TypeTuple) {
        if try contains_generic_parameter(bytes, parsed, annotation, names) { GenericType.TupleResult(result) }
        else { GenericType.DeferredResult(result) }
    } else if annotation.kind.is(NodeKind.TypeName) || annotation.kind.is(NodeKind.TypePointer) ||
        annotation.kind.is(NodeKind.TypeApply) || annotation.kind.is(NodeKind.TypeOptional) ||
        annotation.kind.is(NodeKind.TypeOutcome) || annotation.kind.is(NodeKind.TypeSources) ||
        annotation.kind.is(NodeKind.TypeErased) || annotation.kind.is(NodeKind.TypeOwner) ||
        annotation.kind.is(NodeKind.TypePinned) ||
        annotation.kind.is(NodeKind.TypeArray) || annotation.kind.is(NodeKind.TypeGroup) ||
        annotation.kind.is(NodeKind.TypeBorrow) || annotation.kind.is(NodeKind.TypeProjection) ||
        (try single_read_payload(bytes, parsed, annotation)).is_present() {
        GenericType.DeferredResult(result)
    }
    else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericResult) }
    let error_type = if let present(id) = error {
        let annotation = node(parsed, id)
        if let present(index) = try generic_parameter(bytes, parsed, annotation, names) {
            if bounds[index].callback.is_present() { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericCallable) }
            if bounds[index].unsized {
                throw CheckError(CheckPhase.Type, annotation.span, "function failure requires a sized type")
            }
            present(GenericType.Store(store.generic_param(index)))
        } else if let present(scalar) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]) {
            present(GenericType.Store(scalar_to_store(scalar)))
        } else if annotation.kind.is(NodeKind.TypeName) || annotation.kind.is(NodeKind.TypeApply) {
            present(GenericType.DeferredResult(id))
        } else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericFailure) }
    } else { none }
    GenericSignature(false, constant, take regions, take names, take bounds, take const_parameters, take types, take takes, result_type, error_type)
}
