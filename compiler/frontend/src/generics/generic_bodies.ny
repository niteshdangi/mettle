import alloc.hash_map.{ Map, Set };
import alloc.vec.{ List, with_capacity };
import core.iter.Iterator;
import nylon_foundation.{ Diagnostics, Span };
import nylon_syntax.{ Kind, NodeId, NodeKind, Parsed, SyntaxNode };
import nylon_types.{ DataType, EffectPayload, EnumId, FieldType, Pointee, PointerAccess, ProductId, Scalar, ScalarArray, SliceBacking, SliceElement, TypeIdentity };
import super.super.checking.patterns.{ collect_tuple_pattern, enum_type, optional_pattern };
import super.super.interface_solving.interfaces;
import super.super.interface_solving.interface_conformance.{ interface_application, require_interface_proof, require_text_interface_proof };
import super.super.interface_solving.interface_signatures.typed_interface_signature;
import super.super.{ CallbackBound, CallbackOutput, CheckError, CheckPhase, ConstantType, Context, Declarations, FunctionDeclaration, FunctionHeader, FunctionId, GenericArgument, GenericBounds, GenericCapture, InherentOwner, NominalType,
    ConstParameter, GenericLocal, GenericLoop, GenericMoves, GenericObligations, GenericPayload, GenericSignature, GenericType, SourceModule, ValueType, child,
    has_byte_tail, integer, merge_generic_slots, name, node, owned_product_value, primitive_scalar, ProductDemand, scalar_type, source_file, unsupported };
import super.super.types.nominal_types.{ annotation_nominal, byte_slice_annotation, inherited_read_contract, product_field_type, product_member, product_pointee, receiver_borrow_payload, signature_type, single_read_payload,
    thin_pointee };
import super.super.declaration.declaration_syntax.{ const_array_count, contains_generic_parameter, dependent_pointer, enumeration, generic_parameter, parameter_annotation,
    required_parameter_count, thin_pointer_access };
import super.super.resolution.name_lookup.{ constant_target, constructor_target, declared_module, function_target, generated_constructor, inherent_constant_lookup, inherent_instance_target, inherent_method_declaration, inside_module, module_path_target, ref_cell_new_root,
    static_method_declaration, visible_nominal };
import super.super.resolution.intrinsics.{ core_ptr_fn, intrinsic_root, macro_reference_scope, operator_span, type_query, unshadowed_core_module };
import super.obligations.{ check_generic_format_argument, check_generic_mut_method, dependent_product_instance, generic_obligations, has_resolved_obligations, nominal_bound, require_abstract_interface,
    require_concrete_bounds };
import super.specialization.{ checked_type_identity, concrete_generic_type, generic_call_argument, generic_tuple_component,
    require_generic_bounds, type_query_annotation };
import super.materialization.has_generic_extension_member;
import super.super.checking.places.{ optional_cell_access, optional_cell_read, product_field, require_borrow_field, ungroup, validate_cell_access };
import super.super.checking.body_checking.{ expression, literal_condition };
import super.super.checking.receiver_calls.partition_predicate;
import super.super.checking.store_support.{ scalar_to_store, store_enum_id, store_product_id, store_scalar };

fn gt_is_never(value: GenericType): bool {
    if let GenericType.Store(tid) = value { tid.same(nylon_types.store.records.TypeId.never()) } else { false }
}

fn gt_scalar(value: GenericType): Scalar? {
    if let GenericType.Store(tid) = value { store_scalar(tid) } else { none }
}

fn gt_product(read store: nylon_types.TypeStore, value: GenericType): ProductId? {
    if let GenericType.Store(tid) = value { store.product_of(DataType.Store(tid)) } else { none }
}

fn gt_read_product(read store: nylon_types.TypeStore, value: GenericType): ProductId? {
    let GenericType.Store(tid) = value else { return none }
    let dt = DataType.Store(tid)
    if let present(p) = store.read_product_place(dt) { return present(p) }
    store.read_byte_product_of(dt)
}

fn gt_any_product(read store: nylon_types.TypeStore, value: GenericType): ProductId? {
    if let GenericType.BorrowedProduct(p, _) = value { return present(p) }
    let GenericType.Store(tid) = value else { return none }
    let dt = DataType.Store(tid)
    if let present(p) = store.product_or_place(dt) { return present(p) }
    if let present((p, _)) = store.region_product_of(dt) { return present(p) }
    store.read_byte_product_of(dt)
}

fn gt_mut_product(read store: nylon_types.TypeStore, value: GenericType): ProductId? {
    if let GenericType.Store(tid) = value { store.mut_product_place(DataType.Store(tid)) } else { none }
}

fn gt_mut_scalar(read store: nylon_types.TypeStore, value: GenericType): Scalar? {
    if let GenericType.Store(tid) = value { store.mut_scalar_place(DataType.Store(tid)) } else { none }
}

fn gt_enum(read store: nylon_types.TypeStore, value: GenericType): EnumId? {
    if let GenericType.Store(tid) = value { store.enumeration_of(DataType.Store(tid)) } else { none }
}

fn gt_optional(read store: nylon_types.TypeStore, value: GenericType): nylon_types.CopyPayload? {
    if let GenericType.Store(tid) = value { store.optional_payload_of(DataType.Store(tid)) } else { none }
}

fn gt_is_text(read store: nylon_types.TypeStore, value: GenericType): bool {
    if let GenericType.Store(tid) = value { store.is_text_data(DataType.Store(tid)) } else { false }
}

fn gt_is_bytes(read store: nylon_types.TypeStore, value: GenericType): bool {
    if let GenericType.Store(tid) = value,
        let present((SliceElement.Byte, _)) = store.tracked_slice_of(DataType.Store(tid)) { true } else { false }
}

fn gt_slice_element(read store: nylon_types.TypeStore, value: GenericType): SliceElement? {
    if let GenericType.Store(tid) = value,
        let present((se, _)) = store.tracked_slice_of(DataType.Store(tid)) { present(se) } else { none }
}

fn gt_array(read store: nylon_types.TypeStore, value: GenericType): ScalarArray? {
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
                if count != 1u32 { throw unsupported(parameter.span) }
                for existing in regions.as_slice() {
                    if existing.as_slice() == identifier.as_slice() {
                        throw CheckError(CheckPhase.Name, parameter.span, "duplicate region parameter")
                    }
                }
                regions.push(take identifier)
                continue
            } else if word == b"const" {
                if count < 2u32 || count > 3u32 { throw unsupported(parameter.span) }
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
            } else { throw unsupported(parameter.span) }
        }
        if count > 2u32 { throw unsupported(parameter.span) }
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
            if !list.kind.is(NodeKind.Bounds) { throw unsupported(list.span) }
            for position in list.children.begin..list.children.end {
                let id = parsed.children[position as usize]
                let raw_bound = node(parsed, id)
                let bound = if raw_bound.kind.is(NodeKind.TypeFor) && raw_bound.children.end > raw_bound.children.begin {
                    node(parsed, child(parsed, raw_bound, raw_bound.children.end - raw_bound.children.begin - 1u32))
                } else { raw_bound }
                if bound.kind.is(NodeKind.TypeCallable) {
                    let arity = bound.children.end - bound.children.begin
                    if callback.is_present() || arity < 2u32 { throw unsupported(bound.span) }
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
                            else if word != b"unsafe" && word != b"async" && word != b"extern" { throw unsupported(part.span) }
                            cursor += 1u32
                            continue
                        }
                        break
                    }
                    if cursor + 2u32 > arity { throw unsupported(bound.span) }
                    let inputs_id = child(parsed, bound, cursor)
                    let inputs = node(parsed, inputs_id)
                    let output_id = child(parsed, bound, cursor + 1u32)
                    let output = node(parsed, output_id)
                    if !inputs.kind.is(NodeKind.TypeParameters) {
                        throw unsupported(bound.span)
                    }
                    let result = if let present(slot) = try generic_parameter(bytes, parsed, output, names) {
                        if slot >= bounds.len() || bounds[slot].callback.is_present() || bounds[slot].unsized {
                            throw unsupported(output.span)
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
                    throw unsupported(bound.span)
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
            throw unsupported(parameter.span)
        }
        bounds.push(GenericBounds(static_bound, unsized, GenericObligations.Unresolved(take nominal), callback, copyable, transferable, shareable, thin, unpin, freeze))
    }
    if names.is_empty() { throw unsupported(generics.span) }
    if let present(where_id) = constraints {
        let clause = node(parsed, where_id)
        for at in clause.children.begin..clause.children.end {
            let entry = node(parsed, parsed.children[at as usize])
            if !entry.kind.is(NodeKind.Constraint) || entry.children.end - entry.children.begin != 2u32 {
                throw unsupported(entry.span)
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
                let present(slot) = try generic_parameter(bytes, parsed, element, names) else { throw unsupported(element.span) }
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
            if arguments.children.end - arguments.children.begin != 2u32 { throw unsupported(annotation.span) }
            let ok = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
            let present(slot) = try generic_parameter(bytes, parsed, ok, names) else { throw unsupported(ok.span) }
            if bounds[slot].unsized {
                throw CheckError(CheckPhase.Type, ok.span, "Outcome payload requires a sized type")
            }
            let err_argument = child(parsed, arguments, 1u32)
            let err = try generic_type_argument(parsed, err_argument)
            if (try generic_parameter(bytes, parsed, err, names)).is_present() { throw unsupported(err.span) }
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
        } else { throw unsupported(annotation.span) }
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
                            let present(scalar) = store_scalar(tid) else { throw unsupported(span) }
                            if !scalar.has_scalar_storage() { throw unsupported(span) }
                            GenericType.DeferredParameter(annotation_id, true)
                        }
                    },
                    GenericType.ConstArray(element, slot, _) => GenericType.ConstArray(element, slot, 1u8),
                    GenericType.DeferredParameter(annotation, _) => GenericType.DeferredParameter(annotation, true),
                    _ => { throw unsupported(span) }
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
                            let present(scalar) = store_scalar(tid) else { throw unsupported(span) }
                            if !scalar.has_scalar_storage() { throw unsupported(span) }
                            GenericType.DeferredMutParameter(annotation_id)
                        }
                    },
                    GenericType.DeferredParameter(id, _) => GenericType.DeferredMutParameter(id),
                    _ => { throw unsupported(span) }
                }
            }
            else if !owned { throw unsupported(span) }
        }
        if let GenericType.Store(tid) = ty, let present(index) = store.generic_param_slot(tid), bounds[index].unsized {
            throw CheckError(CheckPhase.Type, annotation.span, "by-value parameter requires a sized type")
        }
        if let present(slot) = try generic_parameter(bytes, parsed, annotation, names),
            let present(callback) = bounds[slot].callback {
            let borrowed_callback = if let GenericType.Store(tid) = ty {
                store.mut_generic_param_slot(tid).is_present() || store.read_generic_param_slot(tid).is_present()
            } else { false }
            if (!owned && !borrowed_callback) || constant { throw unsupported(annotation.span) }
            ty = GenericType.DirectCallback(slot, callback)
        }
        if let GenericType.DeferredOutcome(_, _) = ty, !owned { throw unsupported(annotation.span) }
        types.push(ty)
        takes.push(owned)
    }
    let annotation = node(parsed, result)
    let result_type = if annotation.kind.is(NodeKind.Block) {
        GenericType.Store(nylon_types.store.records.TypeId.unit())
    } else if let present((element, slot)) = try const_array_type(bytes, parsed, annotation, names, const_parameters) {
        GenericType.ConstArray(element, slot, 0u8)
    } else if let present(index) = try generic_parameter(bytes, parsed, annotation, names) {
        if bounds[index].callback.is_present() { throw unsupported(annotation.span) }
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
    else { throw unsupported(annotation.span) }
    let error_type = if let present(id) = error {
        let annotation = node(parsed, id)
        if let present(index) = try generic_parameter(bytes, parsed, annotation, names) {
            if bounds[index].callback.is_present() { throw unsupported(annotation.span) }
            if bounds[index].unsized {
                throw CheckError(CheckPhase.Type, annotation.span, "function failure requires a sized type")
            }
            present(GenericType.Store(store.generic_param(index)))
        } else if let present(scalar) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]) {
            present(GenericType.Store(scalar_to_store(scalar)))
        } else if annotation.kind.is(NodeKind.TypeName) || annotation.kind.is(NodeKind.TypeApply) {
            present(GenericType.DeferredResult(id))
        } else { throw unsupported(annotation.span) }
    } else { none }
    GenericSignature(false, constant, take regions, take names, take bounds, take const_parameters, take types, take takes, result_type, error_type)
}

fn const_array_type(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode,
    read names: List<List<u8>>, read constants: Map<usize, ConstParameter>): (Scalar, usize)? throws CheckError {
    if !annotation.kind.is(NodeKind.TypeArray) || annotation.children.end - annotation.children.begin != 2u32 { return none }
    let extent = node(parsed, child(parsed, annotation, 1u32))
    let present(slot) = try generic_parameter(bytes, parsed, extent, names) else { return none }
    if !constants.contains_key(slot) { return none }
    let element_node = node(parsed, child(parsed, annotation, 0u32))
    let present(element) = primitive_scalar(read bytes[element_node.span.begin as usize..element_node.span.end as usize]) else {
        return none
    }
    present((element, slot))
}

internal fn dependent_product_parts(value: GenericType): (ProductId, usize)? {
    match value {
        GenericType.DependentProduct(origin, slot) => present((origin, slot)),
        GenericType.CopyProductParameter(origin, slot) => present((origin, slot)),
        _ => none,
    }
}

fn same_generic_type(lhs: GenericType, rhs: GenericType): bool {
    if let GenericType.Store(left) = lhs, let GenericType.Store(right) = rhs { return left.same(right) }
    match (lhs, rhs) {
        (GenericType.RefCell(a), GenericType.RefCell(b)) => a == b,
        (GenericType.ReadRefCell(a, r), GenericType.ReadRefCell(b, s)) => a == b && r == s,
        (GenericType.TupleResult(left), GenericType.TupleResult(right)) => left.index == right.index,
        (GenericType.DependentProduct(left, a), GenericType.DependentProduct(right, b)) => left.is(right) && a == b,
        (GenericType.DependentProduct2(left, fs, a), GenericType.DependentProduct2(right, gs, b)) => left.is(right) && fs as u32 == gs as u32 && a == b,
        (GenericType.CopyProductParameter(left, a), GenericType.CopyProductParameter(right, b)) => left.is(right) && a == b,
        (GenericType.DependentEnumeration(left, a), GenericType.DependentEnumeration(right, b)) => left.is(right) && a == b,
        (GenericType.Outcome(a, left), GenericType.Outcome(b, right)) =>
            a == b && left.same_value_type(right),
        (GenericType.CapturedOutcome(a, b), GenericType.CapturedOutcome(x, y)) => a.is(x) && b.is(y),
        (GenericType.Outcome(slot, err), GenericType.CapturedOutcome(ok, problem)) =>
            ok.is(GenericPayload.Parameter(slot)) && problem.is(GenericPayload.Concrete(err)),
        (GenericType.CapturedOutcome(ok, problem), GenericType.Outcome(slot, err)) =>
            ok.is(GenericPayload.Parameter(slot)) && problem.is(GenericPayload.Concrete(err)),
        (GenericType.ConstArray(a, x, _), GenericType.ConstArray(b, y, _)) => a.is(b) && x == y,
        (GenericType.FixedArray(a), GenericType.FixedArray(b)) => a.element.is(b.element) && a.count == b.count,
        _ => false
    }
}

internal fn require_generic_type(read store: nylon_types.TypeStore, actual: GenericType, expected: GenericType, span: Span): Unit throws CheckError {
    if let GenericType.Store(tid) = actual, tid.same(nylon_types.store.records.TypeId.never()) { return }
    if let GenericType.Store(atid) = actual, let GenericType.Store(etid) = expected,
        let present((element, region_slot)) = store.read_slice_generic_param_of(atid),
        let present((required, required_region)) = store.read_slice_generic_param_of(etid),
        element == required && region_slot != required_region {
        throw CheckError(CheckPhase.Region, span, "slice does not originate from the required region")
    }
    if let GenericType.ReadRefCell(_, source) = actual, let GenericType.ReadRefCell(_, required) = expected,
        source != required {
        throw CheckError(CheckPhase.Region, span, "returned cell payload must come from the declared input source")
    }
    if let GenericType.FixedArray(arr) = actual, let GenericType.Store(etid) = expected,
        let present((se, _)) = store.tracked_slice_of(DataType.Store(etid)) {
        let ok = match se {
            SliceElement.Byte => arr.element.is(Scalar.U8),
            SliceElement.Scalar(sc) => arr.element.is(sc),
            _ => false
        }
        if ok { return }
    }
    if !same_generic_type(actual, expected) {
        throw CheckError(CheckPhase.Type, span, "expression does not match the generic signature")
    }
}

internal fn require_call_safety(unsafe_call: bool, unsafe_context: bool, span: Span): Unit throws CheckError {
    if unsafe_call && !unsafe_context {
        throw CheckError(CheckPhase.Unsafe, span, "operation requires an unsafe block or unsafe function")
    }
}

internal fn dependent_constructor_field<region r>(read context: Context<region r>, origin: ProductId, slot: usize,
    annotation: SyntaxNode): GenericType throws CheckError {
    let definition = source_file(context.sources, origin.module_index)
    let bytes = definition.bytes.as_slice()
    let pointer = annotation.kind.is(NodeKind.TypePointer)
    let target = if pointer { node(definition.syntax, child(definition.syntax, annotation, 0u32)) } else { annotation }
    let template = read context.declarations[origin.module_index].products[origin.index]
    if target.kind.is(NodeKind.TypeName) &&
        read bytes[target.span.begin as usize..target.span.end as usize] == template.parameters[0usize].name.as_slice() {
        if !pointer { throw unsupported(target.span) }
        let acc = try thin_pointer_access(bytes, definition.syntax, annotation)
        return GenericType.Store(context.types.store.find_pointer_generic_param(acc, slot).or_panic())
    }
    let mounts = read context.package_mounts[context.sources[origin.module_index].package_index]
    let field_ty = try product_field_type(context.types.store, context.sources, context.declarations, mounts, context.libraries, origin.module_index, none, annotation)
    let tid = field_ty.id()
    let dt = DataType.Store(tid)
    if let present(scalar) = dt.scalar() {
        GenericType.Store(scalar_to_store(scalar))
    } else if let present(product) = context.types.store.product_of(dt) {
        if !context.layouts[product.module_index][product.index].value_eligible { throw unsupported(annotation.span) }
        GenericType.Store(tid)
    } else if let present(ptr) = context.types.store.field_pointer_of(field_ty) {
        match ptr.pointee {
            Pointee.Scalar(_) => GenericType.Store(tid),
            Pointee.Product(_) => {
                if !thin_pointee(context.types.store, ptr.pointee, context.layouts) { throw unsupported(annotation.span) }
                GenericType.Store(tid)
            },
            _ => { throw unsupported(annotation.span) }
        }
    } else { throw unsupported(annotation.span) }
}

internal fn generic_type_argument(read parsed: Parsed, id: NodeId): SyntaxNode throws CheckError {
    let argument = node(parsed, id)
    // An owner type's payload stands in for its library product's single argument.
    let ordinal = argument.kind as u32
    if !argument.kind.is(NodeKind.TypeArgument) && !argument.kind.is(NodeKind.TypeConstArgument) && !argument.kind.is(NodeKind.TypeRegionArgument) && (argument.kind.is(NodeKind.TypeName) ||
        (ordinal >= (NodeKind.TypeGroup as u32) && ordinal <= (NodeKind.TypeEffect as u32))) { return argument }
    if !argument.kind.is(NodeKind.TypeArgument) || argument.operation.is_present() ||
        argument.children.end - argument.children.begin != 1u32 { throw unsupported(argument.span) }
    node(parsed, child(parsed, argument, 0u32))
}

internal fn constant_argument(read parsed: Parsed, id: NodeId): NodeId throws CheckError {
    let argument = node(parsed, id)
    if argument.children.end - argument.children.begin != 1u32 {
        throw CheckError(CheckPhase.Type, argument.span, "expected a constant argument")
    }
    let value_id = child(parsed, argument, 0u32)
    let value = node(parsed, value_id)
    if value.kind.is(NodeKind.TypeName) && value.children.end - value.children.begin == 1u32 {
        return child(parsed, value, 0u32)
    }
    if !argument.kind.is(NodeKind.TypeConstArgument) {
        throw CheckError(CheckPhase.Type, argument.span, "expected a constant argument")
    }
    value_id
}

internal fn generic_region(read bytes: [u8], read parsed: Parsed, region_name: SyntaxNode,
    read regions: List<List<u8>>): usize throws CheckError {
    let spelling = try name(bytes, parsed, region_name)
    for slot in 0usize..regions.len() {
        if spelling.as_slice() == regions[slot].as_slice() { return slot }
    }
    throw CheckError(CheckPhase.Region, region_name.span, "unknown generic region")
}

fn generic_list_element<region r>(read context: Context<region r>, value: GenericType): SliceElement? {
    let product = if let GenericType.BorrowedProduct(p, _) = value { p }
        else if let GenericType.Store(tid) = value,
            let present(p) = context.types.store.product_or_place(DataType.Store(tid)) { p }
        else { return none }
    let present(app) = context.declarations[product.module_index].products[product.index].application.as_view() else { return none }
    let present(alloc_root) = context.libraries.get(b"alloc".to_vec()) else { return none }
    let present(vec_module) = declared_module(context.sources, *alloc_root, b"vec".to_vec()) else { return none }
    let origin = app.origin
    if vec_module.index != origin.module_index || app.arguments.is_empty() ||
        context.declarations[origin.module_index].products[origin.index].name.as_slice() != b"List" { return none }
    let present(pointee) = context.types.store.identity_pointee(app.arguments[0usize]) else { return none }
    SliceElement.from_pointee(pointee)
}

fn generic_slice_value(read store: nylon_types.TypeStore, element: SliceElement, span: Span): GenericType throws CheckError {
    match element {
        SliceElement.Byte => GenericType.Store(nylon_types.store.records.TypeId.u8()),
        SliceElement.Scalar(scalar) => GenericType.Store(scalar_to_store(scalar)),
        SliceElement.Product(product) => GenericType.Store(store.place(Pointee.Product(product), PointerAccess.Read).id()),
        SliceElement.Enumeration(id) => GenericType.Store(store.enumeration_data(id).id()),
        SliceElement.Optional(payload) => GenericType.Store(store.find_optional_data(payload).or_panic().id()),
        SliceElement.Text | SliceElement.Store(_) => { throw unsupported(span) },
    }
}

fn generic_sequence_measure<region r>(read context: Context<region r>, value: GenericType, empty: bool): GenericType? {
    let store = read context.types.store
    let sequence = match value {
        GenericType.ConstArray(_, _, _) | GenericType.FixedArray(_) | GenericType.BorrowedText(_) | GenericType.BorrowedBytes(_) => true,
        GenericType.Store(tid) => {
            let dt = DataType.Store(tid)
            store.tracked_slice_of(dt).is_present() || store.is_text_data(dt) ||
                store.array_of(dt).is_present() || generic_list_element(context, value).is_present()
        },
        _ => false
    }
    if sequence { present(GenericType.Store(scalar_to_store(if empty { Scalar.Bool } else { Scalar.Usize }))) } else { none }
}



fn check_effect_target<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, target: FunctionDeclaration,
    arguments: SyntaxNode, span: Span): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let owner = read context.declarations[target.module_index]
    let present(index) = owner.definition_ids[target.index] else {
        return try check_bare_call(context, signature, parameters, mut moved, target, arguments, span, true)
    }
    let function = read owner.functions[index]
    try require_call_safety(function.unsafe_call, moved.unsafe_context, arguments.span)
    let present(error) = function.error else {
        throw CheckError(CheckPhase.Effects, span, "try/capture requires a typed throwing expression")
    }
    let present(ok) = context.types.store.effect_payload(function.result) else { throw unsupported(arguments.span) }
    let present(err) = context.types.store.effect_payload(error) else { throw unsupported(arguments.span) }
    let args = arguments
    if args.children.end - args.children.begin != function.parameters.len() as u32 {
        throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
    }
    var completes = true
    for position in 0usize..function.parameters.len() {
        let argument = child(parsed, args, position as u32)
        let span = node(parsed, argument).span
        let param_dt = function.parameters[position]
        let present(parameter) = concrete_generic_type_data(context.types.store, param_dt) else { throw unsupported(span) }
        let scalar = if let present(value) = gt_scalar(parameter) { present(value) } else { none }
        let consuming = context.owns_value(present(ValueType.from_data(context.types.store, param_dt)))
        let actual = try check_generic_value(context, signature, parameters, mut moved, argument, false, consuming, scalar)
        if gt_is_never(actual) {
            if position + 1usize != function.parameters.len() { throw unsupported(span) }
            completes = false
            continue
        }
        if let present((SliceElement.Byte, SliceBacking.Anonymous)) = context.types.store.tracked_slice_of(param_dt), let GenericType.BorrowedBytes(_) = actual { continue }
        if let present(SliceBacking.Anonymous) = context.types.store.text_backing_of(param_dt), let GenericType.BorrowedText(_) = actual { continue }
        if generic_read_product_matches(context.types.store, actual, parameter) { continue }
        try require_generic_type(context.types.store, actual, parameter, span)
    }
    if completes { GenericType.CapturedOutcome(GenericPayload.Concrete(ok), GenericPayload.Concrete(err)) }
    else { GenericType.Store(nylon_types.store.records.TypeId.never()) }
}


fn check_plain_target<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, target: FunctionDeclaration,
    arguments: SyntaxNode, span: Span): GenericType? throws CheckError {
    let owner = read context.declarations[target.module_index]
    let present(index) = owner.definition_ids[target.index] else {
        let header = read owner.function_headers[target.index]
        let present(callee) = header.generics.as_view() else { return none }
        if callee.implicit_read {
            return present(try check_bare_call(context, signature, parameters, mut moved, target, arguments, span, false))
        }
        if !callee.const_parameters.is_empty() && callee.const_parameters.len() == callee.names.len() &&
            callee.error.is_none() && (if let present(_) = gt_scalar(callee.result) { true } else { false }) &&
            (arguments.children.end - arguments.children.begin) as usize == callee.parameters.len() {
            try require_call_safety(header.unsafe_call, moved.unsafe_context, span)
            var lengths = Map<usize, usize>()
            for position in 0usize..callee.parameters.len() {
                let operand = child(context.source.syntax, arguments, position as u32)
                let GenericType.ConstArray(element, constant, mode) = callee.parameters[position] else { throw unsupported(span) }
                let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false,
                    callee.takes[position])
                let GenericType.ConstArray(actual_element, actual_constant, actual_mode) = actual else { throw unsupported(span) }
                if mode == 2u8 && actual_mode != 2u8 { throw unsupported(node(context.source.syntax, operand).span) }
                if !element.is(actual_element) { throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type") }
                if !callee.const_parameters.get(constant).or_panic().scalar.is(
                    signature.const_parameters.get(actual_constant).or_panic().scalar) {
                    throw CheckError(CheckPhase.Type, span, "const argument does not match its declared type")
                }
                if let present(previous) = lengths.get(constant), *previous != actual_constant {
                    throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                }
                let _ = lengths.insert(constant, actual_constant)
            }
            for key in 0usize..callee.names.len() {
                let present(parameter) = callee.const_parameters.get(key) else { continue }
                if !lengths.contains_key(key) && parameter.default_value.is_none() {
                    throw CheckError(CheckPhase.Type, span, "cannot infer generic type argument")
                }
            }
            return present(callee.result)
        }
        if target.module_index == context.owner.module_index && target.index == context.owner.index &&
            callee.error.is_none() && (arguments.children.end - arguments.children.begin) as usize == callee.parameters.len() {
            try require_call_safety(header.unsafe_call, moved.unsafe_context, span)
            for position in 0usize..callee.parameters.len() {
                let required = callee.parameters[position]
                let operand = child(context.source.syntax, arguments, position as u32)
                let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false,
                    callee.takes[position], if let present(scalar) = gt_scalar(required) { present(scalar) } else { none })
                try require_generic_type(context.types.store, actual, required, node(context.source.syntax, operand).span)
            }
            return present(callee.result)
        }
        if callee.names.len() == 1usize && callee.parameters.len() == 1usize &&
            arguments.children.end - arguments.children.begin == 1u32 && callee.error.is_none(),
            let GenericType.DependentProduct(template, 0usize) = callee.result,
            let GenericType.Store(cp0) = callee.parameters[0usize],
            let present(0usize) = context.types.store.generic_param_slot(cp0),
            callee.takes[0usize] {
            try require_call_safety(header.unsafe_call, moved.unsafe_context, span)
            let parsed = read context.source.syntax
            let operand = child(parsed, arguments, 0u32)
            let at = node(parsed, operand).span
            let value = try check_generic_value(context, signature, parameters, mut moved, operand, false, true)
            if gt_is_never(value) { return present(value) }
            let present(inferred) = concrete_product_argument(context.types.store, value) else { throw unsupported(at) }
            try require_concrete_bounds(context, callee.bounds[0usize], inferred, at)
            return present(try concrete_dependent_product(context, mut moved, template, inferred, span))
        }
        if callee.error.is_none() && (arguments.children.end - arguments.children.begin) as usize == callee.parameters.len(),
            let GenericType.Store(res_tid) = callee.result, !context.types.store.is_symbolic_generic_type(res_tid) {
            try require_call_safety(header.unsafe_call, moved.unsafe_context, span)
            let parsed = read context.source.syntax
            var ok = true
            for position in 0usize..callee.parameters.len() {
                let operand = child(parsed, arguments, position as u32)
                let at = node(parsed, operand).span
                let req = callee.parameters[position]
                let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false,
                    callee.takes[position], if let present(sc) = gt_scalar(req) { present(sc) } else { none })
                if gt_is_never(actual) { return present(actual) }
                if let GenericType.Store(rtid) = req {
                    if let present(pslot) = context.types.store.mut_generic_param_slot(rtid) {
                        if let present(p) = gt_mut_product(context.types.store, actual) {
                            try require_concrete_bounds(context, callee.bounds[pslot], GenericArgument.Store(context.types.store.product_data(p).id()), at)
                            continue
                        }
                        if let GenericType.Store(atid) = actual {
                            let aslot_opt = if let present(s) = context.types.store.mut_generic_param_slot(atid) { present(s) }
                                else { context.types.store.generic_param_slot(atid) }
                            if let present(aslot) = aslot_opt {
                                try require_generic_bounds(callee.bounds[pslot], signature.bounds[aslot].unsized,
                                    signature.bounds[aslot].static_bound.is_present(), at)
                                try require_generic_marker_bounds(callee.bounds[pslot], signature.bounds[aslot], span)
                                if has_resolved_obligations(callee.bounds[pslot]) {
                                    let empty_regs = List<usize>()
                                    for ob in generic_obligations(callee.bounds[pslot]) {
                                        try require_abstract_interface(signature.bounds[aslot], ob, empty_regs.as_slice(), at)
                                    }
                                }
                                continue
                            }
                        }
                        ok = false; break
                    }
                    if let present(pslot) = context.types.store.read_generic_param_slot(rtid) {
                        if let present(p) = gt_any_product(context.types.store, actual) {
                            try require_concrete_bounds(context, callee.bounds[pslot], GenericArgument.Store(context.types.store.product_data(p).id()), at)
                            continue
                        }
                        if let GenericType.Store(atid) = actual {
                            let aslot_opt = if let present(s) = context.types.store.read_generic_param_slot(atid) { present(s) }
                                else if let present(s) = context.types.store.mut_generic_param_slot(atid) { present(s) }
                                else { context.types.store.generic_param_slot(atid) }
                            if let present(aslot) = aslot_opt {
                                try require_generic_bounds(callee.bounds[pslot], signature.bounds[aslot].unsized,
                                    signature.bounds[aslot].static_bound.is_present(), at)
                                try require_generic_marker_bounds(callee.bounds[pslot], signature.bounds[aslot], span)
                                if has_resolved_obligations(callee.bounds[pslot]) {
                                    let empty_regs = List<usize>()
                                    for ob in generic_obligations(callee.bounds[pslot]) {
                                        try require_abstract_interface(signature.bounds[aslot], ob, empty_regs.as_slice(), at)
                                    }
                                }
                                continue
                            }
                        }
                        ok = false; break
                    }
                    if let present(pslot) = context.types.store.generic_param_slot(rtid) {
                        if let present(arg) = concrete_product_argument(context.types.store, actual) {
                            try require_concrete_bounds(context, callee.bounds[pslot], arg, at)
                            continue
                        }
                        if let GenericType.Store(atid) = actual, let present(aslot) = context.types.store.generic_param_slot(atid) {
                            try require_generic_bounds(callee.bounds[pslot], signature.bounds[aslot].unsized,
                                signature.bounds[aslot].static_bound.is_present(), at)
                            try require_generic_marker_bounds(callee.bounds[pslot], signature.bounds[aslot], span)
                            if has_resolved_obligations(callee.bounds[pslot]) {
                                let empty_regs = List<usize>()
                                for ob in generic_obligations(callee.bounds[pslot]) {
                                    try require_abstract_interface(signature.bounds[aslot], ob, empty_regs.as_slice(), at)
                                }
                            }
                            continue
                        }
                        ok = false; break
                    }
                    if !context.types.store.is_symbolic_generic_type(rtid) {
                        try require_generic_type(context.types.store, actual, req, at)
                        continue
                    }
                }
                ok = false; break
            }
            if ok { return present(callee.result) }
        }
        return none
    }
    try check_typed_plain_target(context, signature, parameters, mut moved,
        FunctionId(target.module_index, index), arguments, span)
}

fn check_typed_plain_target<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, target: FunctionId,
    arguments: SyntaxNode, span: Span): GenericType? throws CheckError {
    let function = read context.declarations[target.module_index].functions[target.index]
    if function.error.is_present() || arguments.children.end - arguments.children.begin != function.parameters.len() as u32 {
        return none
    }
    if context.types.store.is_receiver_borrow(function.result) && function.result_source.is_none() { return none }
    let present(output) = concrete_generic_type_data(context.types.store, function.result) else { return none }
    for position in 0usize..function.parameters.len() {
        if !function.format_parameters.contains(position) && concrete_generic_type_data(context.types.store, function.parameters[position]).is_none() {
            return none
        }
    }
    try require_call_safety(function.unsafe_call, moved.unsafe_context, span)
    let parsed = read context.source.syntax
    var result = output
    for position in 0usize..function.parameters.len() {
        let argument = child(parsed, arguments, position as u32)
        let at = node(parsed, argument).span
        let parameter = function.parameters[position]
        if function.format_parameters.contains(position) {
            let present((message, _)) = context.types.store.region_product_of(parameter) else { throw unsupported(at) }
            try check_generic_format_argument(context, signature, parameters, mut moved, argument, message)
            continue
        }
        let present(required) = concrete_generic_type_data(context.types.store, parameter) else { throw unsupported(at) }
        let scalar = if let present(value) = gt_scalar(required) { present(value) } else { none }
        let consuming = context.owns_value(present(ValueType.from_data(context.types.store, parameter)))
        let actual = try check_generic_value(context, signature, parameters, mut moved, argument, false, consuming, scalar)
        if gt_is_never(actual) { return present(actual) }
        if function.result_source == present(position),
            let present(product) = gt_read_product(context.types.store, output) {
            if let GenericType.BorrowedText(origin) | GenericType.BorrowedBytes(origin) | GenericType.BorrowedProduct(_, origin) = actual {
                result = GenericType.BorrowedProduct(product, origin)
            } else if let present(root) = try generic_place_root(context, signature, parameters, moved, node(parsed, argument)) {
                let origin = moved.borrow_origin(root)
                result = GenericType.BorrowedProduct(product, origin)
            } else if gt_is_text(context.types.store, actual) {} else { throw unsupported(at) }
        }
        if let present((SliceElement.Byte, SliceBacking.Anonymous)) = context.types.store.tracked_slice_of(parameter) {
            if let GenericType.BorrowedBytes(_) = actual { continue }
            if let GenericType.FixedArray(arr) = actual, arr.element.is(Scalar.U8) { continue }
            if let GenericType.Store(atid) = actual,
                let present(arr) = context.types.store.array_of(DataType.Store(atid)), arr.element.is(Scalar.U8) { continue }
        }
        if let present(SliceBacking.Anonymous) = context.types.store.text_backing_of(parameter), let GenericType.BorrowedText(_) = actual { continue }
        let is_mut_bytes_param = context.types.store.mutable_bytes_of(parameter).is_present() ||
            (if let present(PointerAccess.Mut) = context.types.store.byte_slice_pointer_of(parameter) { true } else { false })
        if is_mut_bytes_param {
            if let GenericType.FixedArray(arr) = actual, arr.element.is(Scalar.U8) { continue }
            if let GenericType.Store(atid) = actual,
                (context.types.store.mutable_bytes_of(DataType.Store(atid)).is_present() ||
                 (if let present(PointerAccess.Mut) = context.types.store.byte_slice_pointer_of(DataType.Store(atid)) { true } else { false }) ||
                 (if let present(arr) = context.types.store.array_of(DataType.Store(atid)) { arr.element.is(Scalar.U8) } else { false })) {
                continue
            }
        }
        if generic_read_product_matches(context.types.store, actual, required) { continue }
        try require_generic_type(context.types.store, actual, required, at)
    }
    present(result)
}

fn check_generic_call<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves,
    item: SyntaxNode, projecting: bool, capturing: Span?): GenericType throws CheckError {
    let source = context.source
    let bytes = source.bytes.as_slice()
    let parsed = read source.syntax
    let application = node(parsed, child(parsed, item, 0u32))
    if application.kind.is(NodeKind.Projection) && !signature.constant {
        return try check_generic_projection(context, signature, parameters, mut moved, item, application, capturing)
    }
    if application.kind.is(NodeKind.GenericApply) {
        let callee = node(parsed, child(parsed, application, 0u32))
        let mutable_root = take try intrinsic_root(context, callee, b"null_mut", b"ptr")
        let mutable = mutable_root.is_present()
        let null_root = if mutable { mutable_root } else { take try intrinsic_root(context, callee, b"null", b"ptr") }
        if let present(root) = null_root,
            moved.find_local(root.as_slice()).is_none() && !parameters.contains_key(root) &&
            unshadowed_core_module(context, context.owner.module_index, root) && context.libraries.contains_key(root) {
            let args = node(parsed, child(parsed, item, 1u32))
            let types = node(parsed, child(parsed, application, 1u32))
            if args.children.begin != args.children.end || types.children.end - types.children.begin != 1u32 {
                throw CheckError(CheckPhase.Type, application.span, "null pointer construction requires one type argument and no operands")
            }
            let annotation = try generic_type_argument(parsed, child(parsed, types, 0u32))
            let present(slot) = try generic_parameter(bytes, parsed, annotation, signature.names) else {
                throw unsupported(annotation.span)
            }
            let acc = if mutable { nylon_types.PointerAccess.Mut } else { nylon_types.PointerAccess.Read }
            return GenericType.Store(context.types.store.find_pointer_generic_param(acc, slot).or_panic())
        }
        if !signature.constant && callee.kind.is(NodeKind.Field),
            let success(m_sp) = take capture name(bytes, parsed, node(parsed, child(parsed, callee, 1u32))),
            m_sp.as_slice() == b"cast" {
            let args = node(parsed, child(parsed, item, 1u32))
            let types = node(parsed, child(parsed, application, 1u32))
            if args.children.begin == args.children.end && types.children.end - types.children.begin == 1u32 {
                let recv = try check_generic_value(context, signature, parameters, mut moved,
                    child(parsed, callee, 0u32), false, false)
                if gt_is_never(recv) { return recv }
                let ptr_acc: PointerAccess? = match recv {
                    GenericType.Store(rtid) => {
                        if let present((acc, _)) = context.types.store.pointer_generic_param_of(rtid) {
                            present(acc)
                        } else if let present((_, mode)) = context.types.store.pointee_of(rtid),
                            context.types.store.is_pointer(rtid) {
                            present(if let nylon_types.store.records.ParameterMode.Mut = mode { PointerAccess.Mut } else { PointerAccess.Read })
                        } else { none }
                    },
                    _ => none
                }
                if let present(acc) = ptr_acc {
                    let annotation = try generic_type_argument(parsed, child(parsed, types, 0u32))
                    if let present(slot) = try generic_parameter(bytes, parsed, annotation, signature.names) {
                        return GenericType.Store(context.types.store.find_pointer_generic_param(acc, slot).or_panic())
                    }
                    if let present(sc) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]) {
                        return GenericType.Store(context.types.store.thin_pointer(nylon_types.ThinPointer(acc, Pointee.Scalar(sc))).id())
                    }
                    if let success(present(NominalType.Product(p))) = capture annotation_nominal(context.sources, context.declarations,
                        context.package_mounts[context.sources[context.owner.module_index].package_index], context.libraries,
                        context.owner.module_index, annotation) {
                        return GenericType.Store(context.types.store.thin_pointer(nylon_types.ThinPointer(acc, Pointee.Product(p))).id())
                    }
                }
            }
        }
    }
    if !signature.constant, let present(root) = take try ref_cell_new_root(context, application),
        moved.find_local(root.as_slice()).is_none(), !parameters.contains_key(root),
        unshadowed_core_module(context, context.owner.module_index, root), context.libraries.contains_key(root) {
        let args = node(parsed, child(parsed, item, 1u32))
        if args.children.end - args.children.begin != 1u32 {
            throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
        }
        let operand = child(parsed, args, 0u32)
        let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, true)
        if gt_is_never(actual) { return actual }
        let GenericType.Store(atid) = actual else { throw unsupported(node(parsed, operand).span) }
        let present(slot) = context.types.store.generic_param_slot(atid) else { throw unsupported(node(parsed, operand).span) }
        return GenericType.RefCell(slot)
    }
    if !signature.constant && application.kind.is(NodeKind.Field),
        (try name(bytes, parsed, node(parsed, child(parsed, application, 1u32)))).as_slice() == b"new",
        let present(core_root) = context.libraries.get(b"core".to_vec()) {
        let owner = node(parsed, child(parsed, application, 0u32))
        var wrapper_origin: ProductId? = none
        if let present(cell_mod) = declared_module(context.sources, *core_root, b"cell".to_vec()) {
            if let present(root) = take try intrinsic_root(context, owner, b"Cell", b"cell"),
                moved.find_local(root.as_slice()).is_none(), !parameters.contains_key(root),
                unshadowed_core_module(context, context.owner.module_index, root),
                let present(found) = context.declarations[cell_mod.index].type_names.get(b"Cell".to_vec()),
                let NominalType.Product(origin) = *found { wrapper_origin = present(origin) }
            else if let present(root) = take try intrinsic_root(context, owner, b"UnsafeCell", b"cell"),
                moved.find_local(root.as_slice()).is_none(), !parameters.contains_key(root),
                unshadowed_core_module(context, context.owner.module_index, root),
                let present(found) = context.declarations[cell_mod.index].type_names.get(b"UnsafeCell".to_vec()),
                let NominalType.Product(origin) = *found { wrapper_origin = present(origin) }
        }
        if wrapper_origin.is_none(), let present(mem_mod) = declared_module(context.sources, *core_root, b"mem".to_vec()) {
            if let present(root) = take try intrinsic_root(context, owner, b"MaybeUninit", b"mem"),
                moved.find_local(root.as_slice()).is_none(), !parameters.contains_key(root),
                unshadowed_core_module(context, context.owner.module_index, root),
                let present(found) = context.declarations[mem_mod.index].type_names.get(b"MaybeUninit".to_vec()),
                let NominalType.Product(origin) = *found { wrapper_origin = present(origin) }
            else if let present(root) = take try intrinsic_root(context, owner, b"ManuallyDrop", b"mem"),
                moved.find_local(root.as_slice()).is_none(), !parameters.contains_key(root),
                unshadowed_core_module(context, context.owner.module_index, root),
                let present(found) = context.declarations[mem_mod.index].type_names.get(b"ManuallyDrop".to_vec()),
                let NominalType.Product(origin) = *found { wrapper_origin = present(origin) }
        }
        if let present(origin) = wrapper_origin {
            let args = node(parsed, child(parsed, item, 1u32))
            if args.children.end - args.children.begin != 1u32 {
                throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
            }
            let operand = child(parsed, args, 0u32)
            let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, true)
            if gt_is_never(actual) { return actual }
            if let GenericType.Store(atid) = actual, let present(slot) = context.types.store.generic_param_slot(atid) {
                return GenericType.DependentProduct(origin, slot)
            }
            return GenericType.Store(context.types.store.product_data(origin).id())
        }
    }
    if !signature.constant && application.kind.is(NodeKind.Field),
        let success(member_sp) = take capture name(bytes, parsed, node(parsed, child(parsed, application, 1u32))),
        (member_sp.as_slice() == b"uninit" || member_sp.as_slice() == b"zeroed"),
        let present(core_root) = context.libraries.get(b"core".to_vec()),
        let present(mem_mod) = declared_module(context.sources, *core_root, b"mem".to_vec()),
        let present(found_mu) = context.declarations[mem_mod.index].type_names.get(b"MaybeUninit".to_vec()),
        let NominalType.Product(mu_origin) = *found_mu {
        let owner_raw = node(parsed, child(parsed, application, 0u32))
        let owner_base = if owner_raw.kind.is(NodeKind.GenericApply) {
            node(parsed, child(parsed, owner_raw, 0u32))
        } else { owner_raw }
        let is_mu = if let present(root) = take try intrinsic_root(context, owner_base, b"MaybeUninit", b"mem") {
            moved.find_local(root.as_slice()).is_none() && !parameters.contains_key(root) &&
                unshadowed_core_module(context, context.owner.module_index, root)
        } else if owner_base.kind.is(NodeKind.Name),
            let success(present(NominalType.Product(p))) = capture visible_nominal(context, context.owner.module_index,
                try name(bytes, parsed, owner_base), owner_base.span) {
            p.is(mu_origin)
        } else { false }
        if is_mu {
            let args = node(parsed, child(parsed, item, 1u32))
            if args.children.begin != args.children.end {
                throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
            }
            if let present(span) = capturing {
                throw CheckError(CheckPhase.Effects, span, "try/capture requires a typed throwing expression")
            }
            if owner_raw.kind.is(NodeKind.GenericApply) {
                let type_args = node(parsed, child(parsed, owner_raw, 1u32))
                if type_args.children.end - type_args.children.begin == 1u32,
                    let success(arg0) = capture generic_type_argument(parsed, child(parsed, type_args, 0u32)),
                    let present(slot) = try generic_parameter(bytes, parsed, arg0, signature.names) {
                    return GenericType.DependentProduct(mu_origin, slot)
                }
            }
            return GenericType.Store(context.types.store.product_data(mu_origin).id())
        }
    }
    if let present(root) = take try intrinsic_root(context, application, b"abort", b"intrinsics"),
        moved.find_local(root.as_slice()).is_none(), !parameters.contains_key(root),
        unshadowed_core_module(context, context.owner.module_index, root) {
        let args = node(parsed, child(parsed, item, 1u32))
        if args.children.begin != args.children.end {
            throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
        }
        return GenericType.Store(nylon_types.store.records.TypeId.never())
    }
    if application.kind.is(NodeKind.Field) {
        let base = node(parsed, child(parsed, application, 0u32))
        if let present(id) = try generic_enum_owner(context, signature, parameters, moved, base) {
            if let present(at) = capturing {
                throw CheckError(CheckPhase.Effects, at, "try/capture requires a typed throwing expression")
            }
            let member = node(parsed, child(parsed, application, 1u32))
            let arguments = node(parsed, child(parsed, item, 1u32))
            return try check_generic_variant(context, signature, parameters, mut moved, id, member, arguments)
        }
    }
    if !signature.constant && application.kind.is(NodeKind.Field) {
        var components = List<SyntaxNode>()
        var head = node(parsed, child(parsed, application, 0u32))
        while head.kind.is(NodeKind.Field) {
            components.push(node(parsed, child(parsed, head, 1u32)))
            head = node(parsed, child(parsed, head, 0u32))
        }
        if head.kind.is(NodeKind.Name) {
            let spelling = try name(bytes, parsed, head)
            if moved.find_local(spelling.as_slice()).is_none() && !parameters.contains_key(spelling) {
                components.push(head)
                components.reverse()
                let member = node(parsed, child(parsed, application, 1u32))
                let member_sp = try name(bytes, parsed, member)
                let arguments = node(parsed, child(parsed, item, 1u32))
                if components.len() == 2usize,
                    let success(c0) = capture name(bytes, parsed, components[0usize]),
                    let success(c1) = capture name(bytes, parsed, components[1usize]) {
                    if c0.as_slice() == b"core" && c1.as_slice() == b"pin" &&
                        member_sp.as_slice() == b"pin" &&
                        arguments.children.end - arguments.children.begin == 1u32 {
                        return try check_generic_value(context, signature, parameters, mut moved,
                            child(parsed, arguments, 0u32), true, false)
                    }
                    if c0.as_slice() == b"core" && c1.as_slice() == b"intrinsics" &&
                        member_sp.as_slice() == b"fn_addr" &&
                        arguments.children.end - arguments.children.begin == 1u32 {
                        let address_of = try check_generic_value(context, signature, parameters, mut moved,
                            child(parsed, arguments, 0u32), false, false)
                        if unbounded_address_operand(context, signature, address_of) {
                            throw CheckError(CheckPhase.Type, item.span, "function address requires a function-pointer type or bound")
                        }
                        return GenericType.Store(scalar_to_store(Scalar.Usize))
                    }
                    if c0.as_slice() == b"core" && c1.as_slice() == b"ptr" &&
                        (member_sp.as_slice() == b"from_mut" || member_sp.as_slice() == b"from_ref") &&
                        arguments.children.end - arguments.children.begin == 1u32 {
                        let is_mut = member_sp.as_slice() == b"from_mut"
                        let acc = if is_mut { nylon_types.PointerAccess.Mut } else { nylon_types.PointerAccess.Read }
                        let av = try check_generic_value(context, signature, parameters, mut moved,
                            child(parsed, arguments, 0u32), false, false)
                        if gt_is_never(av) { return av }
                        match av {
                            GenericType.FixedArray(arr) => {
                                return GenericType.Store(context.types.store.thin_pointer(nylon_types.ThinPointer(acc, Pointee.Scalar(arr.element))).id())
                            },
                            GenericType.Store(atid) => {
                                let slot_opt = if let present(s) = context.types.store.generic_param_slot(atid) { present(s) }
                                    else if let present(s) = context.types.store.read_generic_param_slot(atid) { present(s) }
                                    else { context.types.store.mut_generic_param_slot(atid) }
                                if let present(slot) = slot_opt {
                                    return GenericType.Store(context.types.store.find_pointer_generic_param(acc, slot).or_panic())
                                }
                                if let present(sc) = gt_scalar(av) {
                                    return GenericType.Store(context.types.store.thin_pointer(nylon_types.ThinPointer(acc, Pointee.Scalar(sc))).id())
                                }
                                if let present(p) = gt_product(context.types.store, av) {
                                    return GenericType.Store(context.types.store.thin_pointer(nylon_types.ThinPointer(acc, Pointee.Product(p))).id())
                                }
                                if let present(arr) = context.types.store.array_of(DataType.Store(atid)) {
                                    return GenericType.Store(context.types.store.thin_pointer(nylon_types.ThinPointer(acc, Pointee.Scalar(arr.element))).id())
                                }
                            },
                            _ => {}
                        }
                    }
                }
                if components.len() == 3usize,
                    (member_sp.as_slice() == b"new" || member_sp.as_slice() == b"new_unchecked"),
                    let success(c0) = capture name(bytes, parsed, components[0usize]),
                    let success(c1) = capture name(bytes, parsed, components[1usize]),
                    let success(c2) = capture name(bytes, parsed, components[2usize]),
                    c0.as_slice() == b"core" && c1.as_slice() == b"pin" && c2.as_slice() == b"Pin",
                    unshadowed_core_module(context, context.owner.module_index, c0),
                    arguments.children.end - arguments.children.begin == 1u32 {
                    // Pinning leaves the value where it is, as `core.pin.pin` does above.
                    return try check_generic_value(context, signature, parameters, mut moved,
                        child(parsed, arguments, 0u32), true, false)
                }
                if let success(scope) = capture module_path_target(context, components.as_slice(), application.span) {
                    let target = try function_target(context, scope, member_sp, member.span)
                    if let present(at) = capturing {
                        return try check_effect_target(context, signature, parameters, mut moved, target, arguments, at)
                    }
                    if let present(result) = try check_plain_target(context, signature, parameters, mut moved, target, arguments, item.span) {
                        return result
                    }
                } else if !components.is_empty() {
                    let type_node = components[components.len() - 1usize]
                    let type_scope: usize? = if components.len() == 1usize {
                        present(context.owner.module_index)
                    } else if let success(s) = capture module_path_target(context, read components.as_slice()[0usize..components.len() - 1usize], application.span) {
                        present(s)
                    } else { none }
                    if let present(scope) = type_scope,
                        let success(type_sp) = capture name(bytes, parsed, type_node),
                        let success(present(target)) = capture static_method_declaration(context, scope, type_sp, type_node.span, member) {
                        if let present(at) = capturing {
                            return try check_effect_target(context, signature, parameters, mut moved, target, arguments, at)
                        }
                        if let present(result) = try check_plain_target(context, signature, parameters, mut moved, target, arguments, item.span) {
                            return result
                        }
                    }
                }
            }
        }
    }
    if !signature.implicit_read && application.kind.is(NodeKind.Field) {
        let base = node(parsed, child(parsed, application, 0u32))
        if base.kind.is(NodeKind.Name) {
            let spelling = try name(bytes, parsed, base)
            if moved.find_local(spelling.as_slice()).is_none(), let present(slot) = parameters.get(spelling) {
                let method = node(parsed, child(parsed, application, 1u32))
                let args = node(parsed, child(parsed, item, 1u32))
                let parameter = signature.parameters[*slot]
                if (if let GenericType.Store(ptid) = parameter { context.types.store.read_slice_generic_param_of(ptid).is_present() } else { false }) || gt_is_bytes(context.types.store, parameter) {
                    let member = try name(bytes, parsed, method)
                    if member.as_slice() != b"len" { throw unsupported(method.span) }
                    if args.children.begin != args.children.end {
                        throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
                    }
                    if let present(span) = capturing {
                        throw CheckError(CheckPhase.Effects, span, "try/capture requires a typed throwing expression")
                    }
                    return GenericType.Store(nylon_types.store.records.TypeId.usize())
                }
                if let GenericType.Store(ptid) = parameter, let present(index) = context.types.store.mut_generic_param_slot(ptid) {
                    return try check_generic_mut_method(context, signature, parameters, mut moved, index, method, args, capturing)
                }
                if let GenericType.Store(ptid) = parameter, let present(index) = context.types.store.read_generic_param_slot(ptid) {
                    return try check_generic_mut_method(context, signature, parameters, mut moved, index, method, args, capturing, none, false)
                }
                if let GenericType.Store(ptid) = parameter, let present(index) = context.types.store.generic_param_slot(ptid) {
                    return try check_generic_mut_method(context, signature, parameters, mut moved, index, method, args, capturing, none, true)
                }
            }
        }
    }
    if let present(span) = capturing, !signature.implicit_read, !application.kind.is(NodeKind.GenericApply) {
        throw unsupported(span)
    }
    if application.kind.is(NodeKind.Field) && (signature.implicit_read ||
        node(parsed, child(parsed, application, 0u32)).kind.is(NodeKind.Call) ||
        (try generic_place_root(context, signature, parameters, moved,
            node(parsed, child(parsed, application, 0u32)))).is_present()) {
        let base = node(parsed, child(parsed, application, 0u32))
        let method = node(parsed, child(parsed, application, 1u32))
        let method_name = try name(bytes, parsed, method)
        let args = node(parsed, child(parsed, item, 1u32))
        if method_name.as_slice() == b"as_mut" && args.children.begin == args.children.end && capturing.is_none() {
            return try check_generic_value(context, signature, parameters, mut moved,
                child(parsed, application, 0u32), false, false, none, true)
        }
        if method_name.as_slice() == b"is" && base.kind.is(NodeKind.Field) &&
            args.children.end - args.children.begin == 1u32 && capturing.is_none() {
            let actual = try check_generic_value(context, signature, parameters, mut moved,
                child(parsed, application, 0u32), false, false, none, true)
            let present(_) = gt_enum(context.types.store, actual) else { throw unsupported(base.span) }
            let argument = child(parsed, args, 0u32)
            let other = try check_generic_value(context, signature, parameters, mut moved, argument, false, false)
            try require_generic_type(context.types.store, other, actual, node(parsed, argument).span)
            return GenericType.Store(nylon_types.store.records.TypeId.bool())
        }
        if method_name.as_slice() == b"as_bytes" && args.children.begin == args.children.end && capturing.is_none() {
            let actual = try check_generic_value(context, signature, parameters, mut moved,
                child(parsed, application, 0u32), false, false, none, true)
            if gt_is_text(context.types.store, actual) { return GenericType.Store(context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic().id()) }
            if let GenericType.BorrowedText(origin) = actual { return GenericType.BorrowedBytes(origin) }
            if gt_is_never(actual) { return actual }
            let present(root) = try generic_place_root(context, signature, parameters, moved, base) else { throw unsupported(base.span) }
            return try check_generic_view_method(context, mut moved, actual, root, method)
        }
        let list_slice = if method_name.as_slice() != b"as_slice" { false }
            else if base.kind.is(NodeKind.Field) { true }
            else if base.kind.is(NodeKind.Name) {
                let spelling = try name(bytes, parsed, base)
                if let present(index) = moved.find_local(spelling.as_slice()) {
                    gt_read_product(context.types.store, moved.locals[index].value).is_present()
                } else if let present(slot) = parameters.get(spelling) {
                    gt_read_product(context.types.store, signature.parameters[*slot]).is_present()
                } else { false }
            } else { false }
        if method_name.as_slice() == b"partition_point" || list_slice {
            let received = try check_generic_value(context, signature, parameters, mut moved,
                child(parsed, application, 0u32), false, false, none, true)
            if list_slice {
                if args.children.begin != args.children.end { throw unsupported(args.span) }
                let present(element) = generic_list_element(context, received) else { throw unsupported(base.span) }
                if let GenericType.BorrowedProduct(_, origin) = received {
                    if let SliceElement.Byte = element { return GenericType.BorrowedBytes(origin) }
                    throw unsupported(base.span)
                }
                if gt_read_product(context.types.store, received).is_none() { throw unsupported(base.span) }
                if let SliceElement.Byte = element {
                    return GenericType.Store(context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic().id())
                }
                return GenericType.Store(context.types.store.find_backing_view(SliceBacking.Anonymous, element).or_panic().id())
            }
            let present(se) = gt_slice_element(context.types.store, received) else { throw unsupported(base.span) }
            let (pointee, parameter_type) = match se {
                SliceElement.Byte => (Pointee.Scalar(Scalar.U8), GenericType.Store(scalar_to_store(Scalar.U8))),
                SliceElement.Scalar(scalar) => (Pointee.Scalar(scalar), GenericType.Store(scalar_to_store(scalar))),
                SliceElement.Product(product) => (Pointee.Product(product), GenericType.Store(context.types.store.place(Pointee.Product(product), PointerAccess.Read).id())),
                SliceElement.Enumeration(id) => (Pointee.Enumeration(id), GenericType.Store(context.types.store.enumeration_data(id).id())),
                _ => { throw unsupported(base.span) }
            }
            let (parameter, predicate) = try partition_predicate(context, args, pointee)
            let scope = moved.locals.len()
            moved.bind(try name(bytes, parsed, node(parsed, parameter)), parameter_type)
            let result = try check_generic_value(context, signature, parameters, mut moved, predicate,
                false, false, present(Scalar.Bool))
            try require_generic_type(context.types.store, result, GenericType.Store(scalar_to_store(Scalar.Bool)), node(parsed, predicate).span)
            moved.restore(scope)
            return GenericType.Store(scalar_to_store(Scalar.Usize))
        }
        if !base.kind.is(NodeKind.Name) {
            if capturing.is_present() { throw unsupported(item.span) }
            let value = try check_generic_value(context, signature, parameters, mut moved,
                child(parsed, application, 0u32), false, false, none, true)
            if let GenericType.Store(vtid) = value {
                let mut_slot = if let present(i) = context.types.store.generic_param_slot(vtid) { present(i) }
                    else { context.types.store.mut_generic_param_slot(vtid) }
                if let present(index) = mut_slot {
                    return try check_generic_mut_method(context, signature, parameters, mut moved, index, method, args, capturing)
                }
                if let present(index) = context.types.store.read_generic_param_slot(vtid) {
                    return try check_generic_mut_method(context, signature, parameters, mut moved, index, method, args, capturing, none, false)
                }
            }
            if args.children.begin != args.children.end { throw unsupported(item.span) }
            if let present(result) = try generic_optional_method(context, mut moved, value, method_name, method.span, none) {
                return result
            }
            if method_name.as_slice() == b"len" || method_name.as_slice() == b"is_empty" {
                if let present(result) = generic_sequence_measure(context, value, method_name.as_slice() == b"is_empty") {
                    return result
                }
            }
            let root = try generic_place_root(context, signature, parameters, moved, base)
            if let present(owner) = gt_product(context.types.store, value),
                let present(result) = try check_concrete_plain_method(context, signature, parameters, mut moved,
                    root, value, false, owner, method, args) { return result }
            let present(root) = root else { throw unsupported(base.span) }
            return try check_generic_view_method(context, mut moved, value, root, method)
        }
        let spelling = try name(bytes, parsed, base)
        if let present(index) = moved.find_local(spelling.as_slice()) {
            let root = signature.parameters.len() + index
            let value = moved.locals[index].value
            try moved.require_live_view(value, moved.slots.len(), base.span)
            if moved.slots[root] { throw CheckError(CheckPhase.Ownership, base.span, "generic binding has already been moved") }
            if capturing.is_none() && args.children.begin == args.children.end,
                let present(result) = try generic_optional_method(context, mut moved, value, method_name, method.span, present(root)) {
                return result
            }
            if capturing.is_none() && args.children.begin == args.children.end &&
                (method_name.as_slice() == b"len" || method_name.as_slice() == b"is_empty"),
                let present(result) = generic_sequence_measure(context, value, method_name.as_slice() == b"is_empty") {
                return result
            }
            if let present(array) = gt_array(context.types.store, value) {
                if capturing.is_present() { throw unsupported(item.span) }
                let writable = method_name.as_slice() == b"split_at_mut"
                if (writable || method_name.as_slice() == b"split_at") && array.element.is(Scalar.U8) &&
                    args.children.end - args.children.begin == 1u32 {
                    if writable && !moved.locals[index].writable {
                        throw CheckError(CheckPhase.Ownership, base.span, "mutable slice requires a mutable array")
                    }
                    let middle = child(parsed, args, 0u32)
                    let offset = try check_generic_value(context, signature, parameters, mut moved, middle,
                        false, false, present(Scalar.Usize))
                    if gt_is_never(offset) { return offset }
                    try require_generic_type(context.types.store, offset, GenericType.Store(scalar_to_store(Scalar.Usize)), node(parsed, middle).span)
                    return GenericType.ByteHalves(root, writable)
                }
            }
            let present(owner) = gt_any_product(context.types.store, value) else { throw unsupported(base.span) }
            if let present(at) = capturing {
                if args.children.begin != args.children.end { throw unsupported(item.span) }
                return try check_local_effect_method(context, mut moved, index, owner, method, at)
            }
            let writable = moved.locals[index].writable
            if let present(result) = try check_concrete_plain_method(context, signature, parameters, mut moved,
                present(root), value, writable, owner, method, args) {
                return result
            }
            if args.children.begin != args.children.end { throw unsupported(item.span) }
            return try check_generic_view_method(context, mut moved, value, root, method)
        }
        let present(slot) = parameters.get(spelling) else { throw unsupported(base.span) }
        if (method_name.as_slice() == b"len" || method_name.as_slice() == b"is_empty") &&
            args.children.begin == args.children.end {
            if let present(result) = generic_sequence_measure(context, signature.parameters[*slot], method_name.as_slice() == b"is_empty") {
                return result
            }
        }
        let input = signature.parameters[*slot]
        let resolved_bound: interfaces.InterfaceId? = if let GenericType.ReadInterface(bound) = input {
            present(bound)
        } else if let GenericType.Store(itid) = input, let present(type_slot) = context.types.store.read_generic_param_slot(itid), has_resolved_obligations(signature.bounds[type_slot]) {
            var matched_bound: interfaces.InterfaceId? = none
            for ob in generic_obligations(signature.bounds[type_slot]) {
                if (capture inherited_read_contract(context.declarations, ob.contract, method_name, method.span)).is_success() {
                    if matched_bound.is_present() {
                        throw CheckError(CheckPhase.Type, Span(application.span.source, application.span.begin, method.span.end),
                            "ambiguous interface method; use explicit disambiguation")
                    }
                    matched_bound = present(ob.contract)
                }
            }
            if matched_bound.is_none() {
                throw CheckError(CheckPhase.Type, Span(application.span.source, application.span.begin, method.span.end),
                    "unresolved method for this receiver type")
            }
            matched_bound
        } else { none }
        let present(bound) = resolved_bound else {
            if capturing.is_present() { throw unsupported(item.span) }
            if let present(owner) = gt_any_product(context.types.store, input),
                !gt_mut_product(context.types.store, input).is_present(),
                let present(result) = try check_concrete_plain_method(context, signature, parameters, mut moved,
                    present(*slot), input, false, owner, method, args) { return result }
            if args.children.begin != args.children.end { throw unsupported(item.span) }
            return try check_generic_view_method(context, mut moved, input, *slot, method)
        }
        let scope = read context.declarations[context.owner.module_index]
        let access = node(parsed, scope.function_headers[context.owner.index].parameters[*slot]).operation
        if let present(operation) = access {
            let mode = parsed.tokens[operation as usize].span
            if read bytes[mode.begin as usize..mode.end as usize] == b"mut",
                let present(methods) = context.declarations[bound.module_index].interfaces.typed_methods(bound.index),
                let present(definition) = methods.get(method_name) {
                let contract_source = source_file(context.sources, bound.module_index)
                let shape = try interfaces.method_shape(contract_source.bytes.as_slice(), contract_source.syntax,
                    node(contract_source.syntax, *definition))
                if let interfaces.Receiver.Mut = shape.receiver_mode {
                    return try check_generic_mut_method(context, signature, parameters, mut moved, *slot, method, args,
                        capturing, present((bound, *definition)))
                }
            }
        }
        if let present(span) = capturing {
            throw CheckError(CheckPhase.Effects, span, "try/capture requires a typed throwing expression")
        }
        let declared = try inherited_read_contract(context.declarations, bound, method_name, method.span)
        let table = read context.declarations[declared.module_index].interfaces
        let present(contract) = table.read_contract(declared.index, method_name) else {
            panic("resolved superinterface method is not in its declaring interface")
        }
        let result = try table.read_result(contract, method.span)
        if args.children.end - args.children.begin != contract.parameters.len() as u32 {
            throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
        }
        for index in 0usize..contract.parameters.len() {
            let operand = child(parsed, args, index as u32)
            let interfaces.ContractParameter.Value(scalar) = contract.parameters[index] else {
                throw unsupported(node(parsed, operand).span)
            }
            let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false,
                false, present(scalar))
            try require_generic_type(context.types.store, actual, GenericType.Store(scalar_to_store(scalar)), node(parsed, operand).span)
        }
        if let present(scalar) = result.scalar() { return GenericType.Store(scalar_to_store(scalar)) }
        if contract.borrows_receiver() {
            let root = *slot
            let product = if let present((id, place_access)) = context.types.store.product_place(result), let PointerAccess.Read = place_access { id } else if let present(id) = context.types.store.read_byte_product_of(result) { id } else { throw unsupported(method.span) }
            let origin = moved.borrow_origin(root)
            return GenericType.BorrowedProduct(product, origin)
        }
        if projecting {
            if let present((product, place_access)) = context.types.store.product_place(result), let PointerAccess.Read = place_access { return GenericType.Store(context.types.store.place(Pointee.Product(product), PointerAccess.Read).id()) } else if let present(product) = context.types.store.read_byte_product_of(result) { return GenericType.Store(context.types.store.place(Pointee.Product(product), PointerAccess.Read).id()) }
        }
        throw unsupported(item.span)
    }
    if application.kind.is(NodeKind.Name) {
        let spelling = try name(bytes, parsed, application)
        if moved.find_local(spelling.as_slice()).is_none(), let present(slot) = parameters.get(spelling),
            let GenericType.DirectCallback(_, callback) = signature.parameters[*slot] {
            let args = node(parsed, child(parsed, item, 1u32))
            let expected_inputs = node(parsed, callback.inputs)
            if args.children.end - args.children.begin != expected_inputs.children.end - expected_inputs.children.begin {
                throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
            }
            for arg_pos in args.children.begin..args.children.end {
                let arg_id = parsed.children[arg_pos as usize]
                let _ = try check_generic_value(context, signature, parameters, mut moved, arg_id, false, false)
            }
            if callback.taking {
                if moved.slots[*slot] {
                    throw CheckError(CheckPhase.Ownership, application.span, "consuming callable may have been moved")
                }
                moved.slots[*slot] = true
            }
            return match callback.output {
                CallbackOutput.Parameter(slot) => GenericType.Store(context.types.store.find_generic_param(slot).or_panic()),
                CallbackOutput.Scalar(scalar) => GenericType.Store(scalar_to_store(scalar)),
                CallbackOutput.Deferred(output) => GenericType.DeferredResult(output)
            }
        }
        if moved.find_local(spelling.as_slice()).is_present() || parameters.contains_key(spelling) {
            throw unsupported(application.span)
        }
        let caller = context.owner.module_index
        let scope = macro_reference_scope(source, application.span.begin).or(caller)
        if !signature.constant, let success(target) = capture function_target(context, scope, spelling, application.span) {
            let arguments = node(parsed, child(parsed, item, 1u32))
            if let present(result) = try check_plain_target(context, signature, parameters, mut moved, target, arguments, item.span) {
                return result
            }
        }
        if let present((origin, slot)) = dependent_product_parts(signature.result),
            let present(target) = try constructor_target(context, context.owner.module_index, spelling, application.span),
            origin.is(target) {
            let definition = source_file(context.sources, origin.module_index)
            let header = read context.declarations[origin.module_index].products[origin.index]
            let args = node(parsed, child(parsed, item, 1u32))
            var index = 0u32
            for position in header.members.children.begin..header.members.children.end {
                let field = node(definition.syntax, definition.syntax.children[position as usize])
                if field.kind.is(NodeKind.Destructor) || field.kind.is(NodeKind.Function) { continue }
                if index >= args.children.end - args.children.begin {
                    throw CheckError(CheckPhase.Type, item.span, "constructor argument count does not match its fields")
                }
                let (_, annotation, exported) = try product_member(definition.bytes.as_slice(), definition.syntax, field)
                if !exported && !inside_module(context.sources, context.owner.module_index, origin.module_index) {
                    throw CheckError(CheckPhase.Name, application.span, "constructor has a private product field")
                }
                let ty = try dependent_constructor_field(context, origin, slot, annotation)
                let scalar = if let present(value) = gt_scalar(ty) { present(value) } else { none }
                let operand = child(parsed, args, index)
                let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, false, scalar)
                try require_generic_type(context.types.store, actual, ty, node(parsed, operand).span)
                index += 1u32
            }
            if index != args.children.end - args.children.begin {
                throw CheckError(CheckPhase.Type, item.span, "constructor argument count does not match its fields")
            }
            return signature.result
        }
        let target = try constructor_target(context, context.owner.module_index, spelling, application.span)
        if !signature.constant, let present(origin) = target,
            let present(alloc_root) = context.libraries.get(b"alloc".to_vec()),
            let present(str_mod) = declared_module(context.sources, *alloc_root, b"string".to_vec()),
            origin.module_index == str_mod.index,
            context.declarations[str_mod.index].products[origin.index].name.as_slice() == b"String",
            let present(fd) = context.declarations[str_mod.index].names.get(b"from_text".to_vec()) {
            let arguments = node(parsed, child(parsed, item, 1u32))
            if arguments.children.end - arguments.children.begin == 1u32 {
                let fn_decl = FunctionDeclaration(str_mod.index, *fd)
                if let present(result) = try check_plain_target(context, signature, parameters, mut moved, fn_decl, arguments, item.span) {
                    return result
                }
            }
        } else if let present(t_prod) = target,
            let present(custom_decl) = context.declarations[t_prod.module_index].constructors.get(t_prod.index) {
            let args = node(parsed, child(parsed, item, 1u32))
            if let present(result) = try check_plain_target(context, signature, parameters, mut moved, *custom_decl, args, item.span) {
                return result
            }
        }
        let present(product) = try generated_constructor(context, target, application.span, none, true) else {
            let args = node(parsed, child(parsed, item, 1u32))
            if signature.constant || args.children.end - args.children.begin != 1u32 ||
                macro_reference_scope(source, application.span.begin).is_present() { throw unsupported(application.span) }
            let actual = node(parsed, ungroup(parsed, child(parsed, args, 0u32)))
            if !actual.kind.is(NodeKind.Unary) { throw unsupported(actual.span) }
            let access = try operator_span(parsed, actual)
            if read bytes[access.begin as usize..access.end as usize] != b"mut" { throw unsupported(access) }
            let operand = node(parsed, ungroup(parsed, child(parsed, actual, 0u32)))
            if !operand.kind.is(NodeKind.Name) { throw unsupported(operand.span) }
            let binding = try name(bytes, parsed, operand)
            if moved.find_local(binding.as_slice()).is_present() { throw unsupported(operand.span) }
            let present(slot) = parameters.get(binding) else { throw unsupported(operand.span) }
            let present(product) = gt_mut_product(context.types.store, signature.parameters[*slot]) else {
                throw CheckError(CheckPhase.Ownership, operand.span, "mut view requires a mutable place")
            }
            let target = try function_target(context, context.owner.module_index, spelling, application.span)
            let owner = read context.declarations[target.module_index]
            let present(index) = owner.definition_ids[target.index] else { throw unsupported(application.span) }
            let function = read owner.functions[index]
            try require_call_safety(function.unsafe_call, moved.unsafe_context, item.span)
            if function.error.is_present() {
                throw CheckError(CheckPhase.Effects, item.span, "throwing call requires try or capture")
            }
            if function.parameters.len() != 1usize ||
                !function.parameters[0usize].is(context.types.store.place(Pointee.Product(product), PointerAccess.Mut)) {
                throw CheckError(CheckPhase.Type, actual.span, "argument does not match the parameter type")
            }
            let present(result) = function.result.scalar() else { throw unsupported(item.span) }
            return GenericType.Store(scalar_to_store(result))
        }
        let args = node(parsed, child(parsed, item, 1u32))
        try check_generic_copy_fields(context, signature, parameters, mut moved, product, args, application.span)
        return GenericType.Store(context.types.store.product_data(product).id())
    }
    if application.kind.is(NodeKind.Field) {
        let base = node(parsed, child(parsed, application, 0u32))
        let member = node(parsed, child(parsed, application, 1u32))
        let member_name = try name(bytes, parsed, member)
        let args = node(parsed, child(parsed, item, 1u32))
        var components = List<SyntaxNode>()
        var head = base
        while head.kind.is(NodeKind.Field) {
            components.push(node(parsed, child(parsed, head, 1u32)))
            head = node(parsed, child(parsed, head, 0u32))
        }
        if head.kind.is(NodeKind.Name) {
            let root_name = try name(bytes, parsed, head)
            if moved.find_local(root_name.as_slice()).is_none() && !parameters.contains_key(root_name) {
                components.push(head)
                components.reverse()
                if components.len() == 2usize,
                    let success(c0) = capture name(bytes, parsed, components[0usize]),
                    let success(c1) = capture name(bytes, parsed, components[1usize]) {
                    if c0.as_slice() == b"core" && c1.as_slice() == b"pin" &&
                        member_name.as_slice() == b"pin" &&
                        args.children.end - args.children.begin == 1u32 {
                        return try check_generic_value(context, signature, parameters, mut moved,
                            child(parsed, args, 0u32), true, false)
                    }
                    if c0.as_slice() == b"core" && c1.as_slice() == b"intrinsics" &&
                        member_name.as_slice() == b"fn_addr" &&
                        args.children.end - args.children.begin == 1u32 {
                        let address_of = try check_generic_value(context, signature, parameters, mut moved,
                            child(parsed, args, 0u32), false, false)
                        if unbounded_address_operand(context, signature, address_of) {
                            throw CheckError(CheckPhase.Type, item.span, "function address requires a function-pointer type or bound")
                        }
                        return GenericType.Store(nylon_types.store.records.TypeId.usize())
                    }
                }
                if let success(target_module) = capture module_path_target(context, components.as_slice(), base.span) {
                    if let success(target) = capture function_target(context, target_module, member_name, member.span) {
                        let target_header = read context.declarations[target.module_index].function_headers[target.index]
                        if let present(called) = target_header.generics.as_view() {
                            try require_call_safety(target_header.unsafe_call, moved.unsafe_context, item.span)
                            if signature.constant && !called.constant {
                                throw CheckError(CheckPhase.Type, member.span, "const function requires a const callee")
                            }
                            if capturing.is_none() && called.error.is_present() {
                                throw CheckError(CheckPhase.Effects, item.span, "throwing call requires try or capture")
                            }
                            if (args.children.end - args.children.begin) as usize != called.parameters.len() {
                                throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
                            }
                            var inferred = with_capacity<GenericType?>(called.names.len())
                            for _ in 0usize..called.names.len() { inferred.push(none) }
                            var completes = true
                            for pos in 0usize..called.parameters.len() {
                                let operand = child(parsed, args, pos as u32)
                                let formal = called.parameters[pos]
                                let expected_scalar = if let present(sc) = gt_scalar(formal) { present(sc) } else { none }
                                let consuming = called.takes[pos]
                                let actual = try check_generic_value(context, signature, parameters, mut moved,
                                    operand, false, consuming, expected_scalar)
                                if gt_is_never(actual) { completes = false }
                                if let GenericType.Store(ftid) = formal, let present(slot) = context.types.store.generic_param_slot(ftid) {
                                    if let present(prev) = inferred[slot] {
                                        try require_generic_type(context.types.store, actual, prev, node(parsed, operand).span)
                                    } else {
                                        inferred[slot] = present(actual)
                                    }
                                } else if let present(_) = gt_scalar(formal) {
                                    try require_generic_type(context.types.store, actual, formal, node(parsed, operand).span)
                                }
                            }
                            if !completes { return GenericType.Store(nylon_types.store.records.TypeId.never()) }
                            var remapped_args = with_capacity<GenericType>(called.names.len())
                            for slot in 0usize..called.names.len() {
                                let inf = inferred[slot]
                                remapped_args.push(inf.or(GenericType.Store(context.types.store.find_generic_param(slot).or_panic())))
                            }
                            let region_args = with_capacity<usize>(called.regions.len())
                            return try remap_generic_type(context, mut moved, called.result,
                                remapped_args.as_slice(), region_args.as_slice(), false, item.span)
                        }
                        if signature.constant {
                            throw CheckError(CheckPhase.Type, member.span, "const function requires a const callee")
                        }
                        if let present(result) = try check_plain_target(context, signature, parameters, mut moved, target, args, item.span) {
                            return result
                        }
                    }
                }
            }
        }
        if base.kind.is(NodeKind.GenericApply) {
            let owner_node = node(parsed, child(parsed, base, 0u32))
            if owner_node.kind.is(NodeKind.Name) {
                let owner_name = try name(bytes, parsed, owner_node)
                if let present(NominalType.Product(origin)) = try visible_nominal(context, context.owner.module_index, owner_name, owner_node.span) {
                    if let present(method_decl) = try inherent_method_declaration(context, InherentOwner.Product(origin), member, false) {
                        let method_header = read context.declarations[method_decl.module_index].function_headers[method_decl.index]
                        if method_header.method_receiver.is_none() {
                            try require_call_safety(method_header.unsafe_call, moved.unsafe_context, item.span)
                            if (args.children.end - args.children.begin) as usize != method_header.parameters.len() {
                                throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
                            }
                            for pos in args.children.begin..args.children.end {
                                let _ = try check_generic_value(context, signature, parameters, mut moved,
                                    parsed.children[pos as usize], false, false)
                            }
                            if let present(product_ref) = context.declarations[context.owner.module_index].product_applications.get(base.span.begin) {
                                let def_source = source_file(context.sources, method_decl.module_index)
                                let ret_node = node(def_source.syntax, method_header.result)
                                if ret_node.kind.is(NodeKind.TypeOptional) {
                                    return GenericType.Store(context.types.store.find_optional_data(nylon_types.CopyPayload.Product(*product_ref)).or_panic().id())
                                }
                                return GenericType.Store(context.types.store.product_data(*product_ref).id())
                            }
                            return GenericType.Store(context.types.store.product_data(origin).id())
                        }
                    }
                }
            }
        }
    }
    if !application.kind.is(NodeKind.GenericApply) { throw unsupported(application.span) }
    let callee = node(parsed, child(parsed, application, 0u32))
    if let present(root) = take try intrinsic_root(context, callee, b"variant_ordinal", b"intrinsics"),
        moved.find_local(root.as_slice()).is_none(),
        !parameters.contains_key(root),
        unshadowed_core_module(context, context.owner.module_index, root) {
        let args = node(parsed, child(parsed, item, 1u32))
        if args.children.end - args.children.begin != 1u32 {
            throw CheckError(CheckPhase.Type, args.span, "primitive operation requires exactly one operand")
        }
        let _ = try check_generic_value(context, signature, parameters, mut moved, child(parsed, args, 0u32), false, false)
        return GenericType.Store(scalar_to_store(Scalar.Usize))
    }
    if let present((root, identity)) = take try type_query(context, callee),
        moved.find_local(root.as_slice()).is_none(),
        !parameters.contains_key(root),
        macro_reference_scope(source, callee.span.begin).is_none(),
        unshadowed_core_module(context, context.owner.module_index, root) {
        if let present(at) = capturing {
            throw CheckError(CheckPhase.Effects, at, "try/capture requires a typed throwing expression")
        }
        let args = node(parsed, child(parsed, item, 1u32))
        let ty = try type_query_annotation(parsed, application, args)
        if (try generic_parameter(bytes, parsed, ty, signature.names)).is_none() {
            if identity { let _ = try checked_type_identity(context, ty) }
            else { let _ = try generic_call_argument(context, ty) }
        }
        return if identity { GenericType.Store(nylon_types.store.records.TypeId.u64()) } else { GenericType.Store(context.types.store.find_text_data(SliceBacking.Static).or_panic().id()) }
    }
    let is_null_mut = try core_ptr_fn(context, callee, b"null_mut")
    if is_null_mut || (try core_ptr_fn(context, callee, b"null")) {
        if let present(at) = capturing {
            throw CheckError(CheckPhase.Effects, at, "try/capture requires a typed throwing expression")
        }
        let args = node(parsed, child(parsed, item, 1u32))
        if args.children.begin != args.children.end {
            throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
        }
        let type_args = node(parsed, child(parsed, application, 1u32))
        if type_args.children.end - type_args.children.begin != 1u32 {
            throw CheckError(CheckPhase.Type, type_args.span, "generic argument count does not match its type parameters")
        }
        let ty = try generic_type_argument(parsed, child(parsed, type_args, 0u32))
        let acc = if is_null_mut { PointerAccess.Mut } else { PointerAccess.Read }
        if let present(slot) = try generic_parameter(bytes, parsed, ty, signature.names) {
            return GenericType.Store(context.types.store.find_pointer_generic_param(acc, slot).or_panic())
        }
        let pt = try product_pointee(context.sources, context.declarations, context.mounts,
            context.libraries, context.owner.module_index, none, ty)
        return GenericType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(acc, pt)))
    }
    let caller_module = context.owner.module_index
    let scope = macro_reference_scope(source, callee.span.begin).or(caller_module)
    let target = if callee.kind.is(NodeKind.Field) {
        let owner = node(parsed, child(parsed, callee, 0u32))
        if !owner.kind.is(NodeKind.Name) { throw unsupported(owner.span) }
        let spelling = try name(bytes, parsed, owner)
        if moved.find_local(spelling.as_slice()).is_present() || parameters.contains_key(spelling) {
            throw unsupported(owner.span)
        }
        for parameter in signature.names.as_slice() {
            if parameter.as_slice() == spelling.as_slice() { throw unsupported(owner.span) }
        }
        let member = node(parsed, child(parsed, callee, 1u32))
        let present(method) = try static_method_declaration(context, scope, spelling, owner.span, member) else {
            let msp = try name(bytes, parsed, member)
            if let success(present(NominalType.Product(prod))) = capture visible_nominal(context, scope, spelling, owner.span),
                has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                    context.libraries, prod, msp, false) {
                let args = node(parsed, child(parsed, item, 1u32))
                for ai in 0u32..(args.children.end - args.children.begin) {
                    let _ = try check_generic_value(context, signature, parameters, mut moved, child(parsed, args, ai), false, false)
                }
                return GenericType.DeferredResult(child(parsed, callee, 0u32))
            }
            throw unsupported(callee.span)
        }
        method
    } else {
        if !callee.kind.is(NodeKind.Name) { throw unsupported(callee.span) }
        let spelling = try name(bytes, parsed, callee)
        if moved.find_local(spelling.as_slice()).is_present() || parameters.contains_key(spelling) {
            throw unsupported(callee.span)
        }
        if let success(present(NominalType.Product(origin))) = capture visible_nominal(context, scope, spelling, callee.span),
            !context.declarations[origin.module_index].products[origin.index].parameters.is_empty() {
            if let present(at) = capturing {
                throw CheckError(CheckPhase.Effects, at, "try/capture requires a typed throwing expression")
            }
            let args = node(parsed, child(parsed, item, 1u32))
            for pos in args.children.begin..args.children.end {
                let _ = try check_generic_value(context, signature, parameters, mut moved, parsed.children[pos as usize], false, true)
            }
            if let present(product_ref) = context.declarations[scope].product_applications.get(application.span.begin) {
                return GenericType.Store(context.types.store.product_data(*product_ref).id())
            }
            let type_args = node(parsed, child(parsed, application, 1u32))
            var uses_generic = false
            for tpos in type_args.children.begin..type_args.children.end {
                let raw_t = node(parsed, parsed.children[tpos as usize])
                if raw_t.kind.is(NodeKind.TypeRegionArgument) { continue }
                let targ = try generic_type_argument(parsed, parsed.children[tpos as usize])
                if (try generic_parameter(bytes, parsed, targ, signature.names)).is_present() {
                    uses_generic = true
                    break
                }
            }
            if uses_generic {
                return GenericType.Store(context.types.store.product_data(origin).id())
            }
            moved.product_demand = present(ProductDemand.GenericApplyProduct(scope, child(parsed, item, 0u32), application.span))
            throw unsupported(application.span)
        }
        try function_target(context, scope, spelling, callee.span)
    }
    let header = read context.declarations[target.module_index].function_headers[target.index]
    let present(called) = header.generics.as_view() else {
        throw CheckError(CheckPhase.Type, callee.span, "function does not take type arguments")
    }
    if called.implicit_read { throw unsupported(application.span) }
    try require_call_safety(header.unsafe_call, moved.unsafe_context, item.span)
    if signature.constant && !called.constant {
        throw CheckError(CheckPhase.Type, callee.span, "const function requires a const callee")
    }
    let types = node(parsed, child(parsed, application, 1u32))
    let region_count = called.regions.len()
    var inferred_regions = with_capacity<usize?>(region_count)
    var explicit_region_count = 0usize
    for position in types.children.begin..types.children.end {
        let argument = node(parsed, parsed.children[position as usize])
        if !argument.kind.is(NodeKind.TypeRegionArgument) { continue }
        if explicit_region_count == region_count {
            throw CheckError(CheckPhase.Region, argument.span, "excess explicit region arguments")
        }
        if argument.children.end - argument.children.begin != 1u32 { throw unsupported(argument.span) }
        let region_name = node(parsed, child(parsed, argument, 0u32))
        inferred_regions.push(present(try generic_region(bytes, parsed, region_name, signature.regions)))
        explicit_region_count += 1usize
    }
    while inferred_regions.len() < region_count {
        inferred_regions.push(none)
    }
    if (types.children.end - types.children.begin) as usize - explicit_region_count != called.names.len() {
        throw CheckError(CheckPhase.Type, types.span, "generic argument count does not match its type parameters")
    }
    var arguments = with_capacity<GenericType>(called.names.len())
    var unchanged = true
    for position in types.children.begin..types.children.end {
        let id = parsed.children[position as usize]
        if node(parsed, id).kind.is(NodeKind.TypeRegionArgument) { continue }
        let index = arguments.len()
        if let present(parameter) = called.const_parameters.get(index) {
            let operand = try constant_argument(parsed, id)
            let actual = try check_generic_value(context, signature, parameters, mut moved, operand,
                false, false, present(parameter.scalar))
            try require_generic_type(context.types.store, actual, GenericType.Store(scalar_to_store(parameter.scalar)), node(parsed, operand).span)
            arguments.push(GenericType.Store(scalar_to_store(parameter.scalar)))
            unchanged = false
            continue
        }
        let argument = try generic_type_argument(parsed, id)
        let bound = read called.bounds[index]
        if bound.callback.is_present() { throw unsupported(argument.span) }
        if let present(slot) = try generic_parameter(bytes, parsed, argument, signature.names) {
            try require_generic_bounds(bound, signature.bounds[slot].unsized,
                signature.bounds[slot].static_bound.is_present(), argument.span)
            try require_generic_marker_bounds(bound, signature.bounds[slot], argument.span)
            unchanged = unchanged && slot == index
            arguments.push(GenericType.Store(context.types.store.find_generic_param(slot).or_panic()))
        } else if argument.kind.is(NodeKind.TypeApply) &&
            (try contains_generic_parameter(bytes, parsed, argument, signature.names)) &&
            bound.callback.is_none() && all_marker_obligations(context.declarations, bound) {
            let head = node(parsed, child(parsed, argument, 0u32))
            let present(nominal) = try annotation_nominal(context.sources, context.declarations,
                context.package_mounts[context.sources[context.owner.module_index].package_index],
                context.libraries, context.owner.module_index, head) else { throw unsupported(argument.span) }
            match nominal {
                NominalType.Product(origin) => {
                    arguments.push(GenericType.Store(context.types.store.product_data(origin).id()))
                },
                NominalType.Enumeration(origin) => {
                    arguments.push(GenericType.Store(context.types.store.enumeration_data(origin).id()))
                },
                _ => { throw unsupported(argument.span) }
            }
            unchanged = false
        } else {
            let concrete = try generic_call_argument(context, argument)
            try require_concrete_bounds(context, bound, concrete, argument.span)
            let GenericArgument.Store(tid) = concrete else { throw unsupported(argument.span) }
            let present(ty) = context.types.store.identity_pointee(TypeIdentity.Store(tid)) else { throw unsupported(argument.span) }
            arguments.push(match ty {
                Pointee.Scalar(scalar) => GenericType.Store(scalar_to_store(scalar)),
                Pointee.Product(product) => GenericType.Store(context.types.store.product_data(product).id()),
                Pointee.Enumeration(id) => GenericType.Store(context.types.store.enumeration_data(id).id()),
                _ => { throw unsupported(argument.span) }
            })
            unchanged = false
        }
    }
    var pre_regions = with_capacity<usize>(region_count)
    for ri in 0usize..region_count {
        let r = inferred_regions[ri]
        pre_regions.push(r.or(0usize))
    }
    for index in 0usize..arguments.len() {
        if let GenericType.Store(atid) = arguments[index], let present(slot) = context.types.store.generic_param_slot(atid),
            has_resolved_obligations(called.bounds[index]) {
            for obligation in generic_obligations(called.bounds[index]) {
                if !unchanged { throw unsupported(types.span) }
                try require_abstract_interface(signature.bounds[slot], obligation, pre_regions.as_slice(), types.span)
            }
        }
    }
    let args = node(parsed, child(parsed, item, 1u32))
    let supplied = (args.children.end - args.children.begin) as usize
    let decl_parsed = read source_file(context.sources, target.module_index).syntax
    if supplied > called.parameters.len() ||
        (supplied < called.parameters.len() && supplied < required_parameter_count(decl_parsed, header.parameters)) {
        throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
    }
    var completes = true
    for index in 0usize..supplied {
        let operand = child(parsed, args, index as u32)
        let span = node(parsed, operand).span
        let param_ty = called.parameters[index]
        if let GenericType.Store(ptid) = param_ty, let present((_, region_slot)) = context.types.store.read_slice_generic_param_of(ptid),
            region_slot < inferred_regions.len() && inferred_regions[region_slot].is_none() {
            let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false,
                called.takes[index], none, true)
            let guessed_region = if let GenericType.Store(act_tid) = actual,
                let present((_, r)) = context.types.store.read_slice_generic_param_of(act_tid) { r } else { 0usize }
            inferred_regions[region_slot] = present(guessed_region)
            var current_regions = with_capacity<usize>(region_count)
            for ri in 0usize..region_count { let r = inferred_regions[ri]; current_regions.push(r.or(0usize)) }
            let required = try remap_generic_type(context, mut moved, param_ty, arguments.as_slice(),
                current_regions.as_slice(), unchanged, span)
            try require_generic_type(context.types.store, actual, required, span)
            if gt_is_never(actual) {
                if index + 1usize != supplied { throw unsupported(span) }
                completes = false
            }
            continue
        }
        var current_regions = with_capacity<usize>(region_count)
        for ri in 0usize..region_count { let r = inferred_regions[ri]; current_regions.push(r.or(0usize)) }
        let required = try remap_generic_type(context, mut moved, param_ty, arguments.as_slice(),
            current_regions.as_slice(), unchanged, span)
        let expected = if let present(scalar) = gt_scalar(required) { present(scalar) } else { none }
        let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false,
            called.takes[index], expected)
        try require_generic_type(context.types.store, actual, required, span)
        if gt_is_never(actual) {
            if index + 1usize != supplied { throw unsupported(span) }
            completes = false
        }
    }
    var region_arguments = with_capacity<usize>(region_count)
    for ri in 0usize..region_count {
        let r = inferred_regions[ri]
        region_arguments.push(r.or(0usize))
    }
    let result = try remap_generic_type(context, mut moved, called.result, arguments.as_slice(), region_arguments.as_slice(), unchanged, item.span)
    if let present(at) = capturing {
        let present(error) = called.error else {
            throw CheckError(CheckPhase.Effects, at, "try/capture requires a typed throwing expression")
        }
        let problem = try remap_generic_type(context, mut moved, error, arguments.as_slice(), region_arguments.as_slice(), unchanged, item.span)
        let ok = try generic_capture_payload(context, result, item.span)
        let err = try generic_capture_payload(context, problem, item.span)
        if completes { return GenericType.CapturedOutcome(ok, err) }
    } else {
        if called.error.is_present() {
            throw CheckError(CheckPhase.Effects, item.span, "throwing call requires try or capture")
        }
        if completes { return result }
    }
    GenericType.Store(nylon_types.store.records.TypeId.never())
}

fn check_generic_projection<region r>(read context: Context<region r>, read signature: GenericSignature,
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
                            _ => { throw unsupported(arg.span) }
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
                        _ => { throw unsupported(annotation.span) }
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
                super.super.InterfaceRequirement(slot + 0usize, contract, take positional, take concrete_positional,
                    take equalities, Map<usize, super.super.RegionalEquality>(), Map<usize, usize>()), regions.as_slice(), annotation.span)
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
            if shape.type_binder.is_present() { throw unsupported(member.span) }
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
                        _ => { throw unsupported(formal_ann.span) }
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
                    _ => { throw unsupported(result.span) }
                }
            }
            if let present(err_id) = shape.error {
                let err_node = node(source.syntax, err_id)
                let err_payload = match try product_pointee(context.sources, context.declarations, context.package_mounts[context.sources[contract.module_index].package_index],
                    context.libraries, contract.module_index, none, err_node) {
                    Pointee.Scalar(sc) => EffectPayload.Value(nylon_types.CopyPayload.Scalar(sc)),
                    Pointee.Product(id) => EffectPayload.Value(nylon_types.CopyPayload.Product(id)),
                    Pointee.Enumeration(id) => EffectPayload.Value(nylon_types.CopyPayload.Enumeration(id)),
                    _ => { throw unsupported(err_node.span) }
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
                    throw unsupported(result.span)
                }
                return GenericType.CapturedOutcome(ok_payload, GenericPayload.Concrete(err_payload))
            }
            return ok_type
        }
    }
    let present((scope, identifier)) = try generic_nominal_scope(context, signature, parameters, moved, base) else {
        throw unsupported(base.span)
    }
    let spelling = try name(bytes, parsed, identifier)
    let receiver_type = match try visible_nominal(context, scope, spelling, base.span) {
        present(NominalType.Product(product)) => interfaces.Target.Product(product),
        present(NominalType.Enumeration(id)) => interfaces.Target.Enumeration(id),
        _ => {
            let present(scalar) = primitive_scalar(spelling.as_slice()) else { throw unsupported(base.span) }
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
        throw unsupported(item.span)
    }
    result
}

fn check_generic_variant<region r>(read context: Context<region r>, read signature: GenericSignature,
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
        let present(required) = described else { throw unsupported(at) }
        let expected = if let present(scalar) = gt_scalar(required) { present(scalar) } else { none }
        let consuming = context.owns_value(present(ValueType.from_data(context.types.store, field)))
        let actual = try check_generic_value(context, signature, parameters, mut moved, argument, false, consuming, expected)
        if gt_is_never(actual) { return actual }
        try require_generic_type(context.types.store, actual, required, at)
    }
    GenericType.Store(context.types.store.enumeration_data(id).id())
}

fn generic_enum_owner<region r>(read context: Context<region r>, read signature: GenericSignature,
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

fn generic_place_root<region r>(read context: Context<region r>, read signature: GenericSignature,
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

fn check_generic_view_method<region r>(read context: Context<region r>, mut moved: GenericMoves,
    value: GenericType, root: usize, member: SyntaxNode): GenericType throws CheckError {
    let present(owner) = gt_any_product(context.types.store, value) else {
        throw unsupported(member.span)
    }
    let present(target) = try inherent_method_declaration(context, InherentOwner.Product(owner), member, true) else {
        let spelling = try name(context.source.bytes.as_slice(), context.source.syntax, member)
        if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
            context.libraries, owner, spelling, false) {
            moved.product_demand = present(ProductDemand.GenericMethod(owner, take spelling, member.span))
        }
        throw unsupported(member.span)
    }
    let declarations = read context.declarations[target.module_index]
    let present(index) = declarations.definition_ids[target.index] else { throw unsupported(member.span) }
    let function = read declarations.functions[index]
    try require_call_safety(function.unsafe_call, moved.unsafe_context, member.span)
    if function.parameters.len() != 1usize || function.error.is_present() ||
        (!function.parameters[0usize].is(context.types.store.place(Pointee.Product(owner), PointerAccess.Read)) &&
            !function.parameters[0usize].is(context.types.store.read_byte_product(owner))) { throw unsupported(member.span) }
    if let present(scalar) = function.result.scalar() { return GenericType.Store(scalar_to_store(scalar)) }
    let header = read declarations.function_headers[target.index]
    let source = source_file(context.sources, target.module_index)
    let result = node(source.syntax, header.result)
    if (try receiver_borrow_payload(source.bytes.as_slice(), source.syntax, result)).is_none() { throw unsupported(member.span) }
    let origin = if let GenericType.BorrowedProduct(_, origin) = value { origin } else { moved.borrow_origin(root) }
    if let present((product, place_access)) = context.types.store.product_place(function.result), let PointerAccess.Read = place_access { GenericType.BorrowedProduct(product, origin) } else if let present(product) = context.types.store.read_byte_product_of(function.result) { GenericType.BorrowedProduct(product, origin) } else if let present(SliceBacking.Anonymous) = context.types.store.text_backing_of(function.result) { GenericType.BorrowedText(origin) } else if let present((SliceElement.Byte, SliceBacking.Anonymous)) = context.types.store.tracked_slice_of(function.result) { GenericType.BorrowedBytes(origin) } else { throw unsupported(member.span) }
}

fn check_concrete_plain_method<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, root: usize?, receiver_value: GenericType,
    writable: bool, owner: ProductId,
    method: SyntaxNode, arguments: SyntaxNode): GenericType? throws CheckError {
    let span = method.span
    if let present(declaration) = try inherent_method_declaration(context, InherentOwner.Product(owner), method, true) {
        let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
        if let present(contract) = header.generics.as_view(), contract.implicit_read {
            let present(formal) = header.method_receiver else { throw unsupported(span) }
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
            throw unsupported(span)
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
        let present(slot) = root else { throw unsupported(span) }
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
        let present(required) = concrete_generic_type_data(context.types.store, parameter) else { throw unsupported(at) }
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

fn generic_optional_method<region r>(read context: Context<region r>, mut moved: GenericMoves, value: GenericType,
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

fn concrete_generic_type_data(read store: nylon_types.TypeStore, value: DataType): GenericType? {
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

fn generic_read_product_matches(read store: nylon_types.TypeStore, actual: GenericType, required: GenericType): bool {
    let present(product) = gt_read_product(store, required) else { return false }
    let present(id) = gt_any_product(store, actual) else { return false }
    product.module_index == id.module_index && product.index == id.index
}

fn check_local_effect_method<region r>(read context: Context<region r>, mut moved: GenericMoves,
    index: usize, owner: ProductId, method: SyntaxNode, span: Span): GenericType throws CheckError {
    let inherent = try inherent_instance_target(context, InherentOwner.Product(owner), method)
    let (receiver_type, output, error) = if let present(target) = inherent {
        let function = read context.declarations[target.module_index].functions[target.index]
        try require_call_safety(function.unsafe_call, moved.unsafe_context, method.span)
        if function.parameters.len() != 1usize || function.result_source.is_present() { throw unsupported(method.span) }
        (function.parameters[0usize], function.result, function.error)
    } else {
        let spelling = try name(context.source.bytes.as_slice(), context.source.syntax, method)
        let module_index = owner.module_index
        let contract = try context.declarations[module_index].interfaces.typed_instance_contract(owner, spelling, method.span)
        let present((declaration, contract_index, instance)) = contract else { throw unsupported(method.span) }
        let source = source_file(context.sources, module_index)
        let shape = try interfaces.method_shape(source.bytes.as_slice(), source.syntax, node(source.syntax, declaration))
        let access = shape.receiver_mode
        if let interfaces.Receiver.Read | interfaces.Receiver.Mut = access {} else { throw unsupported(method.span) }
        try require_call_safety(shape.unsafe_call, moved.unsafe_context, method.span)
        let (inputs, output, error, source) = try typed_interface_signature(context.types.store, context.sources, context.declarations,
            context.layouts, context.package_mounts, context.libraries, module_index, present(interfaces.Target.Product(owner)),
            shape, present((interfaces.InterfaceId(module_index, contract_index), instance)))
        if inputs.len() != 1usize || source.is_present() { throw unsupported(method.span) }
        (inputs[0usize], output, error)
    }
    if context.types.store.is_receiver_borrow(output) { throw unsupported(method.span) }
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
        throw unsupported(method.span)
    }
    let present(error) = error else {
        throw CheckError(CheckPhase.Effects, span, "try/capture requires a typed throwing expression")
    }
    if context.types.store.is_receiver_borrow(error) { throw unsupported(method.span) }
    let present(ok) = context.types.store.effect_payload(output) else { throw unsupported(method.span) }
    let present(err) = context.types.store.effect_payload(error) else { throw unsupported(method.span) }
    GenericType.CapturedOutcome(GenericPayload.Concrete(ok), GenericPayload.Concrete(err))
}

fn check_generic_block<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode, tail: bool, expected: Scalar?): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let mark = moved.locals.len()
    var result = GenericType.Store(nylon_types.store.records.TypeId.unit())
    for position in item.children.begin..item.children.end {
        let statement = parsed.children[position as usize]
        let syntax = node(parsed, statement)
        let last = position + 1u32 == item.children.end
        let returns = syntax.kind.is(NodeKind.Return)
        let produces = last && !syntax.semicolon
        let actual = try check_generic_value(context, signature, parameters, mut moved, statement,
            tail && (produces || returns), false, if produces || returns { expected } else { none })
        if gt_is_never(actual) {
            if !last { throw unsupported(node(parsed, parsed.children[(position + 1u32) as usize]).span) }
            result = actual
        } else if produces { result = actual }
    }
    try moved.require_live_view(result, signature.parameters.len() + mark, item.span)
    moved.restore(mark)
    result
}

fn check_generic_binding<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let op = try operator_span(parsed, item)
    let spelling = read bytes[op.begin as usize..op.end as usize]
    let writable = spelling == b"var"
    if (spelling != b"let" && !writable) ||
        item.children.end - item.children.begin != 2u32 { throw unsupported(item.span) }
    let pattern_id = child(parsed, item, 0u32)
    let pattern = node(parsed, pattern_id)
    let initial = child(parsed, item, 1u32)
    if node(parsed, initial).kind.is(NodeKind.LetElse) { throw unsupported(node(parsed, initial).span) }
    let actual = try check_generic_value(context, signature, parameters, mut moved, initial, false, false)
    if let GenericType.Store(atid) = actual, context.types.store.generic_param_slot(atid).is_present() {
        let value = ungroup(parsed, initial)
        if node(parsed, value).kind.is(NodeKind.Name) {
            let _ = try check_generic_value(context, signature, parameters, mut moved, value, false, true)
        } else if !node(parsed, value).kind.is(NodeKind.Call) && !node(parsed, value).kind.is(NodeKind.Unary) {
            throw unsupported(node(parsed, initial).span)
        }
    }
    if pattern.kind.is(NodeKind.PatternWildcard) {
        return if gt_is_never(actual) { actual } else { GenericType.Store(nylon_types.store.records.TypeId.unit()) }
    }
    if writable {
        if !pattern.kind.is(NodeKind.Name) { throw unsupported(pattern.span) }
        let writable_ok = match actual {
            GenericType.ConstArray(_, _, _) | GenericType.FixedArray(_) | GenericType.DirectCallback(_, _) => true,
            GenericType.Store(tid) => {
                context.types.store.generic_param_slot(tid).is_present() ||
                    store_scalar(tid).is_present() || context.types.store.product_of(DataType.Store(tid)).is_present() ||
                    context.types.store.region_product_of(DataType.Store(tid)).is_present() ||
                    context.types.store.array_of(DataType.Store(tid)).is_present()
            },
            _ => false
        }
        if !writable_ok { throw unsupported(node(parsed, initial).span) }
    }
    if pattern.kind.is(NodeKind.PatternTuple) {
        if gt_is_never(actual) { return actual }
        try bind_generic_pattern(context, mut moved, pattern_id, actual)
        return GenericType.Store(nylon_types.store.records.TypeId.unit())
    }
    if !pattern.kind.is(NodeKind.Name) { throw unsupported(pattern.span) }
    if gt_is_never(actual) { return actual }
    if let present(product) = gt_product(context.types.store, actual) {
        if !context.layouts[product.module_index][product.index].value_eligible &&
            !owned_product_value(context.types.store, context.declarations, context.layouts, product) {
            throw unsupported(node(parsed, initial).span)
        }
    }
    let bindable = match actual {
        GenericType.Store(tid) => !context.types.store.is_symbolic_generic_type(tid) || context.types.store.generic_param_slot(tid).is_present(),
        GenericType.RefCell(_) | GenericType.ConstArray(_, _, _) | GenericType.FixedArray(_) | GenericType.DirectCallback(_, _) | GenericType.BorrowedProduct(_, _) | GenericType.BorrowedText(_) | GenericType.BorrowedBytes(_) | GenericType.Outcome(_, _) | GenericType.CapturedOutcome(_, _) => true,
        _ => false
    }
    if !bindable { throw unsupported(node(parsed, initial).span) }
    moved.bind(try name(bytes, parsed, pattern), actual, writable)
    GenericType.Store(nylon_types.store.records.TypeId.unit())
}

fn check_generic_conditions<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let source = context.source
    var can_skip = false
    for position in item.children.begin..item.children.end {
        let clause = parsed.children[position as usize]
        let value = try check_generic_value(context, signature, parameters, mut moved, clause,
            false, false, present(Scalar.Bool))
        if gt_is_never(value) {
            return if can_skip { GenericType.Store(nylon_types.store.records.TypeId.bool()) } else { value }
        }
        try require_generic_type(context.types.store, value, GenericType.Store(nylon_types.store.records.TypeId.bool()), node(parsed, clause).span)
        can_skip = can_skip || literal_condition(source, clause) != present(true)
    }
    GenericType.Store(nylon_types.store.records.TypeId.bool())
}

fn check_generic_condition<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let pattern = node(parsed, child(parsed, item, 0u32))
    let input = child(parsed, item, 1u32)
    let value = try check_generic_value(context, signature, parameters, mut moved, input, false, false)
    if gt_is_never(value) { return value }
    let present(payload) = gt_optional(context.types.store, value) else { throw unsupported(node(parsed, input).span) }
    if !pattern.kind.is(NodeKind.PatternVariant) { throw unsupported(pattern.span) }
    let spelling = try name(bytes, parsed, node(parsed, child(parsed, pattern, 0u32)))
    let absent = try optional_pattern(spelling.as_slice(), pattern.children.end - pattern.children.begin, pattern.span)
    if !absent {
        let binding = child(parsed, pattern, 1u32)
        if !node(parsed, binding).kind.is(NodeKind.PatternWildcard) {
            let present(element) = context.types.store.effect_payload(context.types.store.copy_value_type(payload)) else { throw unsupported(pattern.span) }
            try bind_generic_pattern(context, mut moved, binding, try generic_payload(context.types.store, element, pattern.span))
        }
    }
    GenericType.Store(nylon_types.store.records.TypeId.bool())
}

fn check_generic_while<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let source = context.source
    let conditional = item.kind.is(NodeKind.While)
    if item.children.end - item.children.begin != (if conditional { 2u32 } else { 1u32 }) { throw unsupported(item.span) }
    let block = parsed.children[(item.children.end - 1u32) as usize]
    let condition = if conditional { present(child(parsed, item, 0u32)) } else { none }
    let literal = if let present(id) = condition { literal_condition(source, id) } else { present(true) }
    let mark = moved.locals.len()
    var entry = moved.slots.as_slice().to_vec()
    loop {
        if let present(id) = condition {
            let test = try check_generic_value(context, signature, parameters, mut moved, id, false, false, present(Scalar.Bool))
            if gt_is_never(test) {
                moved.restore(mark)
                return test
            }
            try require_generic_type(context.types.store, test, GenericType.Store(nylon_types.store.records.TypeId.bool()), node(parsed, id).span)
        }
        let count = entry.len()
        var exit = moved.slots.as_slice()[..count].to_vec()
        moved.loops.push(GenericLoop(count, none, none))
        let iteration = try check_generic_value(context, signature, parameters, mut moved, block, false, false)
        moved.restore(mark)
        let transfers = moved.loops.pop().or_panic()
        if literal == present(false) {
            moved.slots = take exit
            return GenericType.Store(nylon_types.store.records.TypeId.unit())
        }
        var changed = false
        if gt_is_never(iteration) {} else {
            changed = merge_generic_slots(mut entry, moved.slots)
        }
        if let present(backedge) = transfers.continues.as_view() {
            changed = merge_generic_slots(mut entry, backedge) || changed
        }
        if changed {
            moved.slots = entry.as_slice().to_vec()
            continue
        }
        if let present(leaving) = transfers.breaks.as_view() {
            let _ = merge_generic_slots(mut exit, leaving)
        } else if literal == present(true) {
            return GenericType.Store(nylon_types.store.records.TypeId.never())
        }
        moved.slots = take exit
        return GenericType.Store(nylon_types.store.records.TypeId.unit())
    }
}

fn check_generic_for<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode): GenericType throws CheckError {
    let parsed = read context.source.syntax
    if item.children.end - item.children.begin != 3u32 { throw unsupported(item.span) }
    let pattern = child(parsed, item, 0u32)
    let operand = child(parsed, item, 1u32)
    let iterable = node(parsed, operand)
    let element_type = if iterable.kind.is(NodeKind.Range) {
        if iterable.children.end - iterable.children.begin != 2u32 { throw unsupported(iterable.span) }
        let lower = child(parsed, iterable, 0u32)
        let upper = child(parsed, iterable, 1u32)
        let first = try check_generic_value(context, signature, parameters, mut moved, lower, false, false)
        if gt_is_never(first) { return first }
        let present(scalar) = gt_scalar(first) else { throw unsupported(iterable.span) }
        if scalar.integer_width() == 0u32 { throw CheckError(CheckPhase.Type, iterable.span, "range bounds must be integers") }
        let last = try check_generic_value(context, signature, parameters, mut moved, upper, false, false, present(scalar))
        if gt_is_never(last) { return last }
        try require_generic_type(context.types.store, last, first, node(parsed, upper).span)
        first
    } else {
        let input = try check_generic_value(context, signature, parameters, mut moved, operand, false, false, none, true)
        if gt_is_never(input) { return input }
        let element = match input {
            GenericType.ConstArray(element, _, _) => SliceElement.from_data(DataType.from_scalar(element)),
            GenericType.FixedArray(array) => SliceElement.from_data(DataType.from_scalar(array.element)),
            GenericType.Store(tid) => {
                if let present((se, _)) = context.types.store.tracked_slice_of(DataType.Store(tid)) { present(se) }
                else if let present(array) = context.types.store.array_of(DataType.Store(tid)) { SliceElement.from_data(DataType.from_scalar(array.element)) }
                else { generic_list_element(context, input) }
            },
            _ => generic_list_element(context, input),
        }
        let present(element) = element else { throw unsupported(iterable.span) }
        try generic_slice_value(context.types.store, element, iterable.span)
    }
    let block = child(parsed, item, 2u32)
    let mark = moved.locals.len()
    var entry = moved.slots.as_slice().to_vec()
    loop {
        moved.loops.push(GenericLoop(entry.len(), none, none))
        if !node(parsed, pattern).kind.is(NodeKind.PatternWildcard) {
            try bind_generic_pattern(context, mut moved, pattern, element_type)
        }
        let result = try check_generic_value(context, signature, parameters, mut moved, block, false, false)
        moved.restore(mark)
        let transfers = moved.loops.pop().or_panic()
        var changed = false
        if gt_is_never(result) {} else {
            changed = merge_generic_slots(mut entry, moved.slots)
        }
        if let present(edge) = transfers.continues.as_view() {
            changed = merge_generic_slots(mut entry, edge) || changed
        }
        if !changed {
            if let present(edge) = transfers.breaks.as_view() { let _ = merge_generic_slots(mut entry, edge) }
            moved.slots = take entry
            break
        }
        moved.slots = entry.as_slice().to_vec()
    }
    GenericType.Store(nylon_types.store.records.TypeId.unit())
}

fn check_generic_field<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode, projecting: bool): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let base = node(parsed, child(parsed, item, 0u32))
    if base.kind.is(NodeKind.GenericApply) {
        let gbase = node(parsed, child(parsed, base, 0u32))
        if gbase.kind.is(NodeKind.Name) {
            let osp = try name(bytes, parsed, gbase)
            if let present(nom) = try visible_nominal(context, context.owner.module_index, osp, gbase.span) {
                let owner_opt: InherentOwner? = match nom {
                    NominalType.Product(p) => present(InherentOwner.Product(p)),
                    NominalType.Enumeration(e) => present(InherentOwner.Enumeration(e)),
                    NominalType.Text => present(InherentOwner.Text),
                    _ => none
                }
                if let present(owner) = owner_opt {
                    let member = node(parsed, child(parsed, item, 1u32))
                    let msp = try name(bytes, parsed, member)
                    if let present(cidx) = try inherent_constant_lookup(context, owner, msp, item.span) {
                        if let ConstantType.Scalar(sc) = context.constants[cidx].ty {
                            return GenericType.Store(scalar_to_store(sc))
                        }
                        var generic_owner = false
                        let actuals = node(parsed, child(parsed, base, 1u32))
                        for pos in actuals.children.begin..actuals.children.end {
                            let actual = node(parsed, parsed.children[pos as usize])
                            let first = actual.tokens.begin
                            if first < actual.tokens.end,
                                let present(word) = parsed.tokens[first as usize].identifier(bytes),
                                parameters.contains_key(word) {
                                generic_owner = true
                            }
                        }
                        if generic_owner {
                            throw CheckError(CheckPhase.Feature, item.span, "generic nominal associated constant requires a concrete owner type")
                        }
                    }
                }
            }
        }
    }
    if let present(id) = try generic_enum_owner(context, signature, parameters, moved, base) {
        let member = node(parsed, child(parsed, item, 1u32))
        let enumeration = read context.declarations[id.module_index].enumerations[id.index]
        let present(index) = enumeration.variant_indices.get(try name(bytes, parsed, member)) else {
            throw CheckError(CheckPhase.Name, member.span, "unknown enum variant")
        }
        if !enumeration.variants[*index].types.is_empty() { throw unsupported(item.span) }
        return GenericType.Store(context.types.store.enumeration_data(id).id())
    }
    if signature.implicit_read && base.kind.is(NodeKind.Name),
        let present(slot) = parameters.get(try name(bytes, parsed, base)),
        let GenericType.ReadInterface(_) = signature.parameters[*slot] {
        throw CheckError(CheckPhase.Type, item.span, "field access requires a product value")
    }
    if base.kind.is(NodeKind.Name) {
        let base_sp = try name(bytes, parsed, base)
        let dep_info: (ProductId, usize)? = if let present(index) = moved.find_local(base_sp.as_slice()) {
            dependent_product_parts(moved.locals[index].value)
        } else if let present(slot) = parameters.get(base_sp) {
            dependent_product_parts(signature.parameters[*slot])
        } else { none }
        if let present((template, _)) = dep_info {
            let member = node(parsed, child(parsed, item, 1u32))
            let field_name = try name(bytes, parsed, member)
            let tpl_src = source_file(context.sources, template.module_index)
            let tpl_header = read context.declarations[template.module_index].products[template.index]
            for pos in tpl_header.members.children.begin..tpl_header.members.children.end {
                let fnode = node(tpl_src.syntax, tpl_src.syntax.children[pos as usize])
                if fnode.kind.is(NodeKind.Destructor) || fnode.kind.is(NodeKind.Function) { continue }
                let (fname, fann, _) = try product_member(tpl_src.bytes.as_slice(), tpl_src.syntax, fnode)
                if fname.as_slice() == field_name.as_slice() {
                    if let success(sc) = capture scalar_type(tpl_src.bytes.as_slice(), fann) {
                        return GenericType.Store(scalar_to_store(sc))
                    }
                    break
                }
            }
        }
    }
    let actual = try check_generic_value(context, signature, parameters, mut moved,
        child(parsed, item, 0u32), false, false, none, true)
    if let GenericType.ByteHalves(root, writable) = actual {
        let member = node(parsed, child(parsed, item, 1u32)).span
        let selector = read bytes[member.begin as usize..member.end as usize]
        if selector == b"0" || selector == b"1" { return GenericType.ByteView(root, writable) }
        throw CheckError(CheckPhase.Type, member, "tuple field index is out of range")
    }
    let (product, borrowed, origin) = if let GenericType.BorrowedProduct(product, source) = actual {
        (product, true, present(source))
    } else if let present(product) = gt_read_product(context.types.store, actual), gt_product(context.types.store, actual).is_none() {
        (product, true, none)
    } else if let present(product) = gt_product(context.types.store, actual) {
        (product, false, none)
    } else {
        throw CheckError(CheckPhase.Type, item.span, "field access requires a product value")
    }
    let (_, field) = try product_field(context, product, item)
    if borrowed && has_byte_tail(context.types.store, context.layouts[product.module_index][product.index]) {
        if !projecting { throw unsupported(item.span) }
        return GenericType.Store(context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic().id())
    }
    if borrowed { try require_borrow_field(field, item.span) }
    match field {
        ValueType.Concrete(scalar) => GenericType.Store(scalar_to_store(scalar)),
        ValueType.Product(product) => if let present(source) = origin { GenericType.BorrowedProduct(product, source) }
            else if borrowed { GenericType.Store(context.types.store.place(Pointee.Product(product), PointerAccess.Read).id()) }
            else { GenericType.Store(context.types.store.product_data(product).id()) },
        ValueType.ReadProduct(product) => if let present(source) = origin { GenericType.BorrowedProduct(product, source) }
            else { GenericType.Store(context.types.store.place(Pointee.Product(product), PointerAccess.Read).id()) },
        ValueType.Optional(payload) => GenericType.Store(context.types.store.find_optional_data(payload).or_panic().id()),
        ValueType.Enumeration(id) => GenericType.Store(context.types.store.enumeration_data(id).id()),
        ValueType.Text(SliceBacking.Static) => GenericType.Store(context.types.store.find_text_data(SliceBacking.Static).or_panic().id()),
        ValueType.Store(tid) if context.types.store.is_pointer(tid) => GenericType.Store(tid),
        _ => { throw unsupported(item.span) }
    }
}

fn check_generic_index<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode,
    projecting: bool): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let base = try check_generic_value(context, signature, parameters, mut moved, child(parsed, item, 0u32),
        false, false, none, true)
    let view = match base {
        GenericType.BorrowedBytes(_) => present(SliceElement.Byte),
        GenericType.ConstArray(element, _, _) => SliceElement.from_data(DataType.from_scalar(element)),
        GenericType.FixedArray(array) => SliceElement.from_data(DataType.from_scalar(array.element)),
        GenericType.Store(tid) => {
            if let present((se, _)) = context.types.store.tracked_slice_of(DataType.Store(tid)) { present(se) }
            else if let present(array) = context.types.store.array_of(DataType.Store(tid)) { SliceElement.from_data(DataType.from_scalar(array.element)) }
            else { generic_list_element(context, base) }
        },
        _ => generic_list_element(context, base)
    }
    let present(element) = view else { throw unsupported(item.span) }
    let operand = child(parsed, item, 1u32)
    let subscript = node(parsed, operand)
    if subscript.kind.is(NodeKind.Range) {
        for position in subscript.children.begin..subscript.children.end {
            let bound = parsed.children[position as usize]
            let actual = try check_generic_value(context, signature, parameters, mut moved, bound,
                false, false, present(Scalar.Usize))
            if gt_is_never(actual) { return actual }
            try require_generic_type(context.types.store, actual, GenericType.Store(scalar_to_store(Scalar.Usize)), node(parsed, bound).span)
        }
        if let GenericType.BorrowedBytes(_) = base { return base }
        if let SliceElement.Byte = element {
            return GenericType.Store(context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic().id())
        }
        return GenericType.Store(context.types.store.find_backing_view(SliceBacking.Anonymous, element).or_panic().id())
    }
    let index = try check_generic_value(context, signature, parameters, mut moved, operand, false, false, present(Scalar.I32))
    if !same_generic_type(index, GenericType.Store(scalar_to_store(Scalar.Usize))) {
        try require_generic_type(context.types.store, index, GenericType.Store(scalar_to_store(Scalar.I32)), node(parsed, operand).span)
    }
    if gt_is_never(index) { return index }
    if let SliceElement.Product(product) = element {
        if !projecting && context.declarations[product.module_index].products[product.index].copyable {
            return GenericType.Store(context.types.store.product_data(product).id())
        }
        if let GenericType.BorrowedProduct(_, origin) = base { return GenericType.BorrowedProduct(product, origin) }
        if let present(root) = try generic_place_root(context, signature, parameters, moved, item) {
            let origin = moved.borrow_origin(root)
            return GenericType.BorrowedProduct(product, origin)
        }
    }
    try generic_slice_value(context.types.store, element, subscript.span)
}

fn check_generic_binary<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode, expected: Scalar?): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let source = context.source
    let op = try operator_span(parsed, item)
    let spelling = read bytes[op.begin as usize..op.end as usize]
    let comparison = spelling == b"<" || spelling == b"<=" || spelling == b">" || spelling == b">=" ||
        spelling == b"==" || spelling == b"!="
    let bitwise = spelling == b"&" || spelling == b"|" || spelling == b"^"
    let shift = spelling == b"<<" || spelling == b">>"
    if spelling == b"&&" || spelling == b"||" {
        let left = child(parsed, item, 0u32)
        let right = child(parsed, item, 1u32)
        let first = try check_generic_value(context, signature, parameters, mut moved, left, false, false, present(Scalar.Bool))
        if gt_is_never(first) { return first }
        try require_generic_type(context.types.store, first, GenericType.Store(nylon_types.store.records.TypeId.bool()), node(parsed, left).span)
        let literal = literal_condition(source, left)
        let short = literal == present(spelling == b"||")
        let before = moved.slots.as_slice().to_vec()
        let next = try check_generic_value(context, signature, parameters, mut moved, right, false, false, present(Scalar.Bool))
        try require_generic_type(context.types.store, next, GenericType.Store(nylon_types.store.records.TypeId.bool()), node(parsed, right).span)
        if short { moved.slots = take before }
        if literal.is_present() && !short { return next }
        return GenericType.Store(nylon_types.store.records.TypeId.bool())
    }
    if !comparison && !bitwise && !shift && spelling != b"+" && spelling != b"-" && spelling != b"*" && spelling != b"/" && spelling != b"%" {
        throw unsupported(op)
    }
    let lhs = child(parsed, item, 0u32)
    let rhs = child(parsed, item, 1u32)
    let left = try check_generic_value(context, signature, parameters, mut moved, lhs, false, false, expected)
    if gt_is_never(left) { return left }
    let scalar_opt = gt_scalar(left)
    let present(scalar) = scalar_opt else {
        if comparison {
            let right = try check_generic_value(context, signature, parameters, mut moved, rhs, false, false, none)
            if gt_is_never(right) { return right }
            if let GenericType.Store(ltid) = left, let GenericType.Store(rtid) = right {
                let l_slot = if let present(s) = context.types.store.generic_param_slot(ltid) { present(s) }
                    else if let present(s) = context.types.store.read_generic_param_slot(ltid) { present(s) }
                    else { context.types.store.mut_generic_param_slot(ltid) }
                let r_slot = if let present(s) = context.types.store.generic_param_slot(rtid) { present(s) }
                    else if let present(s) = context.types.store.read_generic_param_slot(rtid) { present(s) }
                    else { context.types.store.mut_generic_param_slot(rtid) }
                if let present(ls) = l_slot, let present(rs) = r_slot, ls == rs {
                    return GenericType.Store(nylon_types.store.records.TypeId.bool())
                }
                if ltid.index == rtid.index {
                    return GenericType.Store(nylon_types.store.records.TypeId.bool())
                }
                if let present(lp) = gt_product(context.types.store, left), let present(rp) = gt_product(context.types.store, right),
                    lp.is(rp) {
                    return GenericType.Store(nylon_types.store.records.TypeId.bool())
                }
            }
        }
        throw unsupported(op)
    }
    if scalar.integer_width() == 0u32 {
        throw CheckError(CheckPhase.Type, op, "arithmetic operands must be integers of the same type")
    }
    let right = try check_generic_value(context, signature, parameters, mut moved, rhs, false, false,
        if shift { none } else { present(scalar) })
    if gt_is_never(right) { return right }
    if shift {
        if let present(count) = gt_scalar(right), count.integer_width() != 0u32 { return left }
        throw CheckError(CheckPhase.Type, op, "shift operands must both be integers")
    }
    try require_generic_type(context.types.store, right, left, node(parsed, rhs).span)
    if comparison { GenericType.Store(nylon_types.store.records.TypeId.bool()) } else { left }
}

fn check_generic_assignment<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let lhs = child(parsed, item, 0u32)
    let target = node(parsed, ungroup(parsed, lhs))
    let op = try operator_span(parsed, item)
    let spelling = read bytes[op.begin as usize..op.end as usize]
    if target.kind.is(NodeKind.Field) {
        let base = node(parsed, child(parsed, target, 0u32))
        if base.kind.is(NodeKind.Name),
            let present(index) = moved.find_local((try name(bytes, parsed, base)).as_slice()),
            gt_product(context.types.store, moved.locals[index].value).is_present() {
            if !moved.locals[index].writable {
                throw CheckError(CheckPhase.Ownership, target.span, "cannot assign to an immutable binding")
            }
            let root = signature.parameters.len() + index
            try moved.require_exclusive_view(root, target.span)
            let field = try check_generic_field(context, signature, parameters, mut moved, target, false)
            if gt_is_never(field) { return field }
            if let present(scalar) = gt_scalar(field) {
                return try assign_generic_scalar(context, signature, parameters, mut moved, item, scalar, op)
            }
        }
        if base.kind.is(NodeKind.Index) {
            let list = node(parsed, ungroup(parsed, child(parsed, base, 0u32)))
            if list.kind.is(NodeKind.Name), let present(index) = moved.find_local((try name(bytes, parsed, list)).as_slice()),
                gt_product(context.types.store, moved.locals[index].value).is_present(),
                let present(SliceElement.Product(_)) = generic_list_element(context, moved.locals[index].value) {
                if !moved.locals[index].writable {
                    throw CheckError(CheckPhase.Ownership, target.span, "cannot assign to an immutable binding")
                }
                let root = signature.parameters.len() + index
                try moved.require_exclusive_view(root, target.span)
                let field = try check_generic_field(context, signature, parameters, mut moved, target, false)
                if gt_is_never(field) { return field }
                let present(scalar) = gt_scalar(field) else { throw unsupported(target.span) }
                return try assign_generic_scalar(context, signature, parameters, mut moved, item, scalar, op)
            }
        }
    }
    if target.kind.is(NodeKind.Name) {
        let binding = try name(bytes, parsed, target)
        let writable = if let present(index) = moved.find_local(binding.as_slice()) {
            let entry = read moved.locals[index]
            if let present(scalar) = gt_scalar(entry.value) {
                if !entry.writable { throw CheckError(CheckPhase.Ownership, target.span, "cannot assign to an immutable binding") }
                present(scalar)
            } else { none }
        } else if let present(slot) = parameters.get(binding),
            let present(scalar) = gt_mut_scalar(context.types.store, signature.parameters[*slot]) {
            present(scalar)
        } else { none }
        if let present(scalar) = writable {
            return try assign_generic_scalar(context, signature, parameters, mut moved, item, scalar, op)
        }
    }
    let present((_, slot)) = try generic_cell_deref(context, signature, parameters, moved, lhs,
        moved.unsafe_context) else { throw unsupported(item.span) }
    if spelling != b"=" { throw unsupported(op) }
    let rhs = node(parsed, ungroup(parsed, child(parsed, item, 1u32)))
    if rhs.kind.is(NodeKind.Present) {
        let operand = child(parsed, rhs, 0u32)
        let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, true)
        try require_generic_type(context.types.store, actual, GenericType.RefCell(slot), node(parsed, operand).span)
        if gt_is_never(actual) { return actual }
    } else if !rhs.kind.is(NodeKind.None) { throw unsupported(rhs.span) }
    GenericType.Store(nylon_types.store.records.TypeId.unit())
}

fn assign_generic_scalar<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode,
    scalar: Scalar, op: Span): GenericType throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let spelling = read bytes[op.begin as usize..op.end as usize]
    if spelling != b"=" {
        if spelling != b"+=" && spelling != b"-=" && spelling != b"*=" &&
            spelling != b"/=" && spelling != b"%=" { throw unsupported(item.span) }
        if scalar.integer_width() == 0u32 {
            throw CheckError(CheckPhase.Type, item.span, "operator is not available for this scalar type")
        }
    }
    let parsed = read context.source.syntax
    let rhs = child(parsed, item, 1u32)
    let actual = try check_generic_value(context, signature, parameters, mut moved, rhs, false, false, present(scalar))
    try require_generic_type(context.types.store, actual, GenericType.Store(scalar_to_store(scalar)), node(parsed, rhs).span)
    if gt_is_never(actual) { return actual }
    GenericType.Store(nylon_types.store.records.TypeId.unit())
}

fn check_generic_if<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode, tail: bool, expected: Scalar?): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let arity = item.children.end - item.children.begin
    if arity != 2u32 && arity != 3u32 { throw unsupported(item.span) }
    let condition = child(parsed, item, 0u32)
    let mark = moved.locals.len()
    let outer_slots = moved.slots.len()
    let test = try check_generic_value(context, signature, parameters, mut moved, condition, false, false, present(Scalar.Bool))
    if gt_is_never(test) {
        moved.restore(mark)
        return test
    }
    try require_generic_type(context.types.store, test, GenericType.Store(nylon_types.store.records.TypeId.bool()), node(parsed, condition).span)
    let before = moved.slots.as_slice()[..outer_slots].to_vec()
    let lhs = try check_generic_value(context, signature, parameters, mut moved, child(parsed, item, 1u32), tail, false, expected)
    moved.restore(mark)
    let consequent = moved.slots.as_slice().to_vec()
    moved.slots = take before
    let rhs = if arity == 3u32 {
        try check_generic_value(context, signature, parameters, mut moved, child(parsed, item, 2u32), tail, false, expected)
    } else { GenericType.Store(nylon_types.store.records.TypeId.unit()) }
    if gt_is_never(lhs) { return rhs }
    if gt_is_never(rhs) {
        moved.slots = take consequent
        return lhs
    }
    try require_generic_type(context.types.store, rhs, lhs, item.span)
    for index in 0usize..moved.slots.len() { moved.slots[index] = moved.slots[index] || consequent[index] }
    lhs
}

// `fn_addr` of a bare type parameter: nothing bounds it to a function pointer.
fn unbounded_address_operand<region r>(read context: Context<region r>, read signature: GenericSignature, value: GenericType): bool {
    let GenericType.Store(tid) = value else { return false }
    let present(slot) = context.types.store.generic_param_slot(tid) else { return false }
    if slot >= signature.bounds.len() { return false }
    let bounds = read signature.bounds[slot]
    if bounds.callback.is_present() || bounds.static_bound.is_present() || bounds.unsized || bounds.copyable { return false }
    match read bounds.nominal {
        GenericObligations.Resolved(obligations) => obligations.is_empty(),
        GenericObligations.Unresolved(written) => written.is_empty()
    }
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
            if item.children.begin != item.children.end { throw unsupported(item.span) }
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
            let elem_scalar = gt_scalar(first)
            for position in (item.children.begin + 1u32)..item.children.end {
                let value = parsed.children[position as usize]
                let resolved = try check_generic_value(context, signature, parameters, mut moved, value,
                    false, false, elem_scalar)
                if gt_is_never(resolved) { return resolved }
                try require_generic_type(context.types.store, resolved, first, node(parsed, value).span)
            }
            if let present(sc) = elem_scalar {
                GenericType.FixedArray(nylon_types.ScalarArray(sc, count))
            } else if let present(p) = gt_product(context.types.store, first) {
                let element = context.types.store.product_data(p).id()
                if let present(dt) = context.types.store.find_array_type(element, count as u64) {
                    GenericType.Store(dt.id())
                } else {
                    moved.product_demand = present(ProductDemand.StoredArray(element, count, item.span))
                    throw unsupported(item.span)
                }
            } else {
                first
            }
        },
        NodeKind.Repeat => {
            let operand = child(parsed, item, 0u32)
            let value = try check_generic_value(context, signature, parameters, mut moved, operand, false, false)
            if gt_is_never(value) { return value }
            if let GenericType.Store(vtid) = value, let present(slot) = context.types.store.generic_param_slot(vtid) {
                if !signature.bounds[slot].copyable {
                    throw CheckError(CheckPhase.Ownership, item.span, "array repetition requires Copy element type")
                }
                throw unsupported(item.span)
            }
            if let present(p) = gt_product(context.types.store, value),
                !context.declarations[p.module_index].products[p.index].copyable {
                throw CheckError(CheckPhase.Ownership, item.span, "array repetition requires Copy element type")
            }
            let present(scalar) = gt_scalar(value) else { throw unsupported(item.span) }
            let extent = node(parsed, child(parsed, item, 1u32))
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
            throw unsupported(item.span)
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
            let present(actual) = gt_scalar(value) else { throw unsupported(item.span) }
            if target.integer_width() == 0u32 || actual.integer_width() == 0u32 { throw unsupported(item.span) }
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
            if count != 1u32 { throw unsupported(item.span) }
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
        _ => { throw unsupported(item.span) }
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
    if signature.constant || !call.kind.is(NodeKind.Call) { throw unsupported(item.span) }
    let callee = node(parsed, child(parsed, call, 0u32))
    if callee.kind.is(NodeKind.GenericApply) || callee.kind.is(NodeKind.Field) || callee.kind.is(NodeKind.Projection) {
        let outcome = try check_generic_value(context, signature, parameters, mut moved, operand, false, false,
            none, false, present(item.span))
        return try finish_generic_effect(context.types.store, signature, mut moved, item, outcome)
    }
    if !callee.kind.is(NodeKind.Name) {
        throw unsupported(callee.span)
    }
    let spelling = try name(bytes, parsed, callee)
    if moved.find_local(spelling.as_slice()).is_present() || parameters.contains_key(spelling) {
        throw unsupported(callee.span)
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
                _ => { throw unsupported(item.span) }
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
        throw unsupported(item.span)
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
        throw unsupported(item.span)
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
        throw unsupported(item.span)
    }
    if read bytes[op.begin as usize..op.end as usize] != b"take" {
        throw unsupported(item.span)
    }
    try check_generic_value(context, signature, parameters, mut moved, child(parsed, item, 0u32), false, true)
}

fn check_generic_tuple<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode, tail: bool): GenericType throws CheckError {
    let parsed = read context.source.syntax
    if let GenericType.TupleResult(result) = signature.result {
        if !tail || signature.constant { throw unsupported(item.span) }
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
                if index + 1u32 != count { throw unsupported(node(parsed, operand).span) }
                return actual
            }
            try require_generic_type(context.types.store, actual, required, node(parsed, operand).span)
        }
        return signature.result
    }
    let present(product) = gt_product(context.types.store, signature.result) else { throw unsupported(item.span) }
    let members = context.declarations[product.module_index].products[product.index].members.kind
    if !tail || signature.constant || (!members.is(NodeKind.TypeTuple) && !members.is(NodeKind.Tuple)) {
        throw unsupported(item.span)
    }
    try check_generic_copy_fields(context, signature, parameters, mut moved, product, item, item.span)
    GenericType.Store(context.types.store.product_data(product).id())
}

fn concrete_product_argument(read store: nylon_types.TypeStore, value: GenericType): GenericArgument? {
    let GenericType.Store(tid) = value else { return none }
    if store_scalar(tid).is_present() || store.product_of(DataType.Store(tid)).is_present() ||
        store.enumeration_of(DataType.Store(tid)).is_present() {
        present(GenericArgument.Store(tid))
    } else { none }
}

fn concrete_dependent_product<region r>(read context: Context<region r>, mut moved: GenericMoves,
    template: ProductId, argument: GenericArgument, span: Span): GenericType throws CheckError {
    let present(product) = dependent_product_instance(context.declarations, template, argument) else {
        moved.product_demand = present(ProductDemand.UnaryDefault(template, argument, span))
        throw unsupported(span)
    }
    GenericType.Store(context.types.store.product_data(product).id())
}

fn remap_generic_type<region r>(read context: Context<region r>, mut moved: GenericMoves,
    value: GenericType, read arguments: [GenericType], read regions: [usize],
    unchanged: bool, span: Span): GenericType throws CheckError {
    if let present((template, slot)) = dependent_product_parts(value) {
        if let present(argument) = concrete_product_argument(context.types.store, arguments[slot]) {
            return try concrete_dependent_product(context, mut moved, template, argument, span)
        }
        if unchanged { return value }
        throw unsupported(span)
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
                        } else { throw unsupported(span) }
                    },
                    _ => { throw unsupported(span) }
                }
            } else if context.types.store.is_symbolic_generic_type(vtid) {
                if !unchanged { throw unsupported(span) }
                value
            } else {
                value
            }
        },
        GenericType.TupleResult(_) => { throw unsupported(span) },
        _ => {
            if !unchanged { throw unsupported(span) }
            value
        }
    }
}

fn generic_capture_payload<region r>(read context: Context<region r>, value: GenericType, span: Span): GenericPayload throws CheckError {
    if let GenericType.Store(vtid) = value, let present(slot) = context.types.store.generic_param_slot(vtid) {
        return GenericPayload.Parameter(slot)
    }
    if let present(product) = gt_product(context.types.store, value) {
        if !context.declarations[product.module_index].products[product.index].copyable ||
            !context.layouts[product.module_index][product.index].value_eligible { throw unsupported(span) }
    } else if let present(id) = gt_enum(context.types.store, value) {
        let enumeration = read context.declarations[id.module_index].enumerations[id.index]
        if !enumeration.copyable || !enumeration.value_eligible { throw unsupported(span) }
    }
    let present(ty) = concrete_generic_type(context.types.store, value) else { throw unsupported(span) }
    let present(payload) = context.types.store.effect_payload(ty) else { throw unsupported(span) }
    GenericPayload.Concrete(payload)
}

fn check_generic_copy_fields<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, product: ProductId, arguments: SyntaxNode,
    span: Span): Unit throws CheckError {
    let parsed = read context.source.syntax
    let state = read context.layouts[product.module_index][product.index]
    if !state.value_eligible && !owned_product_value(context.types.store, context.declarations, context.layouts, product) {
        throw unsupported(span)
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
        } else { throw unsupported(span) }
        let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, false, scalar)
        try require_generic_type(context.types.store, actual, expected, span)
    }
}

fn use_generic_binding(read store: nylon_types.TypeStore, mut slots: List<bool>, slot: usize, value: GenericType, owned: bool,
    taking: bool, copyable: bool, span: Span): GenericType throws CheckError {
    if let GenericType.DirectCallback(_, _) = value { throw unsupported(span) }
    if slots[slot] { throw CheckError(CheckPhase.Ownership, span, "generic binding has already been moved") }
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
            _ => { throw unsupported(span) }
        },
        EffectPayload.BorrowedBytes => GenericType.Store(store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic().id()),
        EffectPayload.Optional(payload) => GenericType.Store(store.find_optional_data(payload).or_panic().id()),
        _ => { throw unsupported(span) }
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
    let present(ty) = concrete_generic_type(store, value) else { throw unsupported(span) }
    let present(payload) = store.effect_payload(ty) else { throw unsupported(span) }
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

fn check_bare_call<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, target: FunctionDeclaration,
    arguments: SyntaxNode, span: Span, effect: bool, receiver_root: usize? = none): GenericType throws CheckError {
    let declaration = read context.declarations[target.module_index].function_headers[target.index]
    let present(callee) = declaration.generics.as_view() else { throw unsupported(span) }
    if !callee.implicit_read { throw unsupported(span) }
    try require_call_safety(declaration.unsafe_call, moved.unsafe_context, span)
    let source = source_file(context.sources, target.module_index)
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let caller = read context.declarations[context.owner.module_index].function_headers[context.owner.index]
    let count = (arguments.children.end - arguments.children.begin) as usize
    if count > callee.parameters.len() {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    var loans = Map<usize, bool>()
    if let present(root) = receiver_root { try record_interface_loan(mut loans, root, false, span) }
    for position in 0usize..callee.parameters.len() {
        let formal = node(source.syntax, declaration.parameters[position])
        if position >= count {
            let arity = formal.children.end - formal.children.begin
            if arity == 0u32 || !node(source.syntax, child(source.syntax, formal, arity - 1u32)).kind.is(NodeKind.DefaultValue) {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            continue
        }
        let argument = child(parsed, arguments, position as u32)
        let at = node(parsed, argument).span
        let required = callee.parameters[position]
        if let GenericType.ReadInterface(bound) = required {
            let present(operation) = formal.operation else { throw unsupported(at) }
            let mode = source.syntax.tokens[operation as usize].span
            let spelling = read source.bytes.as_slice()[mode.begin as usize..mode.end as usize]
            let exclusive = spelling == b"mut"
            if spelling != b"read" && !exclusive { throw unsupported(at) }
            var operand = ungroup(parsed, argument)
            let outer = node(parsed, operand)
            if outer.kind.is(NodeKind.Unary) {
                let op = try operator_span(parsed, outer)
                let prefix = read bytes[op.begin as usize..op.end as usize]
                if prefix != spelling { throw CheckError(CheckPhase.Ownership, at, "interface argument access does not match the parameter") }
                operand = ungroup(parsed, child(parsed, outer, 0u32))
            }
            let actual = node(parsed, operand)
            if !actual.kind.is(NodeKind.Name) {
                if exclusive { throw unsupported(at) }
                let value = try check_generic_value(context, signature, parameters, mut moved, operand, false, false, none, true)
                if gt_is_never(value) { return value }
                if gt_is_text(context.types.store, value) || (if let GenericType.BorrowedText(_) = value { true } else { false }) {
                    try require_text_interface_proof(context.sources, context.declarations, context.package_mounts,
                        context.libraries, bound, at)
                    if let GenericType.BorrowedText(origin) = value {
                        for source in moved.origins[origin].as_slice() { try record_interface_loan(mut loans, source, false, at) }
                    }
                    continue
                }
                throw unsupported(at)
            }
            let binding = try name(bytes, parsed, actual)
            if let present(index) = moved.find_local(binding.as_slice()) {
                let root = signature.parameters.len() + index
                if moved.slots[root] { throw CheckError(CheckPhase.Ownership, at, "generic binding has already been moved") }
                let value = moved.locals[index].value
                try moved.require_live_view(value, moved.slots.len(), at)
                if exclusive {
                    if !moved.locals[index].writable {
                        throw CheckError(CheckPhase.Ownership, at, "mutable interface forwarding requires a mutable place")
                    }
                    if gt_product(context.types.store, value).is_none() {
                        throw CheckError(CheckPhase.Ownership, at, "cannot borrow a readonly place as mutable")
                    }
                    try moved.require_exclusive_view(root, at)
                }
                let present(product) = gt_any_product(context.types.store, value) else { throw unsupported(at) }
                if let GenericType.BorrowedProduct(_, origin) = value {
                    for source in moved.origins[origin].as_slice() {
                        try record_interface_loan(mut loans, source, false, at)
                    }
                }
                try require_interface_proof(context.types.store, context.sources, context.declarations, context.layouts, context.libraries,
                    bound, interfaces.Target.Product(product), Map<usize, Pointee>(), at)
                try record_interface_loan(mut loans, root, exclusive, at)
                continue
            }
            let present(found) = parameters.get(binding) else { throw unsupported(at) }
            let slot = *found
            if moved.slots[slot] { throw CheckError(CheckPhase.Ownership, at, "generic binding has already been moved") }
            if let GenericType.Store(tid) = signature.parameters[slot] {
                let dt = DataType.Store(tid)
                if exclusive {
                    let present(op) = node(parsed, caller.parameters[slot]).operation else { throw unsupported(at) }
                    let mode = parsed.tokens[op as usize].span
                    if read bytes[mode.begin as usize..mode.end as usize] != b"mut" {
                        throw CheckError(CheckPhase.Ownership, at, "mutable interface forwarding requires a mutable parameter")
                    }
                }
                if let present(product) = {
                    if let present(p) = context.types.store.read_byte_product_of(dt) { present(p) }
                    else if let present((p, _)) = context.types.store.product_place(dt) { present(p) }
                    else { context.types.store.product_of(dt) }
                } {
                    try require_interface_proof(context.types.store, context.sources, context.declarations, context.layouts, context.libraries,
                        bound, interfaces.Target.Product(product), Map<usize, Pointee>(), at)
                    try record_interface_loan(mut loans, slot, exclusive, at)
                    continue
                }
                if context.types.store.is_text_data(dt) {
                    if exclusive { throw unsupported(at) }
                    try require_text_interface_proof(context.sources, context.declarations, context.package_mounts, context.libraries, bound, at)
                    try record_interface_loan(mut loans, slot, exclusive, at)
                    continue
                }
                if let present(scalar) = dt.scalar() {
                    try require_interface_proof(context.types.store, context.sources, context.declarations, context.layouts, context.libraries,
                        bound, interfaces.Target.Scalar(scalar), Map<usize, Pointee>(), at)
                    try record_interface_loan(mut loans, slot, exclusive, at)
                    continue
                }
                if let present(eid) = context.types.store.enumeration_of(dt) {
                    try require_interface_proof(context.types.store, context.sources, context.declarations, context.layouts, context.libraries,
                        bound, interfaces.Target.Enumeration(eid), Map<usize, Pointee>(), at)
                    try record_interface_loan(mut loans, slot, exclusive, at)
                    continue
                }
                throw unsupported(at)
            }
            let GenericType.ReadInterface(actual_bound) = signature.parameters[slot] else { throw unsupported(at) }
            if actual_bound.module_index != bound.module_index || actual_bound.index != bound.index {
                throw CheckError(CheckPhase.Type, at, "interface argument does not satisfy the required bound")
            }
            if exclusive {
                let present(op) = node(parsed, caller.parameters[slot]).operation else { throw unsupported(at) }
                let mode = parsed.tokens[op as usize].span
                if read bytes[mode.begin as usize..mode.end as usize] != b"mut" {
                    throw CheckError(CheckPhase.Ownership, at, "mutable interface forwarding requires a mutable parameter")
                }
            }
            try record_interface_loan(mut loans, slot, exclusive, at)
            continue
        }
        let expected = gt_scalar(required)
        let actual = try check_generic_value(context, signature, parameters, mut moved, argument, false, false, expected)
        if gt_is_never(actual) { return actual }
        if gt_is_bytes(context.types.store, required), let GenericType.BorrowedBytes(origin) = actual {
            for root in moved.origins[origin].as_slice() { try record_interface_loan(mut loans, root, false, at) }
            continue
        }
        if gt_is_text(context.types.store, required), let GenericType.BorrowedText(origin) = actual,
            let present(op) = formal.operation {
            let mode = source.syntax.tokens[op as usize].span
            if read source.bytes.as_slice()[mode.begin as usize..mode.end as usize] == b"read" {
                for root in moved.origins[origin].as_slice() { try record_interface_loan(mut loans, root, false, at) }
                continue
            }
        }
        if let present(product) = {
            if let GenericType.BorrowedProduct(p, _) = actual { present(p) }
            else { gt_product(context.types.store, actual) }
        } {
            if let present(id) = gt_read_product(context.types.store, required),
                id.module_index == product.module_index && id.index == product.index {
                continue
            }
        }
        try require_generic_type(context.types.store, actual, required, at)
    }
    if !effect {
        if callee.error.is_present() {
            throw CheckError(CheckPhase.Effects, span, "throwing call requires try or capture")
        }
        return callee.result
    }
    let present(error) = callee.error else {
        throw CheckError(CheckPhase.Effects, span, "try/capture requires a typed throwing expression")
    }
    let present(output) = concrete_generic_type(context.types.store, callee.result) else { throw unsupported(span) }
    let present(problem) = concrete_generic_type(context.types.store, error) else { throw unsupported(span) }
    if context.types.store.is_receiver_borrow(output) || context.types.store.is_receiver_borrow(problem) { throw unsupported(span) }
    let present(ok) = context.types.store.effect_payload(output) else { throw unsupported(span) }
    let present(err) = context.types.store.effect_payload(problem) else { throw unsupported(span) }
    GenericType.CapturedOutcome(GenericPayload.Concrete(ok), GenericPayload.Concrete(err))
}

fn record_interface_loan(mut loans: Map<usize, bool>, slot: usize, exclusive: bool, span: Span): Unit throws CheckError {
    if let present(prior) = loans.get(slot), exclusive || *prior {
        throw CheckError(CheckPhase.Ownership, span, "interface argument conflicts with an earlier argument")
    }
    let _ = loans.insert(slot, exclusive)
}

fn bind_generic_pattern<region r>(read context: Context<region r>, mut moved: GenericMoves, id: NodeId,
    value: GenericType): Unit throws CheckError {
    let parsed = read context.source.syntax
    let pattern = node(parsed, id)
    if pattern.kind.is(NodeKind.Name) {
        moved.bind(try name(context.source.bytes.as_slice(), parsed, pattern), value)
        return
    }
    if !pattern.kind.is(NodeKind.PatternTuple) { throw unsupported(pattern.span) }
    let present(product) = gt_product(context.types.store, value) else {
        if let GenericType.Store(vtid) = value, context.types.store.generic_param_slot(vtid).is_present() { throw unsupported(pattern.span) }
        throw CheckError(CheckPhase.Type, pattern.span, "tuple pattern requires a tuple value")
    }
    var entries = List<(NodeId, ValueType)>()
    var names = Set<List<u8>>()
    try collect_tuple_pattern(context, id, ValueType.Product(product), mut entries, mut names)
    for (binding, field) in entries.as_slice() {
        let leaf = node(parsed, binding)
        if !leaf.kind.is(NodeKind.Name) { continue }
        let ty = match field {
            ValueType.Concrete(scalar) => GenericType.Store(scalar_to_store(scalar)),
            ValueType.Product(product) => GenericType.Store(context.types.store.product_data(product).id()),
            ValueType.Enumeration(id) => GenericType.Store(context.types.store.enumeration_data(id).id()),
            _ => { throw unsupported(leaf.span) }
        }
        moved.bind(try name(context.source.bytes.as_slice(), parsed, leaf), ty)
    }
}

fn generic_cell_deref<region r>(read context: Context<region r>, read signature: GenericSignature,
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

fn check_generic_present<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode,
    tail: bool): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let operand = child(parsed, item, 0u32)
    if tail, let present(payload) = gt_optional(context.types.store, signature.result) {
        let concrete = context.types.store.copy_value_type(payload)
        let present(effect) = context.types.store.effect_payload(concrete) else { throw unsupported(item.span) }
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
    let present(concrete) = concrete_generic_type(context.types.store, value) else { throw unsupported(item.span) }
    let present(payload) = context.types.store.copy_payload(concrete) else { throw unsupported(item.span) }
    if context.owns_value(present(ValueType.from_data(context.types.store, concrete))) { throw unsupported(item.span) }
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
        if arm.children.end - arm.children.begin != 2u32 { throw unsupported(arm.span) }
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

fn check_generic_literal_pattern(read source: super.super.SourceFile, pattern: SyntaxNode,
    scalar: Scalar): bool? throws CheckError {
    let span = pattern.span
    if !pattern.kind.is(NodeKind.PatternLiteral) { throw unsupported(span) }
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

fn check_generic_match<region r>(read context: Context<region r>, read signature: GenericSignature,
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
            if moved.slots[slot] { throw CheckError(CheckPhase.Ownership, expression.span, "generic binding has already been moved") }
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
                            throw CheckError(CheckPhase.Ownership, place.span, "generic binding has already been moved")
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
        if read bytes[access.begin as usize..access.end as usize] != b"take" { throw unsupported(access) }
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
        else { throw unsupported(node(parsed, source).span) }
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
            } else { throw unsupported(item.span) }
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
            arity == 0u32 { throw unsupported(pattern.span) }
        let tag = node(parsed, child(parsed, pattern, 0u32)).span
        let spelling = read bytes[tag.begin as usize..tag.end as usize]
        let alternate = if (if let GenericType.OptionalRefCell(_, _) = outcome { true } else if let GenericType.Store(otid) = outcome { context.types.store.optional_generic_param_slot(otid).is_present() } else { false }) ||
            gt_optional(context.types.store, outcome).is_present() {
            try optional_pattern(spelling, arity, pattern.span)
        } else {
            if arity != 2u32 || (spelling != b"success" && spelling != b"failure") { throw unsupported(pattern.span) }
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
                    let present(effect) = context.types.store.effect_payload(context.types.store.copy_value_type(payload)) else { throw unsupported(binding.span) }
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
                    else { throw unsupported(binding.span) }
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

internal fn check_generic_body<region r>(read context: Context<region r>, read header: FunctionHeader, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>): ProductDemand? throws CheckError {
    if header.method_receiver.is_present() { return none }
    for key in 0usize..signature.names.len() {
        let present(parameter) = signature.const_parameters.get(key) else { continue }
        if let present(initializer) = parameter.default_value {
            let _ = try super.super.declaration.constants.scalar_expression(context, initializer, parameter.scalar)
        }
    }
    if let GenericType.TupleResult(result) = signature.result {
        let parsed = read context.source.syntax
        let tuple = node(parsed, result)
        for position in tuple.children.begin..tuple.children.end {
            let _ = try generic_tuple_component(context, context.owner.module_index, signature,
                node(parsed, parsed.children[position as usize]))
        }
    }
    var moved = GenericMoves(with_capacity<bool>(signature.parameters.len()), List<GenericLocal>(), header.unsafe_call,
        List<List<usize>>(), none, List<GenericLoop>(), List<GenericCapture>())
    for _ in 0usize..signature.parameters.len() { moved.slots.push(false) }
    let expected = gt_scalar(signature.result)
    let actual = match take capture check_generic_value(context, signature, parameters, mut moved, header.body, true, false, expected) {
        success(value) => value,
        failure(error) => {
            let demand = core.mem.replace(mut moved.product_demand, none)
            if demand.is_present() { return take demand }
            // The generic pre-check covers only part of the language; a construct it cannot model yet
            // is still checked in full on each specialization, so it must not reject the program.
            if let CheckPhase.Feature = error.phase { return none }
            throw error
        }
    }
    let skip_unit_apply_result = if let GenericType.Store(rtid) = signature.result,
        rtid.same(nylon_types.store.records.TypeId.unit()),
        node(context.source.syntax, header.result).kind.is(NodeKind.TypeApply) { true } else { false }
    if !skip_unit_apply_result {
        try require_generic_type(context.types.store, actual, signature.result, node(context.source.syntax, header.body).span)
    }
    none
}

fn all_marker_obligations(read declarations: List<Declarations>, read bound: GenericBounds): bool {
    if !has_resolved_obligations(bound) { return true }
    for ob in generic_obligations(bound) {
        let nm = declarations[ob.contract.module_index].interfaces.declaration_name(ob.contract.index)
        let is_marker = nm == b"Unpin" || nm == b"UnwindSafe" || nm == b"RefUnwindSafe" ||
            nm == b"Transferable" || nm == b"Shareable" || nm == b"Freeze" || nm == b"Copy" || nm == b"Thin"
        if !is_marker { return false }
    }
    true
}

fn require_generic_marker_bounds(read required: GenericBounds, read supplied: GenericBounds, span: Span): Unit throws CheckError {
    if required.transferable && !supplied.transferable {
        throw CheckError(CheckPhase.Type, span, "unsatisfied interface bound 'Transferable'")
    }
    if required.shareable && !supplied.shareable {
        throw CheckError(CheckPhase.Type, span, "unsatisfied interface bound 'Shareable'")
    }
    if required.unpin && !supplied.unpin {
        throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Unpin")
    }
    if required.freeze && !supplied.freeze {
        throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Freeze")
    }
    if required.thin && !supplied.thin {
        throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Thin")
    }
}

fn tokens_contain_word(read bytes: [u8], read parsed: Parsed, item: SyntaxNode, read word: [u8]): bool {
    for ti in item.tokens.begin..item.tokens.end {
        let sp = parsed.tokens[ti as usize].span
        if read bytes[sp.begin as usize..sp.end as usize] == word { return true }
    }
    false
}

fn check_pin_new_calls_in_method(read bytes: [u8], read parsed: Parsed, body: SyntaxNode,
    read param_types: Map<List<u8>, List<u8>>, read parent_params: Set<List<u8>>,
    read parent_unpin: Set<List<u8>>, read local_unpin: Set<List<u8>>): Unit throws CheckError {
    var stack = List<SyntaxNode>()
    stack.push(body)
    while !stack.is_empty() {
        let cur = stack.pop().or_panic()
        if cur.kind.is(NodeKind.Call) && cur.children.end - cur.children.begin >= 2u32 {
            let callee = node(parsed, child(parsed, cur, 0u32))
            let args = node(parsed, child(parsed, cur, 1u32))
            if callee.kind.is(NodeKind.Field) && callee.children.end - callee.children.begin == 2u32 {
                let method_node = node(parsed, child(parsed, callee, 1u32))
                if let success(mname) = take capture name(bytes, parsed, method_node) {
                    if mname.as_slice() == b"new" {
                        let base = node(parsed, child(parsed, callee, 0u32))
                        let base_is_pin = if base.kind.is(NodeKind.Name) {
                            if let success(bn) = take capture name(bytes, parsed, base) { bn.as_slice() == b"Pin" } else { false }
                        } else if base.kind.is(NodeKind.Field) && base.children.end - base.children.begin == 2u32 {
                            if let success(bn) = take capture name(bytes, parsed, node(parsed, child(parsed, base, 1u32))) {
                                bn.as_slice() == b"Pin"
                            } else { false }
                        } else { false }
                        if base_is_pin && args.children.end - args.children.begin == 1u32 {
                            var arg_node = node(parsed, child(parsed, args, 0u32))
                            while (arg_node.kind.is(NodeKind.Group) || arg_node.kind.is(NodeKind.Unary)) &&
                                arg_node.children.end > arg_node.children.begin {
                                arg_node = node(parsed, child(parsed, arg_node, 0u32))
                            }
                            if arg_node.kind.is(NodeKind.Name) {
                                if let success(aname) = take capture name(bytes, parsed, arg_node) {
                                    if let present(ty_name) = param_types.get(aname) {
                                        if parent_params.contains(ty_name.as_slice().to_vec()) &&
                                            !parent_unpin.contains(ty_name.as_slice().to_vec()) &&
                                            !local_unpin.contains(ty_name.as_slice().to_vec()) {
                                            throw CheckError(CheckPhase.Type, cur.span, "invalid primitive operation or operand types")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        for ci in cur.children.begin..cur.children.end {
            stack.push(node(parsed, parsed.children[ci as usize]))
        }
    }
}

fn check_generic_ext_match_return(read sources: List<SourceModule>, read declarations: List<Declarations>,
    scope_idx: usize, read bytes: [u8], read parsed: Parsed, body: SyntaxNode,
    read field_enums: Map<List<u8>, (EnumId, List<List<u8>>)>,
    read ext_params: Set<List<u8>>, read ret_name: [u8]): Unit throws CheckError {
    var stack = List<SyntaxNode>()
    stack.push(body)
    while !stack.is_empty() {
        let cur = stack.pop().or_panic()
        if cur.kind.is(NodeKind.Match) && cur.children.end > cur.children.begin {
            let scrut = node(parsed, child(parsed, cur, 0u32))
            if scrut.kind.is(NodeKind.Field) && scrut.children.end - scrut.children.begin == 2u32 {
                let sbase = node(parsed, child(parsed, scrut, 0u32))
                let sfield = node(parsed, child(parsed, scrut, 1u32))
                if sbase.kind.is(NodeKind.Name) {
                    if let success(bn) = take capture name(bytes, parsed, sbase) {
                        if bn.as_slice() == b"self" {
                            if let success(fnm) = take capture name(bytes, parsed, sfield) {
                                if let present(entry) = field_enums.get(fnm) {
                                    let enum_id = entry.0
                                    let enum_decl = read declarations[enum_id.module_index].enumerations[enum_id.index]
                                    let enum_src = source_file(sources, enum_id.module_index)
                                    let enum_parsed = read enum_src.syntax
                                    let enum_bytes = enum_src.bytes.as_slice()
                                    for ai in (cur.children.begin + 1u32)..cur.children.end {
                                        let arm = node(parsed, parsed.children[ai as usize])
                                        if !arm.kind.is(NodeKind.Arm) || arm.children.end - arm.children.begin < 2u32 { continue }
                                        let pat = node(parsed, child(parsed, arm, 0u32))
                                        let arm_expr_raw = node(parsed, parsed.children[(arm.children.end - 1u32) as usize])
                                        var arm_expr = arm_expr_raw
                                        while arm_expr.kind.is(NodeKind.Group) && arm_expr.children.end > arm_expr.children.begin {
                                            arm_expr = node(parsed, child(parsed, arm_expr, 0u32))
                                        }
                                        if !arm_expr.kind.is(NodeKind.Name) { continue }
                                        if !pat.kind.is(NodeKind.PatternVariant) || pat.children.end <= pat.children.begin { continue }
                                        let vpath = node(parsed, child(parsed, pat, 0u32))
                                        let vname_node = if vpath.kind.is(NodeKind.Field) && vpath.children.end - vpath.children.begin == 2u32 {
                                            node(parsed, child(parsed, vpath, 1u32))
                                        } else { vpath }
                                        let success(vname) = take capture name(bytes, parsed, vname_node) else { continue }
                                        let present(vidx) = enum_decl.variant_indices.get(vname) else { continue }
                                        let variant = read enum_decl.variants[*vidx]
                                        let success(expr_name) = take capture name(bytes, parsed, arm_expr) else { continue }
                                        let pat_payload_count = (pat.children.end - pat.children.begin - 1u32) as usize
                                        let var_payload_count = (variant.fields.end - variant.fields.begin) as usize
                                        if pat_payload_count != var_payload_count { continue }
                                        for pi in 0usize..pat_payload_count {
                                            let pnode = node(parsed, parsed.children[(pat.children.begin + 1u32 + pi as u32) as usize])
                                            if !pnode.kind.is(NodeKind.Name) { continue }
                                            let success(pname) = take capture name(bytes, parsed, pnode) else { continue }
                                            if pname.as_slice() != expr_name.as_slice() { continue }
                                            let field_ann = node(enum_parsed, enum_parsed.children[(variant.fields.begin + pi as u32) as usize])
                                            if field_ann.kind.is(NodeKind.TypeName) && field_ann.children.end - field_ann.children.begin == 1u32 {
                                                let success(raw_ty) = take capture name(enum_bytes, enum_parsed, node(enum_parsed, child(enum_parsed, field_ann, 0u32))) else { continue }
                                                var sub_ty = raw_ty
                                                for epi in 0usize..enum_decl.parameters.len() {
                                                    if epi < entry.1.len() && enum_decl.parameters[epi].name.as_slice() == sub_ty.as_slice() {
                                                        sub_ty = entry.1[epi].as_slice().to_vec()
                                                        break
                                                    }
                                                }
                                                if ext_params.contains(sub_ty.as_slice().to_vec()) && sub_ty.as_slice() != ret_name {
                                                    throw CheckError(CheckPhase.Type, arm.span, "return value does not match the function return type")
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        for ci in cur.children.begin..cur.children.end {
            stack.push(node(parsed, parsed.children[ci as usize]))
        }
    }
}

internal fn check_generic_product_and_extension_methods(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    for scope_idx in 0usize..sources.len() {
        if sources[scope_idx].package_index != sources[0usize].package_index { continue }
        let source = source_file(sources, scope_idx)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let module_mounts = read mounts[sources[scope_idx].package_index]
        // Part A: inherent generic extensions matching generic enum fields against scalar return types.
        for ei in 0usize..declarations[scope_idx].generic_extensions.len() {
            let ext_node = node(parsed, declarations[scope_idx].generic_extensions[ei].id)
            if tokens_contain_word(bytes, parsed, ext_node, b"implements") { continue }
            var ext_params = Set<List<u8>>()
            var target_apply: SyntaxNode? = none
            var ext_body: SyntaxNode? = none
            for ci in ext_node.children.begin..ext_node.children.end {
                let ch = node(parsed, parsed.children[ci as usize])
                if ch.kind.is(NodeKind.GenericParameters) {
                    for gi in ch.children.begin..ch.children.end {
                        let gp = node(parsed, parsed.children[gi as usize])
                        if gp.children.end > gp.children.begin {
                            if let success(gname) = take capture name(bytes, parsed, node(parsed, child(parsed, gp, 0u32))) {
                                let _ = ext_params.insert(gname.as_slice().to_vec())
                            }
                        }
                    }
                } else if target_apply.is_none() && ch.kind.is(NodeKind.TypeApply) {
                    target_apply = present(ch)
                } else if ch.kind.is(NodeKind.Block) || ch.kind.is(NodeKind.Members) {
                    ext_body = present(ch)
                }
            }
            let present(tapp) = target_apply else { continue }
            if tapp.children.end - tapp.children.begin < 2u32 { continue }
            let thead = node(parsed, child(parsed, tapp, 0u32))
            let targs = node(parsed, child(parsed, tapp, 1u32))
            let success(present(NominalType.Product(prod_id))) = capture annotation_nominal(sources, declarations,
                module_mounts, libraries, scope_idx, thead) else { continue }
            let prod = read declarations[prod_id.module_index].products[prod_id.index]
            var prod_param_map = Map<List<u8>, List<u8>>()
            var arg_idx = 0usize
            for tai in targs.children.begin..targs.children.end {
                let targ = node(parsed, parsed.children[tai as usize])
                if targ.kind.is(NodeKind.TypeRegionArgument) { continue }
                let inner = if targ.kind.is(NodeKind.TypeArgument) && targ.children.end - targ.children.begin == 1u32 {
                    node(parsed, child(parsed, targ, 0u32))
                } else { targ }
                if arg_idx < prod.parameters.len() && inner.kind.is(NodeKind.TypeName) && inner.children.end - inner.children.begin == 1u32 {
                    if let success(aname) = take capture name(bytes, parsed, node(parsed, child(parsed, inner, 0u32))) {
                        let _ = prod_param_map.insert(prod.parameters[arg_idx].name.as_slice().to_vec(), aname.as_slice().to_vec())
                    }
                }
                arg_idx += 1usize
            }
            let prod_src = source_file(sources, prod_id.module_index)
            let prod_parsed = read prod_src.syntax
            let prod_bytes = prod_src.bytes.as_slice()
            let prod_mounts = read mounts[sources[prod_id.module_index].package_index]
            var field_enums = Map<List<u8>, (EnumId, List<List<u8>>)>()
            for fi in prod.members.children.begin..prod.members.children.end {
                let fnode = node(prod_parsed, prod_parsed.children[fi as usize])
                if fnode.kind.is(NodeKind.Function) || fnode.kind.is(NodeKind.Destructor) { continue }
                let success((fname, fann, _)) = take capture product_member(prod_bytes, prod_parsed, fnode) else { continue }
                if !fann.kind.is(NodeKind.TypeApply) || fann.children.end - fann.children.begin < 2u32 { continue }
                let fhead = node(prod_parsed, child(prod_parsed, fann, 0u32))
                let fargs = node(prod_parsed, child(prod_parsed, fann, 1u32))
                let success(present(NominalType.Enumeration(enum_id))) = capture annotation_nominal(sources, declarations,
                    prod_mounts, libraries, prod_id.module_index, fhead) else { continue }
                var sub_args = List<List<u8>>()
                for fai in fargs.children.begin..fargs.children.end {
                    let fa = node(prod_parsed, prod_parsed.children[fai as usize])
                    if fa.kind.is(NodeKind.TypeRegionArgument) { continue }
                    let fi_inner = if fa.kind.is(NodeKind.TypeArgument) && fa.children.end - fa.children.begin == 1u32 {
                        node(prod_parsed, child(prod_parsed, fa, 0u32))
                    } else { fa }
                    if fi_inner.kind.is(NodeKind.TypeName) && fi_inner.children.end - fi_inner.children.begin == 1u32 {
                        if let success(raw) = take capture name(prod_bytes, prod_parsed, node(prod_parsed, child(prod_parsed, fi_inner, 0u32))) {
                            if let present(mapped) = prod_param_map.get(raw) { sub_args.push(mapped.as_slice().to_vec()) }
                            else { sub_args.push(raw.as_slice().to_vec()) }
                        }
                    }
                }
                let _ = field_enums.insert(take fname, (enum_id, take sub_args))
            }
            if field_enums.is_empty() { continue }
            let members_parent = if let present(eb) = ext_body { eb } else { ext_node }
            for mi in members_parent.children.begin..members_parent.children.end {
                let fn_node = node(parsed, parsed.children[mi as usize])
                if !fn_node.kind.is(NodeKind.Function) { continue }
                var ret_scalar_name = List<u8>()
                var fn_body: SyntaxNode? = none
                for fci in fn_node.children.begin..fn_node.children.end {
                    let fch = node(parsed, parsed.children[fci as usize])
                    if fch.kind.is(NodeKind.TypeName) && fch.children.end - fch.children.begin == 1u32 {
                        if let success(_) = capture scalar_type(bytes, fch) {
                            if let success(rnm) = take capture name(bytes, parsed, node(parsed, child(parsed, fch, 0u32))) {
                                ret_scalar_name = rnm.as_slice().to_vec()
                            }
                        }
                    } else if fch.kind.is(NodeKind.Block) {
                        fn_body = present(fch)
                    }
                }
                if !ret_scalar_name.is_empty() {
                    if let present(fb) = fn_body {
                        try check_generic_ext_match_return(sources, declarations, scope_idx, bytes, parsed, fb,
                            field_enums, ext_params, ret_scalar_name.as_slice())
                    }
                }
            }
        }
        // Part B: generic product member methods — method-local `where T = U` with `U: Unpin`
        // must not leak `Unpin` to sibling methods on the same generic product.
        for pi in 0usize..declarations[scope_idx].products.len() {
            let prod = read declarations[scope_idx].products[pi]
            if prod.parameters.is_empty() || prod.application.is_present() { continue }
            var parent_params = Set<List<u8>>()
            var parent_unpin = Set<List<u8>>()
            for gi in 0usize..prod.parameters.len() {
                let pname = prod.parameters[gi].name.as_slice().to_vec()
                let _ = parent_params.insert(pname.as_slice().to_vec())
                if let present(bnode_id) = prod.parameters[gi].bound {
                    if tokens_contain_word(bytes, parsed, bnode_id, b"Unpin") {
                        let _ = parent_unpin.insert(take pname)
                    }
                }
            }
            for mi in prod.members.children.begin..prod.members.children.end {
                let member = node(parsed, parsed.children[mi as usize])
                if !member.kind.is(NodeKind.Function) { continue }
                var method_unpin = Set<List<u8>>()
                var local_unpin = Set<List<u8>>()
                var param_types = Map<List<u8>, List<u8>>()
                var mbody: SyntaxNode? = none
                for mci in member.children.begin..member.children.end {
                    let mch = node(parsed, parsed.children[mci as usize])
                    if mch.kind.is(NodeKind.GenericParameters) {
                        for gi in mch.children.begin..mch.children.end {
                            let gp = node(parsed, parsed.children[gi as usize])
                            if gp.children.end > gp.children.begin && tokens_contain_word(bytes, parsed, gp, b"Unpin") {
                                if let success(gn) = take capture name(bytes, parsed, node(parsed, child(parsed, gp, 0u32))) {
                                    let _ = method_unpin.insert(gn.as_slice().to_vec())
                                }
                            }
                        }
                    } else if mch.kind.is(NodeKind.Parameters) {
                        for ppi in mch.children.begin..mch.children.end {
                            let pnode = node(parsed, parsed.children[ppi as usize])
                            let poff = parameter_annotation(parsed, pnode)
                            if poff > 0u32 && (pnode.children.end - pnode.children.begin) > poff {
                                let pnm_node = node(parsed, child(parsed, pnode, 0u32))
                                let pty_node = node(parsed, child(parsed, pnode, poff))
                                if pty_node.kind.is(NodeKind.TypeName) && pty_node.children.end - pty_node.children.begin == 1u32 {
                                    if let success(pnm) = take capture name(bytes, parsed, pnm_node) {
                                        if let success(ptyn) = take capture name(bytes, parsed, node(parsed, child(parsed, pty_node, 0u32))) {
                                            let _ = param_types.insert(pnm.as_slice().to_vec(), ptyn.as_slice().to_vec())
                                        }
                                    }
                                }
                            }
                        }
                    } else if mch.kind.is(NodeKind.Constraints) {
                        for wi in mch.children.begin..mch.children.end {
                            let wpred = node(parsed, parsed.children[wi as usize])
                            if wpred.children.end - wpred.children.begin == 2u32 && tokens_contain_word(bytes, parsed, wpred, b"=") {
                                let lhs = node(parsed, child(parsed, wpred, 0u32))
                                let rhs = node(parsed, child(parsed, wpred, 1u32))
                                if lhs.kind.is(NodeKind.TypeName) && lhs.children.end - lhs.children.begin == 1u32 &&
                                    rhs.kind.is(NodeKind.TypeName) && rhs.children.end - rhs.children.begin == 1u32 {
                                    if let success(ln) = take capture name(bytes, parsed, node(parsed, child(parsed, lhs, 0u32))) {
                                        if let success(rn) = take capture name(bytes, parsed, node(parsed, child(parsed, rhs, 0u32))) {
                                            if method_unpin.contains(rn.as_slice().to_vec()) {
                                                let _ = local_unpin.insert(ln.as_slice().to_vec())
                                            } else if method_unpin.contains(ln.as_slice().to_vec()) {
                                                let _ = local_unpin.insert(rn.as_slice().to_vec())
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    } else if mch.kind.is(NodeKind.Block) {
                        mbody = present(mch)
                    }
                }
                if let present(mb) = mbody {
                    try check_pin_new_calls_in_method(bytes, parsed, mb, param_types, parent_params, parent_unpin, local_unpin)
                }
            }
        }
    }
}
