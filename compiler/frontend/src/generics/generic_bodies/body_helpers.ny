import alloc.hash_map.{ Map }
import alloc.vec.{ List }
import nylon_foundation.{ Span }
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode }
import nylon_types.{ DataType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement }
import super.super.super.{ CheckError, CheckPhase, CheckReason, Context, FunctionDeclaration, FunctionId, GenericArgument, ConstParameter, GenericMoves, GenericPayload, GenericSignature, GenericType, ValueType, child, name, node, primitive_scalar, source_file }
import super.super.super.syntax_access.unsupported_reason
import super.super.super.types.nominal_types.{ product_field_type, thin_pointee }
import super.super.super.declaration.declaration_syntax.{ generic_parameter, thin_pointer_access }
import super.super.super.resolution.name_lookup.{ declared_module }
import super.super.obligations.{ check_generic_format_argument, generic_obligations, has_resolved_obligations, require_abstract_interface, require_concrete_bounds }
import super.super.specialization.type_helpers.{ require_generic_bounds }
import super.super.super.checking.body_checking.{ expression }
import super.super.super.checking.store_support.{ scalar_to_store }
import super.bare_calls.{ check_bare_call }
import super.body_checks.{ require_generic_marker_bounds }
import super.generic_projection.{ concrete_generic_type_data, generic_place_root, generic_read_product_matches }
import super.generic_values.{ check_generic_value, concrete_dependent_product, concrete_product_argument }
import super.signatures.{ gt_any_product, gt_is_never, gt_is_text, gt_mut_product, gt_read_product, gt_scalar }

pub parent fn const_array_type(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode,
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

pub parent fn same_generic_type(lhs: GenericType, rhs: GenericType): bool {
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
        if !pointer { throw unsupported_reason(target.span, CheckReason.UnsupportedGenericConstructorField) }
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
        if !context.layouts[product.module_index][product.index].value_eligible { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericConstructorField) }
        GenericType.Store(tid)
    } else if let present(ptr) = context.types.store.field_pointer_of(field_ty) {
        match ptr.pointee {
            Pointee.Scalar(_) => GenericType.Store(tid),
            Pointee.Product(_) => {
                if !thin_pointee(context.types.store, ptr.pointee, context.layouts) { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericConstructorField) }
                GenericType.Store(tid)
            },
            _ => { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericConstructorField) }
        }
    } else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericConstructorField) }
}

internal fn generic_type_argument(read parsed: Parsed, id: NodeId): SyntaxNode throws CheckError {
    let argument = node(parsed, id)
    // An owner type's payload stands in for its library product's single argument.
    let ordinal = argument.kind as u32
    if !argument.kind.is(NodeKind.TypeArgument) && !argument.kind.is(NodeKind.TypeConstArgument) && !argument.kind.is(NodeKind.TypeRegionArgument) && (argument.kind.is(NodeKind.TypeName) ||
        (ordinal >= (NodeKind.TypeGroup as u32) && ordinal <= (NodeKind.TypeEffect as u32))) { return argument }
    if !argument.kind.is(NodeKind.TypeArgument) || argument.operation.is_present() ||
        argument.children.end - argument.children.begin != 1u32 { throw unsupported_reason(argument.span, CheckReason.UnsupportedGenericTypeArgument) }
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

pub parent fn generic_list_element<region r>(read context: Context<region r>, value: GenericType): SliceElement? {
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

pub parent fn generic_slice_value(read store: nylon_types.TypeStore, element: SliceElement, span: Span): GenericType throws CheckError {
    match element {
        SliceElement.Byte => GenericType.Store(nylon_types.store.records.TypeId.u8()),
        SliceElement.Scalar(scalar) => GenericType.Store(scalar_to_store(scalar)),
        SliceElement.Product(product) => GenericType.Store(store.place(Pointee.Product(product), PointerAccess.Read).id()),
        SliceElement.Enumeration(id) => GenericType.Store(store.enumeration_data(id).id()),
        SliceElement.Optional(payload) => GenericType.Store(store.find_optional_data(payload).or_panic().id()),
        SliceElement.Text | SliceElement.Store(_) => { throw unsupported_reason(span, CheckReason.UnsupportedGenericSliceElement) },
    }
}

pub parent fn generic_sequence_measure<region r>(read context: Context<region r>, value: GenericType, empty: bool): GenericType? {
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

pub parent fn check_effect_target<region r>(read context: Context<region r>, read signature: GenericSignature,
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
    let present(ok) = context.types.store.effect_payload(function.result) else { throw unsupported_reason(arguments.span, CheckReason.UnsupportedGenericCapture) }
    let present(err) = context.types.store.effect_payload(error) else { throw unsupported_reason(arguments.span, CheckReason.UnsupportedGenericFailure) }
    let args = arguments
    if args.children.end - args.children.begin != function.parameters.len() as u32 {
        throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
    }
    var completes = true
    for position in 0usize..function.parameters.len() {
        let argument = child(parsed, args, position as u32)
        let span = node(parsed, argument).span
        let param_dt = function.parameters[position]
        let present(parameter) = concrete_generic_type_data(context.types.store, param_dt) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericArgument) }
        let scalar = if let present(value) = gt_scalar(parameter) { present(value) } else { none }
        let consuming = context.owns_value(present(ValueType.from_data(context.types.store, param_dt)))
        let actual = try check_generic_value(context, signature, parameters, mut moved, argument, false, consuming, scalar)
        if gt_is_never(actual) {
            if position + 1usize != function.parameters.len() { throw unsupported_reason(span, CheckReason.UnsupportedGenericCall) }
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

pub parent fn check_plain_target<region r>(read context: Context<region r>, read signature: GenericSignature,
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
                let GenericType.ConstArray(element, constant, mode) = callee.parameters[position] else { throw unsupported_reason(span, CheckReason.UnsupportedGenericConstArray) }
                let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false,
                    callee.takes[position])
                let GenericType.ConstArray(actual_element, actual_constant, actual_mode) = actual else { throw unsupported_reason(span, CheckReason.UnsupportedGenericConstArray) }
                if mode == 2u8 && actual_mode != 2u8 { throw unsupported_reason(node(context.source.syntax, operand).span, CheckReason.UnsupportedGenericConstArray) }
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
                    throw CheckError(CheckPhase.Type, arguments.span, "cannot infer generic const argument")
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
            let present(inferred) = concrete_product_argument(context.types.store, value) else { throw unsupported_reason(at, CheckReason.UnsupportedGenericArgument) }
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

pub parent fn check_typed_plain_target<region r>(read context: Context<region r>, read signature: GenericSignature,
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
            let present((message, _)) = context.types.store.region_product_of(parameter) else { throw unsupported_reason(at, CheckReason.UnsupportedGenericArgument) }
            try check_generic_format_argument(context, signature, parameters, mut moved, argument, message)
            continue
        }
        let present(required) = concrete_generic_type_data(context.types.store, parameter) else { throw unsupported_reason(at, CheckReason.UnsupportedGenericArgument) }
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
            } else if gt_is_text(context.types.store, actual) {} else { throw unsupported_reason(at, CheckReason.UnsupportedGenericArgument) }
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
