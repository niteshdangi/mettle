import alloc.hash_map.{ Map, Set };
import alloc.vec.{ List, with_capacity };
import core.iter.Iterator;
import mettle_foundation.Span;
import mettle_syntax.{ Kind, NodeId, NodeKind, Parsed, SyntaxNode };
import mettle_types.{ DataType, EffectPayload, FieldType, Pointee, ProductId, Scalar };
import super.super.checking.patterns.{ collect_tuple_pattern, optional_pattern };
import super.super.interface_solving.interfaces;
import super.super.{ CallbackBound, CallbackOutput, CheckError, CheckPhase, Context, FunctionHeader, GenericArgument, GenericBounds,
    GenericLocal, GenericMoves, GenericObligations, GenericPayload, GenericSignature, GenericType, TupleComponent, ValueType, child,
    has_byte_tail, integer, name, node, primitive_scalar, scalar_type, source_file, unsupported };
import super.super.types.nominal_types.{ byte_slice_annotation, inherited_read_contract, product_field_type, product_member, single_read_payload,
    thin_pointee };
import super.super.declaration.declaration_syntax.{ contains_generic_parameter, dependent_pointer, enumeration, generic_parameter, parameter_annotation,
    thin_pointer_access };
import super.super.resolution.name_lookup.{ constructor_target, function_target, generated_constructor, inside_module, ref_cell_new_root,
    static_method_declaration };
import super.super.resolution.intrinsics.{ intrinsic_root, macro_reference_scope, operator_span, type_query, unshadowed_core_module };
import super.obligations.{ check_generic_mut_method, generic_obligations, has_resolved_obligations, require_abstract_interface,
    require_concrete_bounds };
import super.specialization.{ checked_type_identity, concrete_generic_type, generic_call_argument, generic_tuple_component,
    require_generic_bounds, type_query_annotation };
import super.super.checking.places.{ optional_cell_access, optional_cell_read, product_field, require_borrow_field, ungroup, validate_cell_access };
import super.super.checking.body_checking.expression;

internal fn generic_signature(read bytes: [u8], read parsed: Parsed, generics: SyntaxNode,
    read parameters: List<NodeId>, result: NodeId, error: NodeId?, constant: bool,
    constraints: NodeId? = none): GenericSignature throws CheckError {
    var regions = List<List<u8>>()
    var names = List<List<u8>>()
    var bounds = List<GenericBounds>()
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
                let _ = try scalar_type(bytes, node(parsed, child(parsed, parameter, 1u32)))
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
                else { nominal.push(id) }
            }
        }
        if callback.is_present() && unsized {
            throw unsupported(parameter.span)
        }
        bounds.push(GenericBounds(static_bound, unsized, GenericObligations.Unresolved(take nominal), callback))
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
                    else {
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
                types.push(GenericType.ReadSliceParameter(slot, region_slot))
                takes.push(false)
                continue
            }
        }
        if let present(mode) = parameter.operation, byte_slice_annotation(bytes, parsed, annotation) {
            let access = parsed.tokens[mode as usize].span
            if read bytes[access.begin as usize..access.end as usize] == b"read" {
                types.push(GenericType.Bytes)
                takes.push(false)
                continue
            }
        }
        var ty = if annotation.kind.is(NodeKind.TypeOutcome) {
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
            GenericType.Parameter(slot)
        } else if let present(pointer) = try dependent_pointer(bytes, parsed, annotation, names) {
            pointer
        } else if let present(scalar) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]) {
            GenericType.Scalar(scalar)
        } else if annotation.kind.is(NodeKind.TypeName) || annotation.kind.is(NodeKind.TypePointer) ||
            annotation.kind.is(NodeKind.TypeApply) || annotation.kind.is(NodeKind.TypeOptional) ||
            annotation.kind.is(NodeKind.TypeTuple) || annotation.kind.is(NodeKind.TypeSources) ||
            annotation.kind.is(NodeKind.TypeErased) || annotation.kind.is(NodeKind.TypePinned) ||
            annotation.kind.is(NodeKind.TypeSlice) || annotation.kind.is(NodeKind.TypeArray) ||
            annotation.kind.is(NodeKind.TypeGroup) || annotation.kind.is(NodeKind.TypeBorrow) {
            GenericType.DeferredParameter(annotation_id, false)
        } else { throw unsupported(annotation.span) }
        var owned = false
        if let present(mode) = parameter.operation {
            let span = parsed.tokens[mode as usize].span
            let access = read bytes[span.begin as usize..span.end as usize]
            owned = access == b"take"
            if access == b"read" {
                ty = match ty {
                    GenericType.Parameter(index) => GenericType.ReadParameter(index),
                    GenericType.DeferredParameter(annotation, _) => GenericType.DeferredParameter(annotation, true),
                    _ => { throw unsupported(span) }
                }
            }
            else if access == b"mut" && (annotation.kind.is(NodeKind.TypeName) || annotation.kind.is(NodeKind.TypeApply) ||
                annotation.kind.is(NodeKind.TypeSources) || annotation.kind.is(NodeKind.TypeErased) ||
                annotation.kind.is(NodeKind.TypePinned) || annotation.kind.is(NodeKind.TypeSlice)) {
                ty = match ty {
                    GenericType.Parameter(index) => GenericType.MutParameter(index),
                    GenericType.Scalar(scalar) => {
                        if !scalar.has_scalar_storage() { throw unsupported(span) }
                        GenericType.MutScalar(scalar)
                    },
                    GenericType.DeferredParameter(id, _) => GenericType.DeferredMutParameter(id),
                    _ => { throw unsupported(span) }
                }
            }
            else if !owned { throw unsupported(span) }
        }
        if let GenericType.Parameter(index) = ty, bounds[index].unsized {
            throw CheckError(CheckPhase.Type, annotation.span, "by-value parameter requires a sized type")
        }
        if let present(slot) = try generic_parameter(bytes, parsed, annotation, names),
            let present(callback) = bounds[slot].callback {
            let borrowed_callback = if let GenericType.MutParameter(_) | GenericType.ReadParameter(_) = ty { true } else { false }
            if (!owned && !borrowed_callback) || constant { throw unsupported(annotation.span) }
            ty = GenericType.DirectCallback(slot, callback)
        }
        if let GenericType.DeferredOutcome(_, _) = ty, !owned { throw unsupported(annotation.span) }
        types.push(ty)
        takes.push(owned)
    }
    let annotation = node(parsed, result)
    let result_type = if annotation.kind.is(NodeKind.Block) {
        GenericType.Scalar(Scalar.Unit)
    } else if let present(index) = try generic_parameter(bytes, parsed, annotation, names) {
        if bounds[index].callback.is_present() { throw unsupported(annotation.span) }
        if bounds[index].unsized {
            throw CheckError(CheckPhase.Type, annotation.span, "function result requires a sized type")
        }
        GenericType.Parameter(index)
    } else if let present(pointer) = try dependent_pointer(bytes, parsed, annotation, names) {
        pointer
    } else if let present(scalar) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]) {
        GenericType.Scalar(scalar)
    } else if annotation.kind.is(NodeKind.TypeTuple) {
        if try contains_generic_parameter(bytes, parsed, annotation, names) { GenericType.TupleResult(result) }
        else { GenericType.DeferredResult(result) }
    } else if annotation.kind.is(NodeKind.TypeName) || annotation.kind.is(NodeKind.TypePointer) ||
        annotation.kind.is(NodeKind.TypeApply) || annotation.kind.is(NodeKind.TypeOptional) ||
        annotation.kind.is(NodeKind.TypeOutcome) || annotation.kind.is(NodeKind.TypeSources) ||
        annotation.kind.is(NodeKind.TypeErased) || annotation.kind.is(NodeKind.TypePinned) ||
        annotation.kind.is(NodeKind.TypeArray) || annotation.kind.is(NodeKind.TypeGroup) ||
        annotation.kind.is(NodeKind.TypeBorrow) ||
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
            present(GenericType.Parameter(index))
        } else if let present(scalar) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]) {
            present(GenericType.Scalar(scalar))
        } else if annotation.kind.is(NodeKind.TypeName) || annotation.kind.is(NodeKind.TypeApply) {
            present(GenericType.DeferredResult(id))
        } else { throw unsupported(annotation.span) }
    } else { none }
    GenericSignature(false, constant, take regions, take names, take bounds, take types, take takes, result_type, error_type)
}

internal fn dependent_product_parts(value: GenericType): (ProductId, usize)? {
    match value {
        GenericType.DependentProduct(origin, slot) => present((origin, slot)),
        GenericType.CopyProductParameter(origin, slot) => present((origin, slot)),
        _ => none,
    }
}

fn same_generic_type(lhs: GenericType, rhs: GenericType): bool {
    match (lhs, rhs) {
        (GenericType.ReadSliceParameter(a, r), GenericType.ReadSliceParameter(b, s)) => a == b && r == s,
        (GenericType.RefCell(a), GenericType.RefCell(b)) => a == b,
        (GenericType.ReadRefCell(a, r), GenericType.ReadRefCell(b, s)) => a == b && r == s,
        (GenericType.Scalar(left), GenericType.Scalar(right)) => left.is(right),
        (GenericType.Parameter(left), GenericType.Parameter(right)) => left == right,
        (GenericType.Pointer(left), GenericType.Pointer(right)) => left.is(right),
        (GenericType.ByteSlicePointer(left), GenericType.ByteSlicePointer(right)) => left as u32 == right as u32,
        (GenericType.PointerParameter(a, left), GenericType.PointerParameter(b, right)) =>
            a as u32 == b as u32 && left == right,
        (GenericType.Product(left), GenericType.Product(right)) => left.is(right),
        (GenericType.TupleResult(left), GenericType.TupleResult(right)) => left.index == right.index,
        (GenericType.DependentProduct(left, a), GenericType.DependentProduct(right, b)) => left.is(right) && a == b,
        (GenericType.CopyProductParameter(left, a), GenericType.CopyProductParameter(right, b)) => left.is(right) && a == b,
        (GenericType.ReadProduct(left), GenericType.ReadProduct(right)) => left.is(right),
        (GenericType.ReadByteProduct(left), GenericType.ReadByteProduct(right)) => left.is(right),
        (GenericType.Enumeration(left), GenericType.Enumeration(right)) => left.is(right),
        (GenericType.Outcome(a, left), GenericType.Outcome(b, right)) =>
            a == b && left.value_type().is(right.value_type()),
        (GenericType.CapturedOutcome(a, b), GenericType.CapturedOutcome(x, y)) => a.is(x) && b.is(y),
        (GenericType.Outcome(slot, err), GenericType.CapturedOutcome(ok, problem)) =>
            ok.is(GenericPayload.Parameter(slot)) && problem.is(GenericPayload.Concrete(err)),
        (GenericType.CapturedOutcome(ok, problem), GenericType.Outcome(slot, err)) =>
            ok.is(GenericPayload.Parameter(slot)) && problem.is(GenericPayload.Concrete(err)),
        (GenericType.StaticText, GenericType.StaticText) => true,
        (GenericType.Bytes, GenericType.Bytes) => true,
        (GenericType.ReadSlice(a), GenericType.ReadSlice(b)) => a.is(b),
        _ => false
    }
}

internal fn require_generic_type(actual: GenericType, expected: GenericType, span: Span): Unit throws CheckError {
    if let GenericType.Scalar(Scalar.Never) = actual { return }
    if let GenericType.ReadSliceParameter(element, region_slot) = actual,
        let GenericType.ReadSliceParameter(required, required_region) = expected,
        element == required && region_slot != required_region {
        throw CheckError(CheckPhase.Region, span, "slice does not originate from the required region")
    }
    if let GenericType.ReadRefCell(_, source) = actual, let GenericType.ReadRefCell(_, required) = expected,
        source != required {
        throw CheckError(CheckPhase.Region, span, "returned cell payload must come from the declared input source")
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
        return GenericType.PointerParameter(try thin_pointer_access(bytes, definition.syntax, annotation), slot)
    }
    let mounts = read context.package_mounts[context.sources[origin.module_index].package_index]
    match try product_field_type(context.sources, context.declarations, mounts, context.libraries, origin.module_index, none, annotation) {
        FieldType.Scalar(scalar) => GenericType.Scalar(scalar),
        FieldType.Product(product) => {
            if !context.layouts[product.module_index][product.index].value_eligible { throw unsupported(annotation.span) }
            GenericType.Product(product)
        },
        FieldType.ThinPointer(access, Pointee.Scalar(scalar)) =>
            GenericType.Pointer(mettle_types.ThinPointer(access, Pointee.Scalar(scalar))),
        FieldType.ThinPointer(access, Pointee.Product(product)) => {
            let target = Pointee.Product(product)
            if !thin_pointee(target, context.layouts) { throw unsupported(annotation.span) }
            GenericType.Pointer(mettle_types.ThinPointer(access, target))
        },
        _ => { throw unsupported(annotation.span) }
    }
}

internal fn generic_type_argument(read parsed: Parsed, id: NodeId): SyntaxNode throws CheckError {
    let argument = node(parsed, id)
    if !argument.kind.is(NodeKind.TypeArgument) || argument.operation.is_present() ||
        argument.children.end - argument.children.begin != 1u32 { throw unsupported(argument.span) }
    node(parsed, child(parsed, argument, 0u32))
}

internal fn generic_region(read bytes: [u8], read parsed: Parsed, region_name: SyntaxNode,
    read regions: List<List<u8>>): usize throws CheckError {
    let spelling = try name(bytes, parsed, region_name)
    for slot in 0usize..regions.len() {
        if spelling.as_slice() == regions[slot].as_slice() { return slot }
    }
    throw CheckError(CheckPhase.Region, region_name.span, "unknown generic region")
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
        NodeKind.Block => {
            let mark = moved.locals.len()
            var result = GenericType.Scalar(Scalar.Unit)
            for position in item.children.begin..item.children.end {
                let statement = parsed.children[position as usize]
                let syntax = node(parsed, statement)
                let last = position + 1u32 == item.children.end
                let returns = syntax.kind.is(NodeKind.Return)
                let produces = last && !syntax.semicolon
                let actual = try check_generic_value(context, signature, parameters, mut moved, statement,
                    tail && (produces || returns), false, if produces || returns { expected } else { none })
                if let GenericType.Scalar(Scalar.Never) = actual {
                    if !last { throw unsupported(node(parsed, parsed.children[(position + 1u32) as usize]).span) }
                    result = actual
                } else if produces { result = actual }
            }
            moved.restore(mark)
            result
        },
        NodeKind.Binding => {
            let op = try operator_span(parsed, item)
            if read bytes[op.begin as usize..op.end as usize] != b"let" ||
                item.children.end - item.children.begin != 2u32 { throw unsupported(item.span) }
            let pattern_id = child(parsed, item, 0u32)
            let pattern = node(parsed, pattern_id)
            let initial = child(parsed, item, 1u32)
            if node(parsed, initial).kind.is(NodeKind.LetElse) { throw unsupported(node(parsed, initial).span) }
            let actual = try check_generic_value(context, signature, parameters, mut moved, initial, false, false)
            if pattern.kind.is(NodeKind.PatternTuple) {
                if let GenericType.Scalar(Scalar.Never) = actual { return actual }
                try bind_generic_pattern(context, mut moved, pattern_id, actual)
                return GenericType.Scalar(Scalar.Unit)
            }
            if !pattern.kind.is(NodeKind.Name) { throw unsupported(pattern.span) }
            match actual {
                GenericType.Scalar(Scalar.Never) => { return actual },
                GenericType.Product(product) => {
                    if !context.layouts[product.module_index][product.index].value_eligible {
                        throw unsupported(node(parsed, initial).span)
                    }
                },
                GenericType.Scalar(_) | GenericType.Parameter(_) | GenericType.Enumeration(_) | GenericType.RefCell(_) => {},
                GenericType.Outcome(_, _) | GenericType.CapturedOutcome(_, _) => {},
                _ => { throw unsupported(node(parsed, initial).span) }
            }
            moved.bind(try name(bytes, parsed, pattern), actual)
            GenericType.Scalar(Scalar.Unit)
        },
        NodeKind.Capture => {
            let operand = ungroup(parsed, child(parsed, item, 0u32))
            let call = node(parsed, operand)
            if signature.implicit_read || signature.constant || !call.kind.is(NodeKind.Call) { throw unsupported(item.span) }
            let callee = node(parsed, child(parsed, call, 0u32))
            if callee.kind.is(NodeKind.GenericApply) || callee.kind.is(NodeKind.Field) {
                return try check_generic_value(context, signature, parameters, mut moved, operand, false, false,
                    none, false, present(item.span))
            }
            if !callee.kind.is(NodeKind.Name) || macro_reference_scope(source, callee.span.begin).is_present() {
                throw unsupported(callee.span)
            }
            let spelling = try name(bytes, parsed, callee)
            if moved.find_local(spelling.as_slice()).is_present() || parameters.contains_key(spelling) {
                throw unsupported(callee.span)
            }
            let target = try function_target(context, context.owner.module_index, spelling, callee.span)
            let owner = read context.declarations[target.module_index]
            let present(index) = owner.definition_ids[target.index] else { throw unsupported(callee.span) }
            let function = read owner.functions[index]
            try require_call_safety(function.unsafe_call, moved.unsafe_context, call.span)
            let present(error) = function.error else {
                throw CheckError(CheckPhase.Effects, item.span, "try/capture requires a typed throwing expression")
            }
            let present(ok) = function.result.effect_payload() else { throw unsupported(call.span) }
            let present(err) = error.effect_payload() else { throw unsupported(call.span) }
            if let EffectPayload.Product(product) = ok, !context.layouts[product.module_index][product.index].value_eligible {
                throw unsupported(call.span)
            }
            if let EffectPayload.Product(product) = err, !context.layouts[product.module_index][product.index].value_eligible {
                throw unsupported(call.span)
            }
            let args = node(parsed, child(parsed, call, 1u32))
            if args.children.end - args.children.begin != function.parameters.len() as u32 {
                throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
            }
            var completes = true
            for position in 0usize..function.parameters.len() {
                let argument = child(parsed, args, position as u32)
                let span = node(parsed, argument).span
                let parameter = match function.parameters[position] {
                    DataType.Scalar(scalar) => GenericType.Scalar(scalar),
                    DataType.Product(product) => {
                        if !context.layouts[product.module_index][product.index].value_eligible { throw unsupported(span) }
                        GenericType.Product(product)
                    },
                    DataType.Enumeration(id) => GenericType.Enumeration(id),
                    _ => { throw unsupported(span) }
                }
                let scalar = if let GenericType.Scalar(value) = parameter { present(value) } else { none }
                let actual = try check_generic_value(context, signature, parameters, mut moved, argument, false, false, scalar)
                try require_generic_type(actual, parameter, span)
                if let GenericType.Scalar(Scalar.Never) = actual {
                    if position + 1usize != function.parameters.len() { throw unsupported(span) }
                    completes = false
                }
            }
            if completes { GenericType.CapturedOutcome(GenericPayload.Concrete(ok), GenericPayload.Concrete(err)) }
            else { GenericType.Scalar(Scalar.Never) }
        },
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
        NodeKind.Conditions => {
            if item.children.end - item.children.begin != 1u32 { throw unsupported(item.span) }
            try check_generic_value(context, signature, parameters, mut moved, child(parsed, item, 0u32), false,
                false, present(Scalar.Bool))
        },
        NodeKind.Boolean => GenericType.Scalar(Scalar.Bool),
        NodeKind.Unit => GenericType.Scalar(Scalar.Unit),
        NodeKind.Text => {
            if parsed.tokens[item.tokens.begin as usize].kind.is(Kind.PrefixedText) { return GenericType.Bytes }
            GenericType.StaticText
        },
        NodeKind.Field => {
            let base = node(parsed, child(parsed, item, 0u32))
            if signature.implicit_read && base.kind.is(NodeKind.Name),
                let present(slot) = parameters.get(try name(bytes, parsed, base)),
                let GenericType.ReadInterface(_) = signature.parameters[*slot] {
                throw CheckError(CheckPhase.Type, item.span, "field access requires a product value")
            }
            if !signature.implicit_read { throw unsupported(item.span) }
            let actual = try check_generic_value(context, signature, parameters, mut moved,
                child(parsed, item, 0u32), false, false, none, true)
            let (product, borrowed) = match take actual {
                GenericType.ReadProduct(product) => (product, true),
                GenericType.Product(product) => (product, false),
                _ => { throw CheckError(CheckPhase.Type, item.span, "field access requires a product value") }
            }
            let (_, field) = try product_field(context, product, item)
            if borrowed && has_byte_tail(context.layouts[product.module_index][product.index]) {
                if !projecting { throw unsupported(item.span) }
                return GenericType.Bytes
            }
            if borrowed { try require_borrow_field(field, item.span) }
            match field {
                ValueType.Concrete(scalar) => GenericType.Scalar(scalar),
                ValueType.Product(product) => GenericType.Product(product),
                _ => { throw unsupported(item.span) }
            }
        },
        NodeKind.Index => {
            if !signature.implicit_read { throw unsupported(item.span) }
            let base = try check_generic_value(context, signature, parameters, mut moved, child(parsed, item, 0u32),
                false, false, none, true)
            let GenericType.Bytes = base else { throw unsupported(item.span) }
            let operand = child(parsed, item, 1u32)
            let index = try check_generic_value(context, signature, parameters, mut moved, operand, false, false, present(Scalar.I32))
            if !same_generic_type(index, GenericType.Scalar(Scalar.Usize)) {
                try require_generic_type(index, GenericType.Scalar(Scalar.I32), node(parsed, operand).span)
            }
            GenericType.Scalar(Scalar.U8)
        },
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
            GenericType.Scalar(scalar)
        },
        NodeKind.Binary => {
            let op = try operator_span(parsed, item)
            let spelling = read bytes[op.begin as usize..op.end as usize]
            if spelling != b"+" && spelling != b"-" && spelling != b"*" && spelling != b"/" && spelling != b"%" {
                throw unsupported(op)
            }
            let lhs = child(parsed, item, 0u32)
            let rhs = child(parsed, item, 1u32)
            let left = try check_generic_value(context, signature, parameters, mut moved, lhs, false, false, expected)
            let GenericType.Scalar(scalar) = left else { throw unsupported(op) }
            if scalar.integer_width() == 0u32 {
                throw CheckError(CheckPhase.Type, op, "arithmetic operands must be integers of the same type")
            }
            let right = try check_generic_value(context, signature, parameters, mut moved, rhs, false, false, present(scalar))
            try require_generic_type(right, left, node(parsed, rhs).span)
            left
        },
        NodeKind.Name => {
            let spelling = try name(bytes, parsed, item)
            if let present(index) = moved.find_local(spelling.as_slice()) {
                let value = moved.locals[index].value
                let slot = signature.parameters.len() + index
                return try use_generic_binding(mut moved.slots, slot, value, true, taking, item.span)
            }
            let present(slot) = parameters.get(spelling) else {
                throw CheckError(CheckPhase.Name, item.span, "unresolved value in generic function")
            }
            let slot = *slot
            let value_type = signature.parameters[slot]
            if let GenericType.FormatMessage(_) = value_type {
                throw CheckError(CheckPhase.Type, item.span, "a 'format' parameter can only be forwarded to another 'format' parameter or used as a method receiver")
            }
            if let GenericType.MutScalar(scalar) = value_type {
                if taking { throw CheckError(CheckPhase.Ownership, item.span, "cannot move out of a viewed place") }
                return GenericType.Scalar(scalar)
            }
            if let GenericType.ReadInterface(_) | GenericType.MutProduct(_) | GenericType.MutParameter(_) = value_type {
                throw unsupported(item.span)
            }
            try use_generic_binding(mut moved.slots, slot, value_type, signature.takes[slot], taking, item.span)
        },
        NodeKind.Unary => {
            let op = try operator_span(parsed, item)
            if read bytes[op.begin as usize..op.end as usize] == b"read" {
                let operand = child(parsed, item, 0u32)
                let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, false)
                if let GenericType.ReadRefCell(_, _) = actual { return actual }
                throw unsupported(item.span)
            }
            if signature.implicit_read || read bytes[op.begin as usize..op.end as usize] != b"take" {
                throw unsupported(item.span)
            }
            try check_generic_value(context, signature, parameters, mut moved, child(parsed, item, 0u32), false, true)
        },
        NodeKind.Assign => {
            let lhs = child(parsed, item, 0u32)
            let target = node(parsed, ungroup(parsed, lhs))
            let op = try operator_span(parsed, item)
            let spelling = read bytes[op.begin as usize..op.end as usize]
            if target.kind.is(NodeKind.Name) {
                let binding = try name(bytes, parsed, target)
                if moved.find_local(binding.as_slice()).is_none(), let present(slot) = parameters.get(binding),
                    let GenericType.MutScalar(scalar) = signature.parameters[*slot] {
                    if spelling != b"=" {
                        if spelling != b"+=" && spelling != b"-=" && spelling != b"*=" &&
                            spelling != b"/=" && spelling != b"%=" { throw unsupported(op) }
                        if scalar.integer_width() == 0u32 {
                            throw CheckError(CheckPhase.Type, item.span, "operator is not available for this scalar type")
                        }
                    }
                    let rhs = child(parsed, item, 1u32)
                    let actual = try check_generic_value(context, signature, parameters, mut moved, rhs, false, false, present(scalar))
                    try require_generic_type(actual, GenericType.Scalar(scalar), node(parsed, rhs).span)
                    if let GenericType.Scalar(Scalar.Never) = actual { return actual }
                    return GenericType.Scalar(Scalar.Unit)
                }
            }
            let present((_, slot)) = try generic_cell_deref(context, signature, parameters, moved, lhs,
                moved.unsafe_context) else { throw unsupported(item.span) }
            if spelling != b"=" { throw unsupported(op) }
            let rhs = node(parsed, ungroup(parsed, child(parsed, item, 1u32)))
            if rhs.kind.is(NodeKind.Present) {
                let operand = child(parsed, rhs, 0u32)
                let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, true)
                try require_generic_type(actual, GenericType.RefCell(slot), node(parsed, operand).span)
                if let GenericType.Scalar(Scalar.Never) = actual { return actual }
            } else if !rhs.kind.is(NodeKind.None) { throw unsupported(rhs.span) }
            GenericType.Scalar(Scalar.Unit)
        },
        NodeKind.Return => {
            if !tail {
                let GenericType.ReadRefCell(_, _) = signature.result else { throw unsupported(item.span) }
            }
            if item.children.end - item.children.begin != 1u32 { throw unsupported(item.span) }
            let actual = try check_generic_value(context, signature, parameters, mut moved,
                child(parsed, item, 0u32), true, false, expected)
            try require_generic_type(actual, signature.result, item.span)
            GenericType.Scalar(Scalar.Never)
        },
        NodeKind.Throw => {
            let present(error) = signature.error else {
                throw CheckError(CheckPhase.Effects, item.span, "throw requires a typed failure result")
            }
            let scalar = if let GenericType.Scalar(value) = error { present(value) } else { none }
            let operand = child(parsed, item, 0u32)
            let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, false, scalar)
            try require_generic_type(actual, error, node(parsed, operand).span)
            GenericType.Scalar(Scalar.Never)
        },
        NodeKind.If => {
            if item.children.end - item.children.begin != 3u32 { throw unsupported(item.span) }
            let condition = child(parsed, item, 0u32)
            let test = try check_generic_value(context, signature, parameters, mut moved, condition, false, false, present(Scalar.Bool))
            try require_generic_type(test, GenericType.Scalar(Scalar.Bool), node(parsed, condition).span)
            let before = moved.slots.as_slice().to_vec()
            let lhs = try check_generic_value(context, signature, parameters, mut moved, child(parsed, item, 1u32), tail, false, expected)
            let consequent = moved.slots.as_slice().to_vec()
            moved.slots = take before
            let rhs = try check_generic_value(context, signature, parameters, mut moved, child(parsed, item, 2u32), tail, false, expected)
            if let GenericType.Scalar(Scalar.Never) = lhs { return rhs }
            if let GenericType.Scalar(Scalar.Never) = rhs {
                moved.slots = take consequent
                return lhs
            }
            try require_generic_type(rhs, lhs, item.span)
            for index in 0usize..moved.slots.len() { moved.slots[index] = moved.slots[index] || consequent[index] }
            lhs
        },
        NodeKind.Match => try check_generic_match(context, signature, parameters, mut moved, item, tail, expected),
        NodeKind.Tuple => {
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
                    let scalar = if let GenericType.Scalar(value) = required { present(value) } else { none }
                    let operand = child(parsed, item, index)
                    let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false,
                        false, scalar)
                    if let GenericType.Scalar(Scalar.Never) = actual {
                        if index + 1u32 != count { throw unsupported(node(parsed, operand).span) }
                        return actual
                    }
                    try require_generic_type(actual, required, node(parsed, operand).span)
                }
                return signature.result
            }
            let GenericType.Product(product) = signature.result else { throw unsupported(item.span) }
            if !tail || signature.constant ||
                !context.declarations[product.module_index].products[product.index].members.kind.is(NodeKind.TypeTuple) {
                throw unsupported(item.span)
            }
            try check_generic_copy_fields(context, signature, parameters, mut moved, product, item, item.span)
            GenericType.Product(product)
        },
        NodeKind.Call => {
            let application = node(parsed, child(parsed, item, 0u32))
            if !signature.constant, let present(root) = take try ref_cell_new_root(context, application),
                moved.find_local(root.as_slice()).is_none(), !parameters.contains_key(root),
                unshadowed_core_module(context, context.owner.module_index, root), context.libraries.contains_key(root) {
                let args = node(parsed, child(parsed, item, 1u32))
                if args.children.end - args.children.begin != 1u32 {
                    throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
                }
                let operand = child(parsed, args, 0u32)
                let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, true)
                if let GenericType.Scalar(Scalar.Never) = actual { return actual }
                let GenericType.Parameter(slot) = actual else { throw unsupported(node(parsed, operand).span) }
                return GenericType.RefCell(slot)
            }
            if let present(root) = take try intrinsic_root(context, application, b"abort", b"intrinsics"),
                moved.find_local(root.as_slice()).is_none(), !parameters.contains_key(root),
                unshadowed_core_module(context, context.owner.module_index, root) {
                let args = node(parsed, child(parsed, item, 1u32))
                if args.children.begin != args.children.end {
                    throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
                }
                return GenericType.Scalar(Scalar.Never)
            }
            if !signature.implicit_read && application.kind.is(NodeKind.Field) {
                let base = node(parsed, child(parsed, application, 0u32))
                if base.kind.is(NodeKind.Name) {
                    let spelling = try name(bytes, parsed, base)
                    if moved.find_local(spelling.as_slice()).is_none(), let present(slot) = parameters.get(spelling) {
                        let method = node(parsed, child(parsed, application, 1u32))
                        let args = node(parsed, child(parsed, item, 1u32))
                        let parameter = signature.parameters[*slot]
                        if let GenericType.ReadSliceParameter(_, _) | GenericType.Bytes = parameter {
                            let member = try name(bytes, parsed, method)
                            if member.as_slice() != b"len" { throw unsupported(method.span) }
                            if args.children.begin != args.children.end {
                                throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
                            }
                            if let present(span) = capturing {
                                throw CheckError(CheckPhase.Effects, span, "try/capture requires a typed throwing expression")
                            }
                            return GenericType.Scalar(Scalar.Usize)
                        }
                        if let GenericType.MutParameter(index) = parameter {
                            return try check_generic_mut_method(context, signature, parameters, mut moved, index, method, args, capturing)
                        }
                    }
                }
            }
            if let present(span) = capturing, !application.kind.is(NodeKind.GenericApply) {
                throw unsupported(span)
            }
            if signature.implicit_read {
                if !application.kind.is(NodeKind.Field) { throw unsupported(application.span) }
                let base = node(parsed, child(parsed, application, 0u32))
                let method = node(parsed, child(parsed, application, 1u32))
                let method_name = try name(bytes, parsed, method)
                let args = node(parsed, child(parsed, item, 1u32))
                if !base.kind.is(NodeKind.Name) {
                    if method_name.as_slice() != b"len" || args.children.begin != args.children.end { throw unsupported(item.span) }
                    let value = try check_generic_value(context, signature, parameters, mut moved,
                        child(parsed, application, 0u32), false, false, none, true)
                    let GenericType.Bytes = value else { throw unsupported(base.span) }
                    return GenericType.Scalar(Scalar.Usize)
                }
                let present(slot) = parameters.get(try name(bytes, parsed, base)) else { throw unsupported(base.span) }
                let GenericType.ReadInterface(bound) = signature.parameters[*slot] else { throw unsupported(base.span) }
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
                    try require_generic_type(actual, GenericType.Scalar(scalar), node(parsed, operand).span)
                }
                if let DataType.Scalar(scalar) = result { return GenericType.Scalar(scalar) }
                if projecting {
                    match result {
                        DataType.ReadProductPlace(product) | DataType.ReadByteProduct(product) => { return GenericType.ReadProduct(product) },
                        _ => {}
                    }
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
                    if callback.taking {
                        if moved.slots[*slot] {
                            throw CheckError(CheckPhase.Ownership, application.span, "consuming callable may have been moved")
                        }
                        moved.slots[*slot] = true
                    }
                    return match callback.output {
                        CallbackOutput.Parameter(slot) => GenericType.Parameter(slot),
                        CallbackOutput.Scalar(scalar) => GenericType.Scalar(scalar),
                        CallbackOutput.Deferred(output) => GenericType.DeferredResult(output)
                    }
                }
                if moved.find_local(spelling.as_slice()).is_present() || parameters.contains_key(spelling) {
                    throw unsupported(application.span)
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
                        if field.kind.is(NodeKind.Destructor) { continue }
                        if index >= args.children.end - args.children.begin {
                            throw CheckError(CheckPhase.Type, item.span, "constructor argument count does not match its fields")
                        }
                        let (_, annotation, exported) = try product_member(definition.bytes.as_slice(), definition.syntax, field)
                        if !exported && !inside_module(context.sources, context.owner.module_index, origin.module_index) {
                            throw CheckError(CheckPhase.Name, application.span, "constructor has a private product field")
                        }
                        let ty = try dependent_constructor_field(context, origin, slot, annotation)
                        let scalar = if let GenericType.Scalar(value) = ty { present(value) } else { none }
                        let operand = child(parsed, args, index)
                        let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, false, scalar)
                        try require_generic_type(actual, ty, node(parsed, operand).span)
                        index += 1u32
                    }
                    if index != args.children.end - args.children.begin {
                        throw CheckError(CheckPhase.Type, item.span, "constructor argument count does not match its fields")
                    }
                    return signature.result
                }
                let target = try constructor_target(context, context.owner.module_index, spelling, application.span)
                let present(product) = try generated_constructor(context, target, application.span) else {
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
                    let GenericType.MutProduct(product) = signature.parameters[*slot] else {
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
                        !function.parameters[0usize].is(DataType.ProductPlace(product)) {
                        throw CheckError(CheckPhase.Type, actual.span, "argument does not match the parameter type")
                    }
                    let DataType.Scalar(result) = function.result else { throw unsupported(item.span) }
                    return GenericType.Scalar(result)
                }
                let args = node(parsed, child(parsed, item, 1u32))
                try check_generic_copy_fields(context, signature, parameters, mut moved, product, args, application.span)
                return GenericType.Product(product)
            }
            if !application.kind.is(NodeKind.GenericApply) { throw unsupported(application.span) }
            let callee = node(parsed, child(parsed, application, 0u32))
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
                return if identity { GenericType.Scalar(Scalar.U64) } else { GenericType.StaticText }
            }
            if macro_reference_scope(source, callee.span.begin).is_present() {
                throw unsupported(callee.span)
            }
            let scope = context.owner.module_index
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
                    throw unsupported(callee.span)
                }
                method
            } else {
                if !callee.kind.is(NodeKind.Name) { throw unsupported(callee.span) }
                let spelling = try name(bytes, parsed, callee)
                if moved.find_local(spelling.as_slice()).is_present() || parameters.contains_key(spelling) {
                    throw unsupported(callee.span)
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
            var region_arguments = with_capacity<usize>(region_count)
            for position in types.children.begin..types.children.end {
                let argument = node(parsed, parsed.children[position as usize])
                if !argument.kind.is(NodeKind.TypeRegionArgument) { continue }
                if region_arguments.len() == region_count {
                    throw CheckError(CheckPhase.Region, argument.span, "excess explicit region arguments")
                }
                if argument.children.end - argument.children.begin != 1u32 { throw unsupported(argument.span) }
                let region_name = node(parsed, child(parsed, argument, 0u32))
                region_arguments.push(try generic_region(bytes, parsed, region_name, signature.regions))
            }
            if region_arguments.len() != region_count {
                throw CheckError(CheckPhase.Feature, types.span, "native generic region inference is not supported yet")
            }
            if (types.children.end - types.children.begin) as usize - region_count != called.names.len() {
                throw CheckError(CheckPhase.Type, types.span, "generic argument count does not match its type parameters")
            }
            var arguments = with_capacity<GenericType>(called.names.len())
            var unchanged = true
            for position in types.children.begin..types.children.end {
                let id = parsed.children[position as usize]
                if node(parsed, id).kind.is(NodeKind.TypeRegionArgument) { continue }
                let argument = try generic_type_argument(parsed, id)
                let index = arguments.len()
                let bound = read called.bounds[index]
                if bound.callback.is_present() { throw unsupported(argument.span) }
                if let present(slot) = try generic_parameter(bytes, parsed, argument, signature.names) {
                    try require_generic_bounds(bound, signature.bounds[slot].unsized,
                        signature.bounds[slot].static_bound.is_present(), argument.span)
                    unchanged = unchanged && slot == index
                    arguments.push(GenericType.Parameter(slot))
                } else {
                    if !argument.kind.is(NodeKind.TypeName) { throw unsupported(argument.span) }
                    let concrete = try generic_call_argument(context, argument)
                    try require_concrete_bounds(context, bound, concrete, argument.span)
                    let GenericArgument.Named(ty) = concrete else { throw unsupported(argument.span) }
                    arguments.push(match ty {
                        Pointee.Scalar(scalar) => GenericType.Scalar(scalar),
                        Pointee.Product(product) => GenericType.Product(product),
                        Pointee.Enumeration(id) => GenericType.Enumeration(id)
                    })
                    unchanged = false
                }
            }
            for index in 0usize..arguments.len() {
                if let GenericType.Parameter(slot) = arguments[index],
                    has_resolved_obligations(called.bounds[index]) {
                    for obligation in generic_obligations(called.bounds[index]) {
                        if !unchanged { throw unsupported(types.span) }
                        try require_abstract_interface(signature.bounds[slot], obligation, region_arguments.as_slice(), types.span)
                    }
                }
            }
            let args = node(parsed, child(parsed, item, 1u32))
            if args.children.end - args.children.begin != called.parameters.len() as u32 {
                throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
            }
            var completes = true
            for index in 0usize..called.parameters.len() {
                let operand = child(parsed, args, index as u32)
                let span = node(parsed, operand).span
                let required = try remap_generic_type(called.parameters[index], arguments.as_slice(),
                    region_arguments.as_slice(), unchanged, span)
                let expected = if let GenericType.Scalar(scalar) = required { present(scalar) } else { none }
                let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false,
                    called.takes[index], expected)
                try require_generic_type(actual, required, span)
                if let GenericType.Scalar(Scalar.Never) = actual {
                    if index + 1usize != called.parameters.len() { throw unsupported(span) }
                    completes = false
                }
            }
            let result = try remap_generic_type(called.result, arguments.as_slice(), region_arguments.as_slice(), unchanged, item.span)
            if let present(at) = capturing {
                let present(error) = called.error else {
                    throw CheckError(CheckPhase.Effects, at, "try/capture requires a typed throwing expression")
                }
                let problem = try remap_generic_type(error, arguments.as_slice(), region_arguments.as_slice(), unchanged, item.span)
                let ok = try generic_capture_payload(context, result, item.span)
                let err = try generic_capture_payload(context, problem, item.span)
                if completes { return GenericType.CapturedOutcome(ok, err) }
            } else {
                if called.error.is_present() {
                    throw CheckError(CheckPhase.Effects, item.span, "throwing call requires try or capture")
                }
                if completes { return result }
            }
            GenericType.Scalar(Scalar.Never)
        },
        _ => { throw unsupported(item.span) }
    }
}

fn remap_generic_type(value: GenericType, read arguments: [GenericType], read regions: [usize],
    unchanged: bool, span: Span): GenericType throws CheckError {
    match value {
        GenericType.Parameter(slot) => arguments[slot],
        GenericType.ReadSliceParameter(slot, region_slot) => {
            let GenericType.Parameter(element) = arguments[slot] else { throw unsupported(span) }
            GenericType.ReadSliceParameter(element, regions[region_slot])
        },
        GenericType.Scalar(_) | GenericType.Product(_) | GenericType.Enumeration(_) | GenericType.Pointer(_) | GenericType.StaticText | GenericType.Bytes => value,
        GenericType.TupleResult(_) => { throw unsupported(span) },
        _ => {
            if !unchanged { throw unsupported(span) }
            value
        }
    }
}

fn generic_capture_payload<region r>(read context: Context<region r>, value: GenericType, span: Span): GenericPayload throws CheckError {
    if let GenericType.Parameter(slot) = value { return GenericPayload.Parameter(slot) }
    if let GenericType.Product(product) = value {
        if !context.declarations[product.module_index].products[product.index].copyable ||
            !context.layouts[product.module_index][product.index].value_eligible { throw unsupported(span) }
    } else if let GenericType.Enumeration(id) = value {
        let enumeration = read context.declarations[id.module_index].enumerations[id.index]
        if !enumeration.copyable || !enumeration.value_eligible { throw unsupported(span) }
    }
    let present(ty) = concrete_generic_type(value) else { throw unsupported(span) }
    let present(payload) = ty.effect_payload() else { throw unsupported(span) }
    GenericPayload.Concrete(payload)
}

fn check_generic_copy_fields<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, product: ProductId, arguments: SyntaxNode,
    span: Span): Unit throws CheckError {
    let parsed = read context.source.syntax
    let state = read context.layouts[product.module_index][product.index]
    if !state.value_eligible { throw unsupported(span) }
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
        let (expected, scalar) = match field.field_type {
            FieldType.Scalar(scalar) => (GenericType.Scalar(scalar), present(scalar)),
            FieldType.Product(id) => (GenericType.Product(id), none),
            _ => { throw unsupported(span) }
        }
        let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, false, scalar)
        try require_generic_type(actual, expected, span)
    }
}

fn use_generic_binding(mut slots: List<bool>, slot: usize, value: GenericType, owned: bool,
    taking: bool, span: Span): GenericType throws CheckError {
    if let GenericType.DirectCallback(_, _) = value { throw unsupported(span) }
    if slots[slot] { throw CheckError(CheckPhase.Ownership, span, "generic binding has already been moved") }
    if taking, let GenericType.ReadProduct(_) | GenericType.ReadByteProduct(_) | GenericType.ReadSliceParameter(_, _) | GenericType.Bytes = value {
        throw CheckError(CheckPhase.Ownership, span, "cannot move from a readonly place")
    }
    if taking, let GenericType.ReadRefCell(_, _) | GenericType.RefCellParameter(_, _) = value {
        throw CheckError(CheckPhase.Ownership, span, "cannot move from a readonly place")
    }
    if let GenericType.RefCell(_) = value, !taking || !owned {
        throw CheckError(CheckPhase.Ownership, span, "an owned place must be moved with take")
    }
    if let GenericType.DependentProduct(_, _) = value, !taking || !owned {
        throw CheckError(CheckPhase.Ownership, span, "dependent product requires an owned value and a consuming use")
    }
    if let GenericType.Parameter(_) | GenericType.Outcome(_, _) | GenericType.CapturedOutcome(_, _) = value, !taking || !owned {
        throw CheckError(CheckPhase.Type, span, "unbounded type parameter requires an owned value and a consuming use")
    }
    if taking { slots[slot] = true }
    value
}

internal fn generic_payload(payload: EffectPayload, span: Span): GenericType throws CheckError {
    match payload {
        EffectPayload.Scalar(scalar) => GenericType.Scalar(scalar),
        EffectPayload.Product(id) => GenericType.Product(id),
        EffectPayload.Enumeration(id) => GenericType.Enumeration(id),
        EffectPayload.Pointer(pointer) => GenericType.Pointer(pointer),
        _ => { throw unsupported(span) }
    }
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
    let GenericType.Product(product) = value else {
        if let GenericType.Parameter(_) = value { throw unsupported(pattern.span) }
        throw CheckError(CheckPhase.Type, pattern.span, "tuple pattern requires a tuple value")
    }
    var entries = List<(NodeId, TupleComponent)>()
    var names = Set<List<u8>>()
    try collect_tuple_pattern(context, id, TupleComponent.Pointee(Pointee.Product(product)), mut entries, mut names)
    for (binding, field) in entries.as_slice() {
        let leaf = node(parsed, binding)
        if !leaf.kind.is(NodeKind.Name) { continue }
        let ty = match field {
            TupleComponent.Pointee(Pointee.Scalar(scalar)) => GenericType.Scalar(scalar),
            TupleComponent.Pointee(Pointee.Product(product)) => GenericType.Product(product),
            TupleComponent.Pointee(Pointee.Enumeration(id)) => GenericType.Enumeration(id),
            TupleComponent.Outcome(_) | TupleComponent.Optional(_) | TupleComponent.Pointer(_, _) | TupleComponent.StaticText | TupleComponent.StaticBytes | TupleComponent.MutBytes => { throw unsupported(leaf.span) }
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

fn check_generic_match<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode,
    tail: bool, expected: Scalar?): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let source = child(parsed, item, 0u32)
    let outcome = if let present(token) = item.operation {
        let access = parsed.tokens[token as usize].span
        if read bytes[access.begin as usize..access.end as usize] != b"take" { throw unsupported(access) }
        let value = try check_generic_value(context, signature, parameters, mut moved, source, false, true)
        if let GenericType.Outcome(_, _) | GenericType.CapturedOutcome(_, _) = value {}
        else { throw unsupported(node(parsed, source).span) }
        value
    } else {
        let present((operand, unsafe_context, discarded)) = try optional_cell_read(context.source, source, moved.unsafe_context) else {
            throw unsupported(item.span)
        }
        let present((parameter, slot)) = try generic_cell_deref(context, signature, parameters, moved, operand, unsafe_context) else {
            throw unsupported(node(parsed, operand).span)
        }
        if discarded { throw CheckError(CheckPhase.Type, node(parsed, source).span, "optional patterns require an optional scrutinee") }
        GenericType.OptionalRefCell(slot, parameter)
    }
    let before = moved.slots.as_slice().to_vec()
    var joined = before.as_slice().to_vec()
    var succeeded = false
    var failed = false
    var result = GenericType.Scalar(Scalar.Never)
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm = node(parsed, parsed.children[position as usize])
        let pattern = node(parsed, child(parsed, arm, 0u32))
        let arity = pattern.children.end - pattern.children.begin
        if arm.children.end - arm.children.begin != 2u32 || !pattern.kind.is(NodeKind.PatternVariant) ||
            arity == 0u32 { throw unsupported(pattern.span) }
        let tag = node(parsed, child(parsed, pattern, 0u32)).span
        let spelling = read bytes[tag.begin as usize..tag.end as usize]
        let alternate = if let GenericType.OptionalRefCell(_, _) = outcome { try optional_pattern(spelling, arity, pattern.span) } else {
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
                let ty = match outcome {
                    GenericType.OptionalRefCell(slot, source) => GenericType.ReadRefCell(slot, source),
                    GenericType.Outcome(slot, err) =>
                        if alternate { try generic_payload(err, binding.span) } else { GenericType.Parameter(slot) },
                    GenericType.CapturedOutcome(ok, err) => match if alternate { err } else { ok } {
                        GenericPayload.Parameter(slot) => GenericType.Parameter(slot),
                        GenericPayload.Concrete(payload) => try generic_payload(payload, binding.span)
                    },
                    _ => { panic("checked match input is not tagged") }
                }
                try bind_generic_pattern(context, mut moved, binding_id, ty)
            }
        }
        let branch = child(parsed, arm, 1u32)
        let actual = try check_generic_value(context, signature, parameters, mut moved, branch, tail, false, expected)
        moved.restore(mark)
        if let GenericType.Scalar(Scalar.Never) = actual { continue }
        if let GenericType.Scalar(Scalar.Never) = result { result = actual }
        else { try require_generic_type(actual, result, node(parsed, branch).span) }
        for index in 0usize..joined.len() { joined[index] = joined[index] || moved.slots[index] }
    }
    if !succeeded || !failed { throw CheckError(CheckPhase.Type, item.span, "nonexhaustive match") }
    moved.slots = take joined
    result
}

internal fn check_generic_body<region r>(read context: Context<region r>, read header: FunctionHeader, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>): Unit throws CheckError {
    if header.method_receiver.is_present() { return }
    if let GenericType.TupleResult(result) = signature.result {
        let parsed = read context.source.syntax
        let tuple = node(parsed, result)
        for position in tuple.children.begin..tuple.children.end {
            let _ = try generic_tuple_component(context, context.owner.module_index, signature,
                node(parsed, parsed.children[position as usize]))
        }
    }
    var moved = GenericMoves(with_capacity<bool>(signature.parameters.len()), List<GenericLocal>(), header.unsafe_call)
    for _ in 0usize..signature.parameters.len() { moved.slots.push(false) }
    let expected = if let GenericType.Scalar(scalar) = signature.result { present(scalar) } else { none }
    let actual = try check_generic_value(context, signature, parameters, mut moved, header.body, true, false, expected)
    try require_generic_type(actual, signature.result, node(context.source.syntax, header.body).span)
    for index in 0usize..signature.parameters.len() {
        if let GenericType.Parameter(_) = signature.parameters[index], !signature.takes[index] {
            throw unsupported(node(context.source.syntax, header.parameters[index]).span)
        }
    }
}
