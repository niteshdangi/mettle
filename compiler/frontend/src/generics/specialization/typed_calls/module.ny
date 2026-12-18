import alloc.hash_map.{ Map }
import alloc.vec.{ List, with_capacity }
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, EffectPayload, OutcomeType, Pointee, PointerAccess, Scalar, SliceBacking, SliceElement }
import super.super.super.interface_solving.interfaces
import super.super.super.{ Binding, Body, CheckError, CheckPhase, CheckReason, Context, Fact, FunctionDeclaration, FunctionId, GenericArgument, GenericSignature, GenericType, MutArgument, NominalType, ProductDemand, Specialization, SpecializationArguments, SpecializedEffect, ValueType, child, name, node, owned_product_value, ref_cell_instance, source_file, unsupported_reason }
import super.super.super.types.nominal_types.{ annotation_nominal }
import super.super.super.declaration.declaration_syntax.{ enumeration, required_parameter_count }
import super.super.generic_bodies.body_helpers.{ generic_type_argument, require_call_safety }
import super.super.obligations.{ dependent_copy_product, dependent_enum_instance, dependent_product_instance, generic_obligations, has_resolved_obligations, require_all_concrete_bounds, require_concrete_bounds }
import super.super.super.checking.body_checking.expression
import super.super.super.checking.store_support.{ generic_arg_pointee, generic_arg_product, identity_to_generic_arg, scalar_to_store, store_enum_id, store_product_id, store_scalar, value_type_to_store_id }
import super.call_arguments.{ generic_call_argument }
import super.read_calls.{ regional_generic_result }
import super.substitution.{ substitute, substitute_value }
import super.tuple_results.{ specialize_tuple_result }
import super.unit_results.{ resolve_generic_unit_result, unit_owner_product }
import nylon_types.{ ProductId }
import super.super.super.{ CallbackOutput, ref_cell_payload, require_type, take_owned_place }
import super.super.super.types.nominal_types.{ read_product_type, thin_pointee }
import super.super.obligations.{ dependent_product2_instance }
import super.super.super.checking.places.{ checked_place, ungroup }
import super.super.super.checking.arguments.{ call_argument, call_argument_value, format_argument, optional_cell_argument, place_argument }
import super.super.super.checking.store_support.{ generic_arg_scalar, slice_element_to_pointee }
import super.{ DirectCallbackTarget }
import super.call_arguments.{ consuming_place, static_argument }
import super.callbacks.{ direct_callback_argument }
import super.closure_captures.{ resolve_deferred_callback_output }
import super.substitution.{ concrete_generic_type, substitute_pointer }
import super.type_helpers.{ generic_value_argument, mutable_generic_type, outcome_success_identity, readonly_generic_identity, readonly_generic_type }
import super.unit_results.{ check_generic_apply_param }


internal fn specialize_typed_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    declaration: FunctionDeclaration, read generic: GenericSignature, types: SyntaxNode?, arguments: SyntaxNode,
    reachable: bool, capturing: bool, projecting: bool, expected_value: ValueType? = none): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let decl_parsed = read source_file(context.sources, declaration.module_index).syntax
    let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
    try require_call_safety(header.unsafe_call, body.unsafe_context, node(parsed, id).span)
    if let present(prod) = header.constructor,
        header.parameters.is_empty() && generic.names.is_empty() && types.is_none() {
        if arguments.children.begin != arguments.children.end {
            throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
        }
        if capturing {
            throw CheckError(CheckPhase.Effects, node(parsed, id).span, "try/capture requires a typed throwing expression")
        }
        let product_vt = ValueType.Product(prod)
        if reachable {
            body.record(id, Fact(present(product_vt), present(Binding.Construct(prod)), none))
        }
        return present(product_vt)
    }
    let owner_slot = if let GenericType.DependentProduct(_, slot) = generic.result, types.is_none() {
        present(slot)
    } else { none }
    var type_arg_nodes = List<NodeId>()
    var region_arg_nodes = List<NodeId>()
    if let present(list) = types {
        for pos in list.children.begin..list.children.end {
            let child_id = parsed.children[pos as usize]
            if node(parsed, child_id).kind.is(NodeKind.TypeRegionArgument) {
                region_arg_nodes.push(child_id)
            } else {
                type_arg_nodes.push(child_id)
            }
        }
        if region_arg_nodes.len() > generic.regions.len() {
            throw CheckError(CheckPhase.Region, list.span, "excess explicit region arguments")
        }
        if type_arg_nodes.len() > generic.names.len() {
            // Reported at the call, which starts at its callee.
            let call = node(parsed, id).span
            let span = if call.source == list.span.source && call.begin <= list.span.begin {
                Span(call.source, call.begin, list.span.end)
            } else { list.span }
            throw CheckError(CheckPhase.Type, span, "excess explicit generic arguments")
        }
    }
    var inferred = with_capacity<GenericArgument?>(generic.names.len())
    for index in 0usize..generic.names.len() {
        if index < type_arg_nodes.len() {
            let raw = node(parsed, type_arg_nodes[index])
            if raw.kind.is(NodeKind.TypeArgument), raw.children.end - raw.children.begin == 1u32 {
                let annotation = node(parsed, child(parsed, raw, 0u32))
                if read context.source.bytes[annotation.span.begin as usize..annotation.span.end as usize] == b"_" {
                    inferred.push(none)
                    continue
                }
            }
            if let present(parameter) = generic.const_parameters.get(index) {
                let value_id = try super.super.generic_bodies.body_helpers.constant_argument(parsed, type_arg_nodes[index])
                let bits = match capture super.super.super.declaration.constants.eval_nodes.scalar_expression(context, value_id, parameter.scalar) {
                    success(bits) => bits,
                    failure(error) => {
                        // An explicit const argument of another scalar type is reported at the call.
                        if error.reason.is(super.super.super.CheckReason.ScalarMismatch) {
                            throw CheckError(CheckPhase.Type, node(parsed, id).span, "const argument does not match its declared type",
                                super.super.super.CheckReason.ScalarMismatch)
                        }
                        throw error
                    }
                }
                inferred.push(present(GenericArgument.Constant(parameter.scalar, bits)))
                continue
            }
            let annotation = try generic_type_argument(parsed, type_arg_nodes[index])
            let actual = try generic_call_argument(context, annotation)
            if generic.bounds[index].callback.is_present() {
                let is_env = if let present(pid) = generic_arg_product(context.types.store, actual) {
                    context.declarations[pid.module_index].closure_product_fns.get(pid.index).is_present()
                } else { false }
                if !is_env { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericCallbackTarget) }
            }
            // A view type argument borrowed from a non-static source cannot satisfy a Static bound.
            if generic.bounds[index].static_bound.is_present(),
                annotation.kind.is(NodeKind.TypeSources), annotation.children.end - annotation.children.begin == 2u32 {
                let source_bytes = context.source.bytes.as_slice()
                let origin = node(parsed, child(parsed, annotation, 1u32))
                if read source_bytes[origin.span.begin as usize..origin.span.end as usize] != b"static" {
                    throw CheckError(CheckPhase.Region, node(parsed, id).span, "viewed source does not outlive the required region")
                }
            }
            // An explicit argument's bound failure is reported at the call.
            match capture require_concrete_bounds(context, generic.bounds[index], actual, node(parsed, id).span) {
                success(_) => {},
                failure(error) => {
                    super.super.obligations.describe_unsatisfied_obligation(context, mut body, generic.bounds[index], actual, error)
                    throw error
                }
            }
            inferred.push(present(actual))
        } else { inferred.push(none) }
    }
    if let present(expected) = expected_value {
        try super.super.super.checking.calls.generic_inference.infer_from_expected_result(context, mut body, declaration, generic, expected, mut inferred)
    }
    let supplied = (arguments.children.end - arguments.children.begin) as usize
    let decl_parsed = read source_file(context.sources, declaration.module_index).syntax
    if supplied > generic.parameters.len() ||
        (supplied < generic.parameters.len() && supplied < required_parameter_count(decl_parsed, header.parameters)) {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    var region_backings = Map<usize, SliceBacking>()
    var completes = true
    for index in 0usize..supplied {
        let argument = child(parsed, arguments, index as u32)
        let parameter = generic.parameters[index]
        let span = node(parsed, argument).span
        let static_slot = match parameter {
            GenericType.Store(tid) => context.types.store.generic_param_slot(tid),
            GenericType.DirectCallback(slot, _) => present(slot),
            _ => none
        }
        if let present(slot) = static_slot, generic.bounds[slot].static_bound.is_present() {
            let source = node(parsed, ungroup(parsed, argument))
            if source.kind.is(NodeKind.Name),
                let present(found) = context.resolve(body, try name(context.source.bytes.as_slice(), parsed, source)),
                let present(ValueType.Closure(closure)) = found.scalar,
                let present(info) = body.expressions[closure.index as usize - body.first],
                let present(Binding.Closure(_, true, _)) = info.binding {
                throw CheckError(CheckPhase.Region, node(parsed, id).span, "viewed source does not outlive the required region")
            }
        }
        if let GenericType.ConstArray(element, slot, mode) = parameter {
            let expected = if let present(GenericArgument.Constant(_, count)) = inferred[slot], count <= usize.MAX as u128 {
                present(ValueType.Array(nylon_types.ScalarArray(element, count as usize)))
            } else { none }
            let actual = try expression(context, mut body, argument, reachable && completes, false, false, expected,
                false, false, true)
            if let present(value) = actual {
                let count = match value {
                    ValueType.Array(array) => {
                        if !array.element.is(element) {
                            throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                        }
                        array.count
                    },
                    ValueType.ByteArray(count) => {
                        if !element.is(Scalar.U8) {
                            throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                        }
                        count
                    },
                    _ => { throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type") }
                }
                let scalar = generic.const_parameters.get(slot).or_panic().scalar
                let maximum = if scalar.is_signed() { scalar.integer_mask() >> 1u32 } else { scalar.integer_mask() }
                if count as u128 > maximum {
                    throw CheckError(CheckPhase.Type, span, "inferred array length is outside the const parameter type range")
                }
                let identity = GenericArgument.Constant(scalar, count as u128)
                if let present(previous) = inferred[slot], previous.key() != identity.key() {
                    throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                }
                inferred[slot] = present(identity)
                let array = nylon_types.ScalarArray(element, count)
                // An inferred length can name an array whose views were never interned.
                if mode != 0u8 && context.types.store.find_place(Pointee.Array(array),
                    if mode == 1u8 { PointerAccess.Read } else { PointerAccess.Mut }).is_none() {
                    body.product_demand = present(ProductDemand.ArrayType(array, span))
                    throw unsupported_reason(span, CheckReason.UnsupportedGenericArrayDemand)
                }
                if mode == 1u8 {
                    let required = context.types.store.place(Pointee.Array(array), PointerAccess.Read)
                    completes = (try call_argument(context, mut body, argument, reachable && completes, required)) && completes
                } else if mode == 2u8 {
                    let required = context.types.store.place(Pointee.Array(array), PointerAccess.Mut)
                    completes = (try call_argument(context, mut body, argument, reachable && completes, required)) && completes
                } else {
                    completes = (try call_argument_value(context, mut body, argument, reachable && completes, ValueType.Array(array))) && completes
                }
            } else { completes = false }
            continue
        }
        if let GenericType.RefCellParameter(owner, slot) = parameter {
            let (source, cell) = try optional_cell_argument(context, body, argument)
            let present(payload) = ref_cell_payload(context.types.store, context.declarations, context.layouts, cell) else {
                throw CheckError(CheckPhase.Type, span, "cell payload does not match the parameter type")
            }
            if cell.module_index != owner { throw CheckError(CheckPhase.Type, span, "cell payload does not match the parameter type") }
            let identity = if let present(id) = context.types.store.find_identity_named(payload) {
                GenericArgument.Store(id.id())
            } else { throw unsupported_reason(span, CheckReason.UnsupportedGenericRefCell) }
            if let present(previous) = inferred[slot] {
                if previous.key() != identity.key() {
                    throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                }
            } else {
                try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                inferred[slot] = present(identity)
            }
            body.record(argument, Fact(none, present(Binding.OptionalCellArgument(source, cell)), none))
            continue
        }
        if let GenericType.DirectCallback(slot, bound) = parameter {
            let cb_target = try direct_callback_argument(context, mut body, argument, declaration, bound, inferred)
            let result = match cb_target {
                DirectCallbackTarget.Direct(t) | DirectCallbackTarget.ClosureEnv(_, t, _) =>
                    context.declarations[t.module_index].functions[t.index].result,
                DirectCallbackTarget.Value(_, result) => result
            }
            let res_tid = result.id()
            if context.types.store.is_ordering(result) || context.types.store.read_atomic_of(result).is_present() || context.types.store.byte_slice_pointer_of(result).is_present() ||
                context.types.store.tracked_slice_of(result).is_present() &&
                !(if let present((SliceElement.Byte, sb)) = context.types.store.tracked_slice_of(result), let SliceBacking.Anonymous | SliceBacking.Static = sb { true } else { false }) ||
                context.types.store.mutable_bytes_of(result).is_present() ||
                context.types.store.region_product_of(result).is_present() ||
                context.types.store.exclusive_byte_descriptor_of(result).is_present() {
                throw unsupported_reason(span, CheckReason.UnsupportedGenericCallbackResult)
            }
            let identity = if context.types.store.is_text_data(result) {
                GenericArgument.Store(context.types.store.find_identity_text().or_panic().id())
            } else if let present((SliceElement.Byte, sb)) = context.types.store.tracked_slice_of(result), let SliceBacking.Anonymous | SliceBacking.Static = sb {
                GenericArgument.Store(context.types.store.find_identity_slice(Pointee.Scalar(Scalar.U8)).or_panic().id())
            } else if let present(cp) = context.types.store.optional_payload_of(result) {
                let present(opt_id) = context.types.store.find_identity_optional(cp) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericCallbackResult) }
                GenericArgument.Store(opt_id.id())
            } else {
                GenericArgument.Store(res_tid)
            }
            if let CallbackOutput.Parameter(output) = bound.output {
                if let present(previous) = inferred[output], previous.key() != identity.key() {
                    throw CheckError(CheckPhase.Type, span, "callback result does not match the generic type argument")
                }
                try require_concrete_bounds(context, generic.bounds[output], identity, span)
                inferred[output] = present(identity)
            } else if let CallbackOutput.Scalar(scalar) = bound.output, !result.is_scalar(scalar) {
                throw CheckError(CheckPhase.Type, span, "callback result does not match the callable bound")
            } else if let CallbackOutput.Deferred(output_id) = bound.output {
                let expected_cb = try resolve_deferred_callback_output(context, declaration, output_id)
                if !result.is(expected_cb) {
                    throw CheckError(CheckPhase.Type, span, "callback result does not match the callable bound")
                }
            }
            match cb_target {
                DirectCallbackTarget.Direct(fn_target) => {
                    let callback = GenericArgument.DirectCallback(fn_target)
                    if let present(previous) = inferred[slot], previous.key() != callback.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred callback types")
                    }
                    inferred[slot] = present(callback)
                    body.record(argument, Fact(present(ValueType.Concrete(Scalar.Unit)), present(Binding.DirectCallbackArgument), none))
                },
                DirectCallbackTarget.ClosureEnv(env_id, _, _) => {
                    let env_tid = context.types.store.product_data(env_id).id()
                    let callback = GenericArgument.Store(env_tid)
                    if let present(previous) = inferred[slot], previous.key() != callback.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred callback types")
                    }
                    try require_concrete_bounds(context, generic.bounds[slot], callback, span)
                    inferred[slot] = present(callback)
                },
                DirectCallbackTarget.Value(callable, _) => {
                    let callback = GenericArgument.Store(callable.id())
                    if let present(previous) = inferred[slot], previous.key() != callback.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred callback types")
                    }
                    try require_concrete_bounds(context, generic.bounds[slot], callback, span)
                    inferred[slot] = present(callback)
                }
            }
            continue
        }
        if let GenericType.Store(p_tid) = parameter, let present((slot, region_slot)) = context.types.store.read_slice_generic_param_of(p_tid) {
            let expected_dt = if let present(actual_arg) = inferred[slot],
                let present(pt) = generic_arg_pointee(context.types.store, actual_arg),
                let present(se) = SliceElement.from_pointee(pt) {
                context.types.store.find_backing_view(SliceBacking.Anonymous, se)
            } else { none }
            if let present(view) = expected_dt {
                completes = (try call_argument(context, mut body, argument, reachable && completes, view, true)) && completes
                if let present(fact) = body.expressions[argument.index as usize - body.first],
                    let present(val) = fact.scalar, let present((_, b)) = val.slice() {
                    let _ = region_backings.insert(region_slot, b)
                }
            } else {
                let actual = try expression(context, mut body, argument, reachable && completes, true, false, none, false, false, true)
                if let present(value) = actual {
                    let (identity, backing) = if let present((se, b)) = value.slice() {
                        let present(pt) = slice_element_to_pointee(se) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericSlice) }
                        let present(id) = context.types.store.find_identity_named(pt) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericSlice) }
                        (GenericArgument.Store(id.id()), b)
                    } else if let ValueType.MutableBytes(b) = value {
                        (GenericArgument.Store(nylon_types.store.records.TypeId.u8()), b)
                    } else if let ValueType.Array(arr) = value {
                        (GenericArgument.Store(scalar_to_store(arr.element)), SliceBacking.Anonymous)
                    } else {
                        throw CheckError(CheckPhase.Type, span, "argument does not match the slice parameter type")
                    }
                    if let present(previous) = inferred[slot] {
                        if previous.key() != identity.key() {
                            throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                        }
                    } else {
                        try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                        inferred[slot] = present(identity)
                    }
                    let _ = region_backings.insert(region_slot, backing)
                }
                completes = completes && actual.is_present()
            }
            continue
        }
        if let GenericType.FormatMessage(product) = parameter {
            let present(view) = context.types.store.find_region_product(product, SliceBacking.Parameter(index)) else {
                throw unsupported_reason(span, CheckReason.UnsupportedGenericFormat)
            }
            if let present(value) = try format_argument(context, mut body, argument, view) {
                let ValueType.RegionProduct(found, _) = value else { throw unsupported_reason(span, CheckReason.UnsupportedGenericFormat) }
                if !product.is(found) {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the region parameter type")
                }
            } else { completes = false }
            continue
        }
        if let GenericType.MutDependentProduct(origin, slot) = parameter {
            let actual = try place_argument(context, mut body, argument, reachable && completes, false)
            if let present(value) = actual {
                let ValueType.Product(product) = value else {
                    throw CheckError(CheckPhase.Type, span, "mutable argument requires the declared generic product")
                }
                let present(application) = context.declarations[product.module_index].products[product.index].application.as_view() else {
                    throw CheckError(CheckPhase.Type, span, "mutable argument requires the declared generic product")
                }
                if !application.origin.is(origin) || application.arguments.len() != 1usize {
                    throw CheckError(CheckPhase.Type, span, "mutable argument requires the declared generic product")
                }
                let present(identity) = identity_to_generic_arg(context, application.arguments[0usize]) else {
                    throw unsupported_reason(span, CheckReason.UnsupportedGenericTypeArgument)
                }
                if let present(previous) = inferred[slot] {
                    if previous.key() != identity.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                    }
                } else {
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
            }
            if let present(identity) = inferred[slot],
                dependent_product_instance(context.declarations, origin, identity).is_none() {
                body.product_demand = present(ProductDemand.UnaryDefault(origin, identity, span))
                throw unsupported_reason(span, CheckReason.UnsupportedGenericProductDemand)
            }
            completes = completes && actual.is_present()
            continue
        }
        if let GenericType.Store(p_tid) = parameter, let present(slot) = context.types.store.mut_generic_param_slot(p_tid) {
            if let present(identity) = inferred[slot] {
                let present(view) = mutable_generic_type(context.types.store, identity, context.layouts) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericMutableArgument) }
                completes = (try call_argument(context, mut body, argument, reachable && completes, view)) && completes
            } else {
                if node(parsed, argument).kind.is(NodeKind.NamedArgument) { throw unsupported_reason(span, CheckReason.UnsupportedGenericMutableArgument) }
                let actual = try place_argument(context, mut body, argument, reachable && completes, false)
                if let present(value) = actual {
                    let product = match value {
                        ValueType.Product(p) | ValueType.ReadProduct(p) => p,
                        _ => { throw unsupported_reason(span, CheckReason.UnsupportedGenericMutableArgument) }
                    }
                    let identity = if let present(id) = context.types.store.product_id_type(product) {
                        GenericArgument.Store(id)
                    } else { throw unsupported_reason(span, CheckReason.UnsupportedGenericMutableArgument) }
                    if mutable_generic_type(context.types.store, identity, context.layouts).is_none() { throw unsupported_reason(span, CheckReason.UnsupportedGenericMutableArgument) }
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
                completes = completes && actual.is_present()
            }
            continue
        }
        if let GenericType.Store(p_tid) = parameter,
            let present((access, slot)) = context.types.store.pointer_generic_param_of(p_tid),
            (owner_slot == present(slot) || inferred[slot].is_none()) {
            if node(parsed, argument).kind.is(NodeKind.NamedArgument) { throw unsupported_reason(span, CheckReason.UnsupportedGenericPointer) }
            let actual = try expression(context, mut body, argument, reachable && completes)
            if let present(value) = actual {
                let ValueType.Store(tid) = value else {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                }
                let present(pointer) = context.types.store.thin_pointer_parts(tid) else {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                }
                if owner_slot == present(slot), let Pointee.Scalar(_) | Pointee.Enumeration(_) = pointer.pointee {
                    throw CheckError(CheckPhase.Type, span, "dependent owner inference requires a nominal product pointer")
                }
                if pointer.access as u32 != access as u32 {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                }
                if !thin_pointee(context.types.store, pointer.pointee, context.layouts) { throw unsupported_reason(span, CheckReason.UnsupportedGenericPointer) }
                let identity = if let Pointee.Store(inner) = pointer.pointee { GenericArgument.Store(inner) }
                    else if let present(id) = context.types.store.find_identity_named(pointer.pointee) { GenericArgument.Store(id.id()) }
                    else { throw unsupported_reason(span, CheckReason.UnsupportedGenericPointer) }
                if let present(previous) = inferred[slot] {
                    if previous.key() != identity.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                    }
                } else {
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
            }
            completes = completes && actual.is_present()
            continue
        }
        let direct = match parameter {
            GenericType.DependentProduct2(origin, first, slot) => {
                if inferred[slot].is_none() {
                    let actual = try expression(context, mut body, argument, reachable && completes)
                    if let present(ValueType.Product(prod)) = actual,
                        let present(app) = context.declarations[prod.module_index].products[prod.index].application.as_view(),
                        app.origin.is(origin), app.arguments.len() == 2usize {
                        if let present(identity) = identity_to_generic_arg(context, app.arguments[1usize]) {
                            inferred[slot] = present(identity)
                        }
                    }
                    completes = completes && actual.is_present()
                    continue
                }
                let present(actual) = inferred[slot] else {
                    throw CheckError(CheckPhase.Type, span, "cannot infer generic type argument")
                }
                let present(product) = dependent_product2_instance(context.types.store, context.declarations, origin, first, actual) else {
                    throw unsupported_reason(span, CheckReason.UnsupportedGenericProduct)
                }
                if !owned_product_value(context.types.store, context.declarations, context.layouts, product) &&
                    context.layouts[product.module_index][product.index].layout.is_none() {
                    throw unsupported_reason(span, CheckReason.UnsupportedGenericProduct)
                }
                present(context.types.store.product_data(product))
            },
            GenericType.DependentProduct(origin, slot) => {
                if inferred[slot].is_none() {
                    // A `read` parameter views a named place (`raw_waker_from_shared(handle)` inside a
                    // `read handle` body); evaluating the name as a value would move out of it.
                    let viewed_place = index < generic.takes.len() && !generic.takes[index] && {
                        let kind = node(parsed, ungroup(parsed, argument)).kind
                        kind.is(NodeKind.Name) || kind.is(NodeKind.Field)
                    }
                    let actual = if viewed_place {
                        try place_argument(context, mut body, argument, reachable && completes, true)
                    } else { try expression(context, mut body, argument, reachable && completes) }
                    let actual_prod: ProductId? = match actual {
                        present(ValueType.Product(prod)) | present(ValueType.ReadProduct(prod)) => present(prod),
                        present(ValueType.Store(tid)) => context.types.store.product_of(DataType.Store(tid)),
                        _ => none
                    }
                    if let present(prod) = actual_prod,
                        let present(app) = context.declarations[prod.module_index].products[prod.index].application.as_view(),
                        app.origin.is(origin), !app.arguments.is_empty() {
                        let origin_hdr = read context.declarations[origin.module_index].products[origin.index]
                        let ti = if app.arguments.len() > 1usize && origin_hdr.parameters.len() > 1usize &&
                            origin_hdr.parameters[1usize].default_type.is_none() {
                            app.arguments[app.arguments.len() - 1usize]
                        } else { app.arguments[0usize] }
                        if let present(identity) = identity_to_generic_arg(context, ti) {
                            inferred[slot] = present(identity)
                        }
                    }
                    completes = completes && actual.is_present()
                    continue
                }
                let present(actual) = inferred[slot] else {
                    throw CheckError(CheckPhase.Type, span, "cannot infer generic type argument")
                }
                let present(product) = dependent_product_instance(context.declarations, origin, actual) else {
                    body.product_demand = present(ProductDemand.UnaryDefault(origin, actual, span))
                    throw unsupported_reason(span, CheckReason.UnsupportedGenericProductDemand)
                }
                if !owned_product_value(context.types.store, context.declarations, context.layouts, product) &&
                    context.layouts[product.module_index][product.index].layout.is_none() {
                    throw unsupported_reason(span, CheckReason.UnsupportedGenericProduct)
                }
                if index < generic.takes.len() && !generic.takes[index] {
                    present(read_product_type(context.types.store, product, context.layouts[product.module_index][product.index]))
                } else {
                    present(context.types.store.product_data(product))
                }
            },
            GenericType.DependentEnumeration(origin, slot) => {
                let present(actual) = inferred[slot] else {
                    throw CheckError(CheckPhase.Type, span, "cannot infer generic type argument")
                }
                let present(enumeration) = dependent_enum_instance(context.declarations, origin, actual) else {
                    body.product_demand = present(ProductDemand.UnaryEnumDefault(origin, actual, span))
                    throw unsupported_reason(span, CheckReason.UnsupportedGenericEnumerationDemand)
                }
                present(context.types.store.enumeration_data(enumeration))
            },
            GenericType.CopyProductParameter(origin, slot) => {
                let present(actual) = inferred[slot] else {
                    throw CheckError(CheckPhase.Type, span, "cannot infer generic type argument")
                }
                present(context.types.store.product_data(try dependent_copy_product(context, mut body, origin, actual, span)))
            },
            GenericType.Store(tid) => {
                if let present((access, slot)) = context.types.store.pointer_generic_param_of(tid) {
                    let present(actual) = inferred[slot] else {
                        throw CheckError(CheckPhase.Type, span, "cannot infer generic type argument")
                    }
                    let present(concrete) = substitute_pointer(context.types.store, access, actual, context.layouts) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericPointer) }
                    present(concrete)
                } else if let present(slot) = context.types.store.generic_param_slot(tid) {
                    match inferred[slot] {
                        present(arg) => {
                            if let present(product) = generic_arg_product(context.types.store, arg) {
                                let is_copy = context.declarations[product.module_index].products[product.index].copyable &&
                                    context.layouts[product.module_index][product.index].value_eligible
                                if !is_copy && !owned_product_value(context.types.store, context.declarations, context.layouts, product) {
                                    throw unsupported_reason(span, CheckReason.UnsupportedGenericProduct)
                                }
                                present(context.types.store.product_data(product))
                            } else if let GenericArgument.Store(arg_tid) = arg,
                                let present(id) = context.types.store.enumeration_of(DataType.Store(arg_tid)) {
                                let enumeration = read context.declarations[id.module_index].enumerations[id.index]
                                if (!enumeration.copyable || !enumeration.value_eligible) &&
                                    !(!enumeration.copyable && enumeration.payload_layout.is_present()) {
                                    throw unsupported_reason(span, CheckReason.UnsupportedGenericEnumeration)
                                }
                                present(context.types.store.enumeration_data(id))
                            } else {
                                generic_value_argument(context.types.store, arg)
                            }
                        },
                        none => none
                    }
                } else if context.types.store.is_symbolic_generic_type(tid) {
                    none
                } else if context.types.store.is_text_data(DataType.Store(tid)) {
                    context.types.store.find_text_data(SliceBacking.Anonymous)
                } else if store_scalar(tid).is_present() {
                    none
                } else {
                    present(DataType.Store(tid))
                }
            },
            _ => concrete_generic_type(context.types.store, parameter)
        }
        if let present(concrete) = direct {
            completes = (try call_argument(context, mut body, argument, reachable && completes, concrete)) && completes
            continue
        }
        if let GenericType.Outcome(slot, err) = parameter {
            let expected = if let present(identity) = inferred[slot] {
                let present(value) = generic_value_argument(context.types.store, identity) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericOutcome) }
                let present(ok) = context.types.store.effect_payload(value) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericOutcome) }
                present(ValueType.Outcome(OutcomeType(ok, err)))
            } else { none }
            let actual = try expression(context, mut body, argument, reachable && completes, false, false, expected)
            if let present(value) = actual {
                let ValueType.Outcome(outcome) = value else {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                }
                if !context.types.store.effect_value_type(outcome.err).is(context.types.store.effect_value_type(err)) {
                    throw CheckError(CheckPhase.Type, span, "Outcome failure does not match the parameter type")
                }
                let identity = try outcome_success_identity(context.types.store, outcome.ok, span)
                if let present(previous) = inferred[slot] {
                    if previous.key() != identity.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                    }
                } else {
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
            }
            completes = completes && actual.is_present()
            continue
        }
        if let GenericType.Store(p_tid) = parameter, let present(slot) = context.types.store.read_generic_param_slot(p_tid) {
            let expected = if let present(ty) = inferred[slot] {
                let present(view) = readonly_generic_type(context.types.store, ty, context.layouts) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericReadonlyArgument) }
                if let present((scalar, access)) = context.types.store.scalar_place(view), let PointerAccess.Read = access { present(ValueType.Concrete(scalar)) } else { none }
            } else { none }
            let actual = try place_argument(context, mut body, argument, reachable && completes, true, true, expected)
            if let present(value) = actual {
                let present(identity) = readonly_generic_identity(context.types.store, mut body, value) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericReadonlyArgument) }
                if readonly_generic_type(context.types.store, identity, context.layouts).is_none() { throw unsupported_reason(span, CheckReason.UnsupportedGenericReadonlyArgument) }
                if let present(previous) = inferred[slot] {
                    if previous.key() != identity.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                    }
                } else {
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
                if let present(scalar) = generic_arg_scalar(identity) {
                    try require_type(context.types.store, mut body, actual, ValueType.Concrete(scalar), span)
                }
            }
            completes = completes && actual.is_present()
            continue
        }
        if let GenericType.Store(p_tid) = parameter, let present(slot) = context.types.store.generic_param_slot(p_tid) {
            let actual = try expression(context, mut body, argument, reachable && completes)
            if let present(value) = actual {
                let present(tid) = value_type_to_store_id(context.types.store, body.integers, value) else {
                    throw unsupported_reason(span, CheckReason.UnsupportedGenericTypeArgument)
                }
                let identity = GenericArgument.Store(tid)
                if let present(previous) = inferred[slot] {
                    if previous.key() != identity.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                    }
                } else {
                    if generic.bounds[slot].static_bound.is_present() && !static_argument(context, identity) {
                        throw CheckError(CheckPhase.Region, node(parsed, id).span, "viewed source does not outlive the required region")
                    }
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
                if let present(scalar) = generic_arg_scalar(identity) {
                    try require_type(context.types.store, mut body, actual, ValueType.Concrete(scalar), span)
                }
                if generic.takes[index] && context.owns_value(actual) && consuming_place(parsed, body, argument) {
                    if let present(fact) = body.expressions[argument.index as usize - body.first] {
                        let already_taken = match fact.binding {
                            present(Binding.TakeOwned(_, _)) | present(Binding.TakeProductField(_, _, _, _)) => true,
                            _ => false
                        }
                        if !already_taken {
                            let _ = try take_owned_place(context, mut body, argument, argument, reachable && completes, true)
                        }
                    }
                }
            }
            completes = completes && actual.is_present()
            continue
        }
        if let GenericType.Store(p_tid) = parameter, p_tid.same(nylon_types.store.records.TypeId.unit()),
            let present(ok) = try check_generic_apply_param(context, mut body, declaration, generic, index, argument, reachable && completes, span, mut inferred) {
            completes = completes && ok
            continue
        }
        let expected = match parameter {
            GenericType.Store(tid) => {
                let present(sc) = store_scalar(tid) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericParameter) }
                sc
            },
            _ => { throw unsupported_reason(span, CheckReason.UnsupportedGenericParameter) }
        }
        let actual = try expression(context, mut body, argument, reachable && completes)
        if let present(value) = actual {
            if !body.integers.unify(value, ValueType.Concrete(expected)) {
                throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
            }
            if generic.takes[index] && consuming_place(parsed, body, argument) {
                if let present(place) = try checked_place(context, mut body, argument),
                    let Binding.Local(slot) = place.target.binding {
                    let _ = body.taken_places.insert((false, slot))
                }
            }
        }
        completes = completes && actual.is_present()
    }
    var actual_types = with_capacity<GenericArgument>(inferred.len())
    var any_missing = false
    for i in 0usize..inferred.len() {
        if inferred[i].is_none() { any_missing = true; break }
    }
    if any_missing, let present(ValueType.Product(exp)) = expected_value,
        let present(exp_app) = context.declarations[exp.module_index].products[exp.index].application.as_view() {
        let decl_src = source_file(context.sources, declaration.module_index)
        let decl_parsed = read decl_src.syntax
        let decl_bytes = decl_src.bytes.as_slice()
        let res_node = node(decl_parsed, header.result)
        if res_node.kind.is(NodeKind.TypeApply) {
            let head = node(decl_parsed, child(decl_parsed, res_node, 0u32))
            let decl_mounts = read context.package_mounts[context.sources[declaration.module_index].package_index]
            if let success(present(NominalType.Product(origin))) = capture annotation_nominal(context.sources, context.declarations,
                decl_mounts, context.libraries, declaration.module_index, head), origin.is(exp_app.origin) {
                let res_args = node(decl_parsed, child(decl_parsed, res_node, 1u32))
                var arg_idx = 0usize
                for pos in res_args.children.begin..res_args.children.end {
                    let raw = node(decl_parsed, decl_parsed.children[pos as usize])
                    if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                    if arg_idx < exp_app.arguments.len(),
                        let success(arg_ann) = capture generic_type_argument(decl_parsed, decl_parsed.children[pos as usize]),
                        arg_ann.kind.is(NodeKind.TypeName) && arg_ann.children.end - arg_ann.children.begin == 1u32,
                        let success(sp) = take capture name(decl_bytes, decl_parsed, node(decl_parsed, child(decl_parsed, arg_ann, 0u32))) {
                        for ni in 0usize..generic.names.len() {
                            if generic.names[ni].as_slice() == sp.as_slice() && inferred[ni].is_none() {
                                if let present(ga) = identity_to_generic_arg(context, exp_app.arguments[arg_idx]) {
                                    inferred[ni] = present(ga)
                                }
                                break
                            }
                        }
                    }
                    arg_idx += 1usize
                }
            }
        }
    }
    var assoc_progress = true
    while assoc_progress {
        assoc_progress = false
        for slot in 0usize..inferred.len() {
            let present(actual) = inferred[slot] else { continue }
            if slot >= generic.bounds.len() || !has_resolved_obligations(generic.bounds[slot]) { continue }
            let target_opt: interfaces.Target? = if let GenericArgument.Store(tid) = actual {
                if let present(product) = store_product_id(context, tid) { present(interfaces.Target.Product(product)) }
                else if let present(en) = store_enum_id(context, tid) { present(interfaces.Target.Enumeration(en)) }
                else if let present(sc) = store_scalar(tid) { present(interfaces.Target.Scalar(sc)) }
                else { none }
            } else { none }
            let present(target) = target_opt else { continue }
            for obligation in generic_obligations(generic.bounds[slot]) {
                if !obligation.positional.is_empty() {
                    if let interfaces.Target.Product(target_prod) = target {
                        if let present(app) = context.declarations[target_prod.module_index].products[target_prod.index].application.as_view() {
                            for pi in 0usize..obligation.positional.len() {
                                let target_slot = obligation.positional[pi]
                                if target_slot < inferred.len() && inferred[target_slot].is_none() && pi < app.arguments.len() {
                                    if let present(ga) = identity_to_generic_arg(context, app.arguments[pi]) {
                                        inferred[target_slot] = present(ga)
                                        assoc_progress = true
                                    }
                                }
                            }
                        }
                    }
                }
                if obligation.param_equalities.is_empty() { continue }
                let table = read context.declarations[obligation.contract.module_index].interfaces
                let success(instance) = capture table.erasure_instance(obligation.contract.index, target, arguments.span) else { continue }
                let assoc_len = table.associated_count(obligation.contract.index)
                for eq_entry in obligation.param_equalities {
                    let assoc_idx = eq_entry.key
                    let target_slot = eq_entry.value
                    if target_slot >= inferred.len() || inferred[target_slot].is_present() { continue }
                    if assoc_idx >= assoc_len || table.deferred_associated_type(instance, assoc_idx).is_present() ||
                        table.deferred_associated_default(instance, assoc_idx).is_present() { continue }
                    let pt = table.associated_type(instance, assoc_idx)
                    let resolved_ga: GenericArgument? = match pt {
                        Pointee.Scalar(sc) => present(GenericArgument.Store(scalar_to_store(sc))),
                        Pointee.Product(p) => present(GenericArgument.Store(context.types.store.product_data(p).id())),
                        Pointee.Enumeration(e) => present(GenericArgument.Store(context.types.store.enumeration_data(e).id())),
                        Pointee.Store(tid) => present(GenericArgument.Store(tid)),
                        _ => if let present(ti) = context.types.store.find_identity_named(pt) { identity_to_generic_arg(context, ti) } else { none }
                    }
                    if let present(ga) = resolved_ga {
                        inferred[target_slot] = present(ga)
                        assoc_progress = true
                    }
                }
            }
        }
    }
    if let present(expected) = expected_value {
        if let GenericType.Store(rtid) = generic.result {
            if let present(rslot) = context.types.store.generic_param_slot(rtid) {
                if rslot < inferred.len() && inferred[rslot].is_none() {
                    if let present(stid) = value_type_to_store_id(context.types.store, body.integers, expected) {
                        inferred[rslot] = present(GenericArgument.Store(stid))
                    }
                }
            }
        }
    }
    for i in 0usize..inferred.len() {
        let argument = inferred[i]
        if let present(actual) = argument {
            actual_types.push(actual)
        } else if let present(parameter) = generic.const_parameters.get(i), let present(initializer) = parameter.default_value {
            let owner = declaration.module_index
            let definition = Context(source_file(context.sources, owner), context.sources, FunctionId(owner, declaration.index), context.declarations,
                context.layouts, context.constants, read context.package_mounts[context.sources[owner].package_index],
                context.package_mounts, context.libraries, actual_types.as_slice(), context.tuples, context.types)
            let bits = try super.super.super.declaration.constants.eval_nodes.scalar_expression(definition, initializer, parameter.scalar)
            actual_types.push(GenericArgument.Constant(parameter.scalar, bits))
        } else {
            let message = if generic.const_parameters.contains_key(i) { "cannot infer generic const argument" }
                else { "cannot infer generic type argument" }
            throw CheckError(CheckPhase.Type, arguments.span, message)
        }
    }
    try super.super.obligations.check_thread_bounds(context, generic, actual_types, node(parsed, id).span)
    try super.super.obligations.check_composite_where_obligations(context, mut body, declaration, generic, actual_types, node(parsed, id).span)
    try require_all_concrete_bounds(context, generic, actual_types, arguments.span)
    var result_source: usize? = none
    let (result_data, computed_value): (DataType?, ValueType) = if let GenericType.ReadRefCell(slot, source) = generic.result {
        let returning_read = if let present(ValueType.ReadProduct(_)) = expected_value { true } else { false }
        if !projecting && !returning_read { throw unsupported_reason(node(parsed, id).span, CheckReason.UnsupportedGenericRefCell) }
        let GenericType.RefCellParameter(owner, _) = generic.parameters[source] else { throw unsupported_reason(arguments.span, CheckReason.UnsupportedGenericRefCell) }
        let present(cell) = ref_cell_instance(context.types.store, context.declarations, owner, actual_types[slot]) else { throw unsupported_reason(arguments.span, CheckReason.UnsupportedGenericRefCell) }
        result_source = present(source)
        let dt = context.types.store.place(Pointee.Product(cell), PointerAccess.Read)
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else if let GenericType.DependentProduct(origin, slot) = generic.result {
        let present(product) = dependent_product_instance(context.declarations, origin, actual_types[slot]) else {
            body.product_demand = present(ProductDemand.UnaryDefault(origin, actual_types[slot], arguments.span))
            throw unsupported_reason(arguments.span, CheckReason.UnsupportedGenericProductDemand)
        }
        if !owned_product_value(context.types.store, context.declarations, context.layouts, product) &&
            context.layouts[product.module_index][product.index].layout.is_none() { throw unsupported_reason(arguments.span, CheckReason.UnsupportedGenericProduct) }
        let dt = context.types.store.product_data(product)
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else if let GenericType.CopyProductParameter(origin, slot) = generic.result {
        let dt = context.types.store.product_data(try dependent_copy_product(context, mut body, origin, actual_types[slot], arguments.span))
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else if let GenericType.DependentEnumeration(origin, slot) = generic.result {
        let present(enumeration) = dependent_enum_instance(context.declarations, origin, actual_types[slot]) else {
            body.product_demand = present(ProductDemand.UnaryEnumDefault(origin, actual_types[slot], arguments.span))
            throw unsupported_reason(arguments.span, CheckReason.UnsupportedGenericEnumerationDemand)
        }
        let dt = context.types.store.enumeration_data(enumeration)
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else if let GenericType.Store(res_tid) = generic.result, let present((slot, region_slot)) = context.types.store.read_slice_generic_param_of(res_tid) {
        let present(pt) = generic_arg_pointee(context.types.store, actual_types[slot]) else { throw unsupported_reason(arguments.span, CheckReason.UnsupportedGenericSlice) }
        let present(se) = SliceElement.from_pointee(pt) else { throw unsupported_reason(arguments.span, CheckReason.UnsupportedGenericSlice) }
        let backing = if let present(b) = region_backings.get(region_slot) { *b } else { SliceBacking.Anonymous }
        (context.types.store.find_backing_view(backing, se), ValueType.TrackedSlice(se, backing))
    } else if let GenericType.TupleResult(id) = generic.result {
        let dt = try specialize_tuple_result(context, mut body, declaration.module_index, generic, id, actual_types.as_slice())
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else if let GenericType.Store(res_tid) = generic.result, res_tid.same(nylon_types.store.records.TypeId.unit()) {
        try resolve_generic_unit_result(context, mut body, declaration, generic, actual_types.as_slice(), expected_value, arguments.span)
    } else if let GenericType.DeferredResult(result_id) = generic.result,
        unit_owner_product(context, declaration.module_index, node(decl_parsed, result_id)).is_present() {
        try resolve_generic_unit_result(context, mut body, declaration, generic, actual_types.as_slice(), expected_value, arguments.span)
    } else if let present(substituted) = substitute(context.types.store, generic.result, actual_types.as_slice(), context.layouts) {
        let dt = if let present(product) = context.types.store.product_of(substituted),
            context.layouts[product.module_index][product.index].region_field.is_present(),
            !generic.parameters.is_empty(),
            (if let GenericType.Store(p0) = generic.parameters[0usize] { context.types.store.mut_generic_param_slot(p0).is_present() } else { false }) {
            context.types.store.find_region_product(product, SliceBacking.Parameter(0usize))
        } else {
            present(substituted)
        }
        let vt = if let present(dt_val) = dt,
            let present((rp, SliceBacking.Parameter(src_param))) = context.types.store.region_product_of(dt_val),
            src_param < (arguments.children.end - arguments.children.begin) as usize {
            let src_arg = child(parsed, arguments, src_param as u32)
            let caller_backing = if let present(found_mut) = body.mutable_arguments.get(src_arg.index),
                let MutArgument.Parameter(caller_param) = *found_mut {
                SliceBacking.Parameter(caller_param)
            } else {
                SliceBacking.Anonymous
            }
            ValueType.RegionProduct(rp, caller_backing)
        } else if dt.is_none(), let present(product) = context.types.store.product_of(substituted),
            0usize < (arguments.children.end - arguments.children.begin) as usize {
            let src_arg = child(parsed, arguments, 0u32)
            let caller_backing = if let present(found_mut) = body.mutable_arguments.get(src_arg.index),
                let MutArgument.Parameter(caller_param) = *found_mut {
                SliceBacking.Parameter(caller_param)
            } else {
                SliceBacking.Anonymous
            }
            ValueType.RegionProduct(product, caller_backing)
        } else {
            let copied = dt
            ValueType.from_result(context.types.store, copied.or_panic())
        }
        (dt, vt)
    } else if let present(sub_vt) = substitute_value(context.types.store, generic.result, actual_types.as_slice(), context.layouts) {
        (none, sub_vt)
    } else {
        throw unsupported_reason(arguments.span, CheckReason.UnsupportedGenericResult)
    }
    // A region-product result views its by-value region-product argument.
    let regional_value = if header.method_receiver.is_none(), let present(dt) = result_data {
        try regional_generic_result(context, body, generic, arguments, dt, arguments.span)
    } else { none }
    let result_value = if let present(regional) = regional_value { regional } else { computed_value }
    let span = node(parsed, id).span
    let result_never = if let present(dt) = result_data { dt.is_scalar(Scalar.Never) } else { false }
    let result_eff_ok = if let present(dt) = result_data { context.types.store.is_effect_success(dt) }
        else { if let ValueType.Optional(_) = result_value { true } else { false } }
    let (error, effect, value) = if let present(abstract) = generic.error {
        let error = if let GenericType.DependentProduct(origin, slot) = abstract {
            let present(err_prod) = dependent_product_instance(context.declarations, origin, actual_types[slot]) else {
                body.product_demand = present(ProductDemand.UnaryDefault(origin, actual_types[slot], span))
                throw unsupported_reason(span, CheckReason.UnsupportedGenericProductDemand)
            }
            if !owned_product_value(context.types.store, context.declarations, context.layouts, err_prod) &&
                context.layouts[err_prod.module_index][err_prod.index].layout.is_none() {
                throw unsupported_reason(span, CheckReason.UnsupportedGenericProduct)
            }
            context.types.store.product_data(err_prod)
        } else if let GenericType.Store(err_tid) = abstract, err_tid.same(nylon_types.store.records.TypeId.unit()),
            let present(err_node) = header.error {
            // A nested generic throws type (`E<P<T>>`) was deferred as Unit; resolve it per call.
            let (err_data, _) = try resolve_generic_unit_result(context, mut body, declaration, generic,
                actual_types.as_slice(), none, span, present(err_node))
            let present(resolved) = err_data else { throw unsupported_reason(span, CheckReason.UnsupportedGenericError) }
            resolved
        } else {
            let present(resolved) = substitute(context.types.store, abstract, actual_types.as_slice(), context.layouts) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericError) }
            resolved
        }
        if context.types.store.effect_payload(error).is_none() || !result_eff_ok {
            throw unsupported_reason(span, CheckReason.UnsupportedGenericEffect)
        }
        if capturing {
            let ok = if let present(dt) = result_data, let present(p) = context.types.store.effect_payload(dt) { p }
                else if let ValueType.Optional(cp) = result_value { EffectPayload.Optional(cp) }
                else if result_never { EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.Never)) }
                else { throw unsupported_reason(span, CheckReason.UnsupportedGenericEffect) }
            let err = if let present(p) = context.types.store.effect_payload(error) { p }
                else { throw unsupported_reason(span, CheckReason.UnsupportedGenericEffect) }
            let outcome = OutcomeType(ok, err)
            (present(error), SpecializedEffect.Capture(outcome), ValueType.Outcome(outcome))
        } else {
            if !body.propagating { throw CheckError(CheckPhase.Effects, span, "throwing call requires try or capture") }
            try body.add_effect(error, span)
            (present(error), SpecializedEffect.Propagate(error), result_value)
        }
    } else {
        (none, SpecializedEffect.Plain, result_value)
    }
    body.specializations.push(Specialization(id, declaration,
        SpecializationArguments.Explicit(take actual_types, result_data, error, result_source, present(result_value)), effect))
    if completes && (!result_never || capturing) { present(value) } else { none }
}
