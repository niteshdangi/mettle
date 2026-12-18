import alloc.vec.{ List, with_capacity }
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, EffectPayload, OutcomeType, Pointee, PointerAccess, Scalar, SliceBacking, SliceElement, TypeIdentity }
import super.super.super.{ Binding, Body, CheckError, CheckPhase, CheckReason, Context, FunctionDeclaration, GenericArgument, GenericSignature, GenericType, NominalType, ProductDemand, Specialization, SpecializationArguments, SpecializedEffect, ValueType }
import super.super.super.{ call_argument, checked_fact, child, dependent_product_instance, expression, generic_type_argument, node, require_call_safety, require_type, source_file, specialize_typed_call, substitute, unsupported_reason, value_field_type }
import super.super.super.types.nominal_types.{ annotation_nominal }
import super.super.super.declaration.declaration_syntax.{ generic_parameter, required_parameter_count }
import super.super.super.generics.obligations.{ dependent_copy_product, dependent_enum_instance, require_concrete_bounds }
import super.super.arguments.{ call_argument_value, place_argument }
import super.super.super.generics.specialization.unit_results.{ check_generic_apply_param, resolve_generic_unit_result }
import super.super.super.generics.specialization.substitution.{ substitute_value }
import super.super.store_support.{ copy_payload_to_store_id, generic_arg_pointee, generic_arg_scalar, identity_to_generic_arg, identity_to_value_type, slice_element_to_pointee, store_deref_info, store_enum_id, store_generic_arg, store_index_info, store_product_id, store_scalar, store_tuple_components, store_unify, store_unwrap_view, store_value_type, value_type_to_store_id }
import super.super.super.interface_solving.interfaces
import super.call_backing.{ borrows_local }

pub parent fn generic_arg_from_value<region r>(read context: Context<region r>, mut body: Body, value: ValueType): GenericArgument? {
    if let ValueType.Integer(_) = value, body.integers.known(value).is_none() { return none }
    if let present(tid) = value_type_to_store_id(context.types.store, body.integers, value) {
        present(GenericArgument.Store(tid))
    } else { none }
}

fn value_from_generic_arg<region r>(read context: Context<region r>, arg: GenericArgument): ValueType? {
    let GenericArgument.Store(id) = arg else { return none }
    if context.types.store.identity_is_text(TypeIdentity.Store(id)) {
        return present(ValueType.Text(SliceBacking.Anonymous))
    }
    identity_to_value_type(context, TypeIdentity.Store(id))
}

internal fn infer_from_expected_result<region r>(read context: Context<region r>, mut body: Body,
    declaration: FunctionDeclaration, read signature: GenericSignature, expected: ValueType,
    mut hints: List<GenericArgument?>): Unit throws CheckError {
    match signature.result {
        GenericType.ConstArray(element, slot, _) => {
            let arr_count: usize? = match expected {
                ValueType.Array(array) => if array.element.is(element) { present(array.count) } else { none },
                ValueType.Store(tid) => if let present((elem_tid, len)) = context.types.store.array_parts(tid),
                    let present(el_sc) = store_scalar(elem_tid), el_sc.is(element) { present(len as usize) } else { none },
                _ => none
            }
            if hints[slot].is_none(), let present(count) = arr_count {
                let scalar = signature.const_parameters.get(slot).or_panic().scalar
                let maximum = if scalar.is_signed() { scalar.integer_mask() >> 1u32 } else { scalar.integer_mask() }
                if count as u128 > maximum {
                    let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
                    throw CheckError(CheckPhase.Type, node(source_file(context.sources, declaration.module_index).syntax, header.result).span,
                        "inferred array length is outside the const parameter type range")
                }
                hints[slot] = present(GenericArgument.Constant(scalar, count as u128))
            }
        },
        GenericType.Store(tid) => {
            if let present(slot) = context.types.store.generic_param_slot(tid) {
                if hints[slot].is_none(), let present(arg) = generic_arg_from_value(context, mut body, expected) {
                    hints[slot] = present(arg)
                }
            } else if let present(slot) = context.types.store.read_generic_param_slot(tid) {
                if hints[slot].is_none(), let present(arg) = generic_arg_from_value(context, mut body, expected) {
                    hints[slot] = present(arg)
                }
            } else if let present(slot) = context.types.store.mut_generic_param_slot(tid) {
                if hints[slot].is_none(), let present(arg) = generic_arg_from_value(context, mut body, expected) {
                    hints[slot] = present(arg)
                }
            } else if let present((access, slot)) = context.types.store.pointer_generic_param_of(tid) {
                if hints[slot].is_none() {
                    if let ValueType.Store(etid) = expected,
                        let present((pt_tid, true, mutable)) = store_deref_info(context, etid) {
                        let pt_acc = if mutable { PointerAccess.Mut } else { PointerAccess.Read }
                        if pt_acc as u32 == access as u32 {
                            hints[slot] = present(store_generic_arg(context, pt_tid))
                        }
                    }
                }
            } else if let present(slot) = context.types.store.optional_generic_param_slot(tid) {
                if hints[slot].is_none() {
                    let payload = match expected {
                        ValueType.Optional(cp) => copy_payload_to_store_id(context.types.store, cp),
                        ValueType.Store(etid) => context.types.store.optional_payload(etid),
                        _ => none
                    }
                    if let present(ptid) = payload {
                        hints[slot] = present(store_generic_arg(context, ptid))
                    }
                }
            } else if tid.same(nylon_types.store.records.TypeId.unit()) {
                // A multi-argument product result (`SortedMap<K, V, A>`) is kept as Unit in the signature.
                try infer_from_result_annotation(context, mut body, declaration, signature, expected, mut hints)
            }
        },
        GenericType.Outcome(slot, _) => {
            if hints[slot].is_none() {
                if let ValueType.Outcome(out) = expected {
                    let ok_arg = match out.ok {
                        EffectPayload.Value(inner) =>
                            if let present(tid) = copy_payload_to_store_id(context.types.store, inner) {
                                present(GenericArgument.Store(tid))
                            } else { none },
                        EffectPayload.Optional(inner) =>
                            if let present(dt) = context.types.store.find_optional_data(inner) {
                                present(GenericArgument.Store(dt.id()))
                            } else { none },
                        _ => none
                    }
                    if let present(arg) = ok_arg { hints[slot] = present(arg) }
                } else if let ValueType.Store(tid) = expected,
                    let present((ok_tid, _)) = context.types.store.outcome_parts(tid) {
                    hints[slot] = present(store_generic_arg(context, ok_tid))
                }
            }
        },
        GenericType.DependentProduct(origin, slot) | GenericType.CopyProductParameter(origin, slot) => {
            let exp_prod = match expected {
                ValueType.Product(exp) => present(exp),
                ValueType.Store(tid) => store_product_id(context, tid),
                _ => none
            }
            if hints[slot].is_none(), let present(exp) = exp_prod,
                let present(app) = context.declarations[exp.module_index].products[exp.index].application.as_view(),
                app.origin.is(origin), !app.arguments.is_empty(),
                let present(arg) = identity_to_generic_arg(context, app.arguments[0usize]) {
                hints[slot] = present(arg)
            }
        },
        GenericType.DependentEnumeration(origin, slot) => {
            let exp_enum = match expected {
                ValueType.Enumeration(exp) => present(exp),
                ValueType.Store(tid) => store_enum_id(context, tid),
                _ => none
            }
            if hints[slot].is_none(), let present(exp) = exp_enum,
                let present(app) = context.declarations[exp.module_index].enumerations[exp.index].application.as_view(),
                app.origin.is(origin), !app.arguments.is_empty(),
                let present(arg) = identity_to_generic_arg(context, app.arguments[0usize]) {
                hints[slot] = present(arg)
            }
        },
        GenericType.TupleResult(res_id) => {
            let decl_src = source_file(context.sources, declaration.module_index)
            let decl_parsed = read decl_src.syntax
            let decl_bytes = decl_src.bytes.as_slice()
            let res_tuple = node(decl_parsed, res_id)
            if let ValueType.Product(exp) = expected {
                let fields = read context.layouts[exp.module_index][exp.index].fields
                if (res_tuple.children.end - res_tuple.children.begin) as usize == fields.len() {
                    for fi in 0usize..fields.len() {
                        let comp = node(decl_parsed, child(decl_parsed, res_tuple, fi as u32))
                        if let present(slot) = try generic_parameter(decl_bytes, decl_parsed, comp, signature.names),
                            hints[slot].is_none(),
                            let success(fvt) = capture value_field_type(context.types.store, fields[fi].field_type, comp.span),
                            let present(arg) = generic_arg_from_value(context, mut body, fvt) {
                            hints[slot] = present(arg)
                        }
                    }
                }
            } else if let ValueType.Store(tid) = expected,
                let present(comps) = take store_tuple_components(context, tid) {
                if (res_tuple.children.end - res_tuple.children.begin) as usize == comps.len() {
                    for fi in 0usize..comps.len() {
                        let comp = node(decl_parsed, child(decl_parsed, res_tuple, fi as u32))
                        if let present(slot) = try generic_parameter(decl_bytes, decl_parsed, comp, signature.names),
                            hints[slot].is_none() {
                            hints[slot] = present(store_generic_arg(context, comps[fi]))
                        }
                    }
                }
            }
        },
        _ => { try infer_from_result_annotation(context, mut body, declaration, signature, expected, mut hints) }
    }
}

// Infers generic arguments from the declared result annotation (`Map<K, V>`, `T?`, `*T`) against the
// expected value, for results the signature could not keep as a dependent type.
fn infer_from_result_annotation<region r>(read context: Context<region r>, mut body: Body,
    declaration: FunctionDeclaration, read signature: GenericSignature, expected: ValueType,
    mut hints: List<GenericArgument?>): Unit throws CheckError {
    let decl_src = source_file(context.sources, declaration.module_index)
    let decl_parsed = read decl_src.syntax
    let decl_bytes = decl_src.bytes.as_slice()
    let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
    let res_node = node(decl_parsed, header.result)
    let exp_prod = match expected {
        ValueType.Product(exp) => present(exp),
        ValueType.Store(tid) => store_product_id(context, tid),
        _ => none
    }
    if res_node.kind.is(NodeKind.TypeApply), let present(exp) = exp_prod,
        let present(app) = context.declarations[exp.module_index].products[exp.index].application.as_view(),
        let present(NominalType.Product(origin)) = try super.super.super.types.nominal_types.annotation_nominal(
            context.sources, context.declarations,
            read context.package_mounts[context.sources[declaration.module_index].package_index], context.libraries,
            declaration.module_index, node(decl_parsed, child(decl_parsed, res_node, 0u32))),
        app.origin.is(origin) {
        let res_args = node(decl_parsed, child(decl_parsed, res_node, 1u32))
        var ai = 0usize
        for pos in res_args.children.begin..res_args.children.end {
            let raw = node(decl_parsed, decl_parsed.children[pos as usize])
            if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
            if ai >= app.arguments.len() { break }
            if let success(arg_ann) = capture generic_type_argument(decl_parsed, decl_parsed.children[pos as usize]),
                let present(slot) = try generic_parameter(decl_bytes, decl_parsed, arg_ann, signature.names),
                hints[slot].is_none(),
                let present(ga) = identity_to_generic_arg(context, app.arguments[ai]) {
                hints[slot] = present(ga)
            }
            ai += 1usize
        }
    } else if res_node.kind.is(NodeKind.TypeOptional) {
        let inner = node(decl_parsed, child(decl_parsed, res_node, 0u32))
        if let present(slot) = try generic_parameter(decl_bytes, decl_parsed, inner, signature.names),
            hints[slot].is_none() {
            if let ValueType.Optional(cp) = expected,
                let present(ga) = generic_arg_from_value(context, mut body, ValueType.from_data(context.types.store, context.types.store.copy_value_type(cp))) {
                hints[slot] = present(ga)
            } else if let ValueType.Store(tid) = expected,
                let present(pay_tid) = context.types.store.optional_payload(tid) {
                hints[slot] = present(store_generic_arg(context, pay_tid))
            }
        }
    } else if res_node.kind.is(NodeKind.TypePointer) {
        let inner = node(decl_parsed, child(decl_parsed, res_node, 0u32))
        if let present(slot) = try generic_parameter(decl_bytes, decl_parsed, inner, signature.names),
            hints[slot].is_none() {
            if let ValueType.Store(tid) = expected,
                let present((pt_tid, _)) = context.types.store.pointee_of(tid) {
                hints[slot] = present(store_generic_arg(context, pt_tid))
            }
        }
    }
}

fn should_delegate_to_specialize<region r>(read context: Context<region r>, read signature: GenericSignature,
    expected_value: ValueType?, declaration: FunctionDeclaration): bool {
    if !signature.const_parameters.is_empty() || !signature.regions.is_empty() { return true }
    // A multi-argument product result (`Map<K, V>`, `List<T, A>`) is kept as Unit in the signature;
    // only specialize_typed_call resolves or materializes the applied product result.
    if let GenericType.Store(tid) = signature.result, tid.same(nylon_types.store.records.TypeId.unit()) {
        let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
        if node(source_file(context.sources, declaration.module_index).syntax, header.result).kind.is(NodeKind.TypeApply) {
            return true
        }
    }
    for pi in 0usize..signature.parameters.len() {
        match signature.parameters[pi] {
            GenericType.RefCellParameter(_, _) | GenericType.DirectCallback(_, _) => { return true },
            GenericType.FormatMessage(_) | GenericType.MutDependentProduct(_, _) => { return true },
            GenericType.DependentProduct(_, _) => { if pi < signature.takes.len() && !signature.takes[pi] { return true } },
            _ => {}
        }
    }
    if let GenericType.ReadRefCell(_, _) = signature.result { return true }
    // A region product built from a leading `mut` parameter borrows from it; only
    // specialize_typed_call gives the instance and the call that region.
    if let GenericType.Store(tid) = signature.result,
        let present(p) = store_product_id(context, tid),
        context.layouts[p.module_index][p.index].region_field.is_present(),
        !signature.parameters.is_empty(),
        (if let GenericType.Store(p0) = signature.parameters[0usize] { context.types.store.mut_generic_param_slot(p0).is_present() } else { false }) {
        return true
    }
    false
}

pub parent fn infer_generic_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    declaration: FunctionDeclaration, read signature: GenericSignature, arguments: SyntaxNode,
    reachable: bool, capturing: bool, projecting: bool, expected_value: ValueType?): ValueType? throws CheckError {
    if should_delegate_to_specialize(context, signature, expected_value, declaration) {
        return try specialize_typed_call(context, mut body, id, declaration, signature, none,
            arguments, reachable, capturing, projecting, expected_value)
    }
    let parsed = read context.source.syntax
    if !signature.regions.is_empty() {
        throw CheckError(CheckPhase.Feature, node(parsed, id).span, "native regional generic specialization is not supported yet")
    }
    let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
    try require_call_safety(header.unsafe_call, body.unsafe_context, node(parsed, id).span)
    let supplied = (arguments.children.end - arguments.children.begin) as usize
    let decl_parsed = read source_file(context.sources, declaration.module_index).syntax
    if supplied > signature.parameters.len() ||
        (supplied < signature.parameters.len() && supplied < required_parameter_count(decl_parsed, header.parameters)) {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    var inferred = with_capacity<GenericArgument?>(signature.names.len())
    var hints = with_capacity<GenericArgument?>(signature.names.len())
    for _ in 0usize..signature.names.len() {
        inferred.push(none)
        hints.push(none)
    }
    if let present(exp) = expected_value {
        try infer_from_expected_result(context, mut body, declaration, signature, exp, mut hints)
    }
    var deferred_ints = List<(NodeId, ValueType, usize)>()
    var completes = true
    for index in 0usize..supplied {
        let argument = child(parsed, arguments, index as u32)
        let parameter = signature.parameters[index]
        let span = node(parsed, argument).span
        match parameter {
            GenericType.Store(param_tid) => {
                if let present(slot) = context.types.store.generic_param_slot(param_tid) {
                    let hint_vt = if let present(ga) = inferred[slot] { value_from_generic_arg(context, ga) }
                        else if let present(ga) = hints[slot] { value_from_generic_arg(context, ga) }
                        else { none }
                    let actual = try expression(context, mut body, argument, reachable && completes, false, false, hint_vt)
                    if actual.is_present() && signature.bounds[slot].static_bound.is_present() &&
                        (try borrows_local(context, body, argument)) {
                        throw CheckError(CheckPhase.Region, node(parsed, id).span, "viewed source does not outlive the required region")
                    }
                    if let present(value) = actual {
                        if let ValueType.Array(array) = value, context.types.store.find_array_data(array).is_none() {
                            body.product_demand = present(ProductDemand.ArrayType(array, span))
                            throw unsupported_reason(span, CheckReason.GenericArrayDemand)
                        }
                        if let ValueType.Outcome(outcome) = value, context.types.store.find_outcome_data(outcome).is_none() {
                            body.product_demand = present(ProductDemand.OutcomeType(outcome, span))
                            throw unsupported_reason(span, CheckReason.GenericOutcomeDemand)
                        }
                        if let ValueType.Closure(closure) = value, signature.bounds[slot].static_bound.is_present(),
                            let present(info) = checked_fact(body, closure), let present(Binding.Closure(_, true, _)) = info.binding {
                            throw CheckError(CheckPhase.Region, node(parsed, id).span, "viewed source does not outlive the required region")
                        }
                        if let ValueType.Integer(_) = value, body.integers.known(value).is_none() {
                            if let present(ga) = inferred[slot] {
                                if let present(sc) = generic_arg_scalar(ga) {
                                    try require_type(context.types.store, mut body, actual, ValueType.Concrete(sc), span)
                                }
                            } else {
                                deferred_ints.push((argument, value, slot))
                            }
                        } else if let present(identity) = generic_arg_from_value(context, mut body, value) {
                            if let present(previous) = inferred[slot] {
                                if previous.key() != identity.key() {
                                    throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                                }
                            } else {
                                try require_concrete_bounds(context, signature.bounds[slot], identity, node(parsed, id).span)
                                inferred[slot] = present(identity)
                            }
                        } else {
                            throw CheckError(CheckPhase.Feature, span, "native by-value generic arguments require an explicit scalar or Copy nominal type")
                        }
                    }
                    completes = completes && actual.is_present()
                } else if let present(slot) = context.types.store.read_generic_param_slot(param_tid) {
                    let hint_vt = if let present(ga) = inferred[slot] { value_from_generic_arg(context, ga) }
                        else if let present(ga) = hints[slot] { value_from_generic_arg(context, ga) }
                        else { none }
                    let actual = try place_argument(context, mut body, argument, reachable && completes, true, true, hint_vt)
                    if let present(value) = actual {
                        if let ValueType.Array(array) = value, context.types.store.find_array_data(array).is_none() {
                            body.product_demand = present(ProductDemand.ArrayType(array, span))
                            throw unsupported_reason(span, CheckReason.GenericArrayDemand)
                        }
                        if let ValueType.Outcome(outcome) = value, context.types.store.find_outcome_data(outcome).is_none() {
                            body.product_demand = present(ProductDemand.OutcomeType(outcome, span))
                            throw unsupported_reason(span, CheckReason.GenericOutcomeDemand)
                        }
                        if let ValueType.Closure(closure) = value, signature.bounds[slot].static_bound.is_present(),
                            let present(info) = checked_fact(body, closure), let present(Binding.Closure(_, true, _)) = info.binding {
                            throw CheckError(CheckPhase.Region, node(parsed, id).span, "viewed source does not outlive the required region")
                        }
                        if let ValueType.Integer(_) = value, body.integers.known(value).is_none() {
                            if let present(ga) = inferred[slot], let present(sc) = generic_arg_scalar(ga) {
                                try require_type(context.types.store, mut body, actual, ValueType.Concrete(sc), span)
                            } else {
                                deferred_ints.push((argument, value, slot))
                            }
                        } else if let present(identity) = generic_arg_from_value(context, mut body, value) {
                            if let present(previous) = inferred[slot] {
                                if previous.key() != identity.key() {
                                    throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                                }
                            } else {
                                try require_concrete_bounds(context, signature.bounds[slot], identity, node(parsed, id).span)
                                inferred[slot] = present(identity)
                            }
                        } else { throw unsupported_reason(span, CheckReason.UnsupportedGenericArgument) }
                    }
                    completes = completes && actual.is_present()
                } else if let present(slot) = context.types.store.mut_generic_param_slot(param_tid) {
                    let actual = try place_argument(context, mut body, argument, reachable && completes, false)
                    if let present(value) = actual {
                        let identity = match value {
                            ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.RegionProduct(p, _) | ValueType.MutReceiverResult(p) =>
                                GenericArgument.Store(context.types.store.product_data(p).id()),
                            ValueType.Store(tid) => GenericArgument.Store(store_unwrap_view(context, tid).0),
                            // `mut value: T` over a scalar, text or enumeration place infers `T` from its value.
                            _ => if let present(identity) = generic_arg_from_value(context, mut body, value) { identity }
                                else { throw unsupported_reason(span, CheckReason.UnsupportedGenericArgument) }
                        }
                        if let present(previous) = inferred[slot] {
                            if previous.key() != identity.key() {
                                throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                            }
                        } else {
                            try require_concrete_bounds(context, signature.bounds[slot], identity, node(parsed, id).span)
                            inferred[slot] = present(identity)
                        }
                    }
                    completes = completes && actual.is_present()
                } else if let present((access, slot)) = context.types.store.pointer_generic_param_of(param_tid) {
                    let actual = try expression(context, mut body, argument, reachable && completes)
                    if let present(value) = actual {
                        let identity = if let ValueType.Store(tid) = value,
                            let present((pt_tid, true, mutable)) = store_deref_info(context, tid) {
                            let pt_acc = if mutable { PointerAccess.Mut } else { PointerAccess.Read }
                            if pt_acc as u32 != access as u32 {
                                throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                            }
                            store_generic_arg(context, pt_tid)
                        } else {
                            throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                        }
                        if let present(previous) = inferred[slot] {
                            if previous.key() != identity.key() {
                                throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                            }
                        } else {
                            try require_concrete_bounds(context, signature.bounds[slot], identity, node(parsed, id).span)
                            inferred[slot] = present(identity)
                        }
                    }
                    completes = completes && actual.is_present()
                } else if let present((slot, _)) = context.types.store.read_slice_generic_param_of(param_tid) {
                    let actual = try expression(context, mut body, argument, reachable && completes, false, false, none, false, false, true)
                    if let present(value) = actual {
                        let identity_opt: GenericArgument? = if let present((se, _)) = value.slice() {
                            if let SliceElement.Optional(cp) = se {
                                if let present(dt) = context.types.store.find_optional_data(cp) { present(GenericArgument.Store(dt.id())) } else { none }
                            } else if let present(pt) = slice_element_to_pointee(se),
                                let present(id) = context.types.store.find_identity_named(pt) {
                                present(GenericArgument.Store(id.id()))
                            } else { throw unsupported_reason(span, CheckReason.UnsupportedGenericSliceArgument) }
                        } else if let ValueType.Store(tid) = value,
                            let present((elem_tid, _, _)) = store_index_info(context, tid) {
                            present(GenericArgument.Store(elem_tid))
                        } else { none }
                        if let present(identity) = identity_opt {
                            if let present(previous) = inferred[slot] {
                                if previous.key() != identity.key() {
                                    throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                                }
                            } else {
                                try require_concrete_bounds(context, signature.bounds[slot], identity, node(parsed, id).span)
                                inferred[slot] = present(identity)
                            }
                        }
                    }
                    completes = completes && actual.is_present()
                } else if let present(slot) = context.types.store.optional_generic_param_slot(param_tid) {
                    let hint_vt: ValueType? = if let present(ga) = inferred[slot], let present(pt) = generic_arg_pointee(context.types.store, ga) {
                        match pt {
                            Pointee.Scalar(s) => present(ValueType.Optional(nylon_types.CopyPayload.Scalar(s))),
                            Pointee.Product(p) => present(ValueType.Optional(nylon_types.CopyPayload.Product(p))),
                            Pointee.Enumeration(e) => present(ValueType.Optional(nylon_types.CopyPayload.Enumeration(e))),
                            Pointee.Store(id) => present(ValueType.Optional(nylon_types.CopyPayload.Store(id))),
                            _ => none
                        }
                    } else if let present(ga) = hints[slot], let present(pt) = generic_arg_pointee(context.types.store, ga) {
                        match pt {
                            Pointee.Scalar(s) => present(ValueType.Optional(nylon_types.CopyPayload.Scalar(s))),
                            Pointee.Product(p) => present(ValueType.Optional(nylon_types.CopyPayload.Product(p))),
                            Pointee.Enumeration(e) => present(ValueType.Optional(nylon_types.CopyPayload.Enumeration(e))),
                            Pointee.Store(id) => present(ValueType.Optional(nylon_types.CopyPayload.Store(id))),
                            _ => none
                        }
                    } else { none }
                    let actual = try expression(context, mut body, argument, reachable && completes, false, false, hint_vt)
                    let identity_opt: GenericArgument? = match actual {
                        present(ValueType.Optional(cp)) =>
                            if let present(tid) = copy_payload_to_store_id(context.types.store, cp) {
                                present(GenericArgument.Store(tid))
                            } else { none },
                        present(ValueType.Store(tid)) => if let present(pay_tid) = context.types.store.optional_payload(tid) {
                            present(GenericArgument.Store(pay_tid))
                        } else { none },
                        _ => none
                    }
                    if let present(identity) = identity_opt {
                        if let present(previous) = inferred[slot] {
                            if previous.key() != identity.key() {
                                throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                            }
                        } else {
                            try require_concrete_bounds(context, signature.bounds[slot], identity, node(parsed, id).span)
                            inferred[slot] = present(identity)
                        }
                    }
                    completes = completes && actual.is_present()
                } else if param_tid.same(nylon_types.store.records.TypeId.unit()),
                    let present(ok) = try check_generic_apply_param(context, mut body, declaration, signature, index, argument, reachable && completes, span, mut inferred) {
                    completes = completes && ok
                } else if let present(cp) = context.types.store.optional_payload_of(DataType.Store(param_tid)) {
                    completes = (try call_argument_value(context, mut body, argument, reachable && completes, ValueType.Optional(cp))) && completes
                } else {
                    let concrete = if context.types.store.is_text_data(DataType.Store(param_tid)) {
                        context.types.store.find_text_data(SliceBacking.Anonymous).or_panic()
                    } else {
                        DataType.Store(param_tid)
                    }
                    completes = (try call_argument(context, mut body, argument, reachable && completes, concrete)) && completes
                }
            },
            GenericType.DependentProduct(origin, slot) | GenericType.CopyProductParameter(origin, slot) => {
                if let present(actual_arg) = inferred[slot] {
                    let prod = if let GenericType.CopyProductParameter(_, _) = parameter {
                        try dependent_copy_product(context, mut body, origin, actual_arg, span)
                    } else {
                        let present(p) = dependent_product_instance(context.declarations, origin, actual_arg) else {
                            body.product_demand = present(ProductDemand.UnaryDefault(origin, actual_arg, span))
                            throw unsupported_reason(span, CheckReason.GenericProductDemand)
                        }
                        p
                    }
                    completes = (try call_argument(context, mut body, argument, reachable && completes, context.types.store.product_data(prod))) && completes
                } else {
                    let actual = try expression(context, mut body, argument, reachable && completes)
                    let prod_opt = match actual {
                        present(ValueType.Product(prod)) => present(prod),
                        present(ValueType.Store(tid)) => store_product_id(context, tid),
                        _ => none
                    }
                    if let present(prod) = prod_opt,
                        let present(app) = context.declarations[prod.module_index].products[prod.index].application.as_view(),
                        app.origin.is(origin), !app.arguments.is_empty(),
                        let present(identity) = identity_to_generic_arg(context, app.arguments[app.arguments.len() - 1usize]) {
                        try require_concrete_bounds(context, signature.bounds[slot], identity, node(parsed, id).span)
                        inferred[slot] = present(identity)
                    }
                    completes = completes && actual.is_present()
                }
            },
            GenericType.DependentEnumeration(origin, slot) => {
                if let present(actual_arg) = inferred[slot] {
                    let present(enumeration) = dependent_enum_instance(context.declarations, origin, actual_arg) else {
                        body.product_demand = present(ProductDemand.UnaryEnumDefault(origin, actual_arg, span))
                        throw unsupported_reason(span, CheckReason.GenericEnumerationDemand)
                    }
                    completes = (try call_argument(context, mut body, argument, reachable && completes,
                        context.types.store.enumeration_data(enumeration))) && completes
                } else {
                    let actual = try expression(context, mut body, argument, reachable && completes)
                    let enum_opt = match actual {
                        present(ValueType.Enumeration(found)) => present(found),
                        present(ValueType.Store(tid)) => store_enum_id(context, tid),
                        _ => none
                    }
                    if let present(found) = enum_opt,
                        let present(app) = context.declarations[found.module_index].enumerations[found.index].application.as_view(),
                        app.origin.is(origin), !app.arguments.is_empty(),
                        let present(identity) = identity_to_generic_arg(context, app.arguments[0usize]) {
                        try require_concrete_bounds(context, signature.bounds[slot], identity, node(parsed, id).span)
                        inferred[slot] = present(identity)
                    }
                    completes = completes && actual.is_present()
                }
            },
            GenericType.Outcome(slot, err) => {
                let actual = try expression(context, mut body, argument, reachable && completes)
                if let present(ValueType.Outcome(outcome)) = actual {
                    if !context.types.store.effect_value_type(outcome.err).is(context.types.store.effect_value_type(err)) {
                        throw CheckError(CheckPhase.Type, span, "Outcome failure does not match the parameter type")
                    }
                    let ok_arg = match outcome.ok {
                        EffectPayload.Value(inner) =>
                            if let present(tid) = copy_payload_to_store_id(context.types.store, inner) {
                                present(GenericArgument.Store(tid))
                            } else { none },
                        EffectPayload.Optional(inner) =>
                            if let present(dt) = context.types.store.find_optional_data(inner) {
                                present(GenericArgument.Store(dt.id()))
                            } else { none },
                        _ => none
                    }
                    if let present(identity) = ok_arg {
                        if let present(previous) = inferred[slot] {
                            if previous.key() != identity.key() {
                                throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                            }
                        } else {
                            try require_concrete_bounds(context, signature.bounds[slot], identity, node(parsed, id).span)
                            inferred[slot] = present(identity)
                        }
                    }
                } else if let present(ValueType.Store(tid)) = actual,
                    let present((ok_tid, err_tid)) = context.types.store.outcome_parts(tid) {
                    if !store_unify(context, mut body, store_value_type(context, err_tid), ValueType.from_data(context.types.store, context.types.store.effect_value_type(err))) {
                        throw CheckError(CheckPhase.Type, span, "Outcome failure does not match the parameter type")
                    }
                    let identity = store_generic_arg(context, ok_tid)
                    if let present(previous) = inferred[slot] {
                        if previous.key() != identity.key() {
                            throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                        }
                    } else {
                        try require_concrete_bounds(context, signature.bounds[slot], identity, node(parsed, id).span)
                        inferred[slot] = present(identity)
                    }
                }
                completes = completes && actual.is_present()
            },
            _ => {
                return try specialize_typed_call(context, mut body, id, declaration, signature, none,
                    arguments, reachable, capturing, projecting, expected_value)
            }
        }
    }
    for i in 0usize..inferred.len() {
        if inferred[i].is_none(), let present(hint_arg) = hints[i] {
            try require_concrete_bounds(context, signature.bounds[i], hint_arg, arguments.span)
            inferred[i] = present(hint_arg)
        }
    }
    for i in 0usize..signature.bounds.len() {
        let present(subject) = inferred[i] else { continue }
        let present(pointee) = generic_arg_pointee(context.types.store, subject) else { continue }
        let target = match pointee {
            Pointee.Product(product) => interfaces.Target.Product(product),
            Pointee.Enumeration(enumeration) => interfaces.Target.Enumeration(enumeration),
            Pointee.Scalar(scalar) => interfaces.Target.Scalar(scalar),
            _ => { continue }
        }
        for obligation in super.super.super.generics.obligations.generic_obligations(signature.bounds[i]) {
            if obligation.subject != i || obligation.param_equalities.is_empty() { continue }
            let table = read context.declarations[obligation.contract.module_index].interfaces
            let success(instance) = capture table.erasure_instance(obligation.contract.index, target, arguments.span) else { continue }
            for entry in obligation.param_equalities {
                let slot = entry.key
                let parameter = entry.value
                if parameter >= inferred.len() || inferred[parameter].is_present() { continue }
                if table.deferred_associated_type(instance, slot).is_present() ||
                    table.deferred_associated_default(instance, slot).is_present() { continue }
                let associated = table.associated_type(instance, slot)
                let value = GenericArgument.Store(context.types.store.pointee_value_type(associated).id())
                try require_concrete_bounds(context, signature.bounds[parameter], value, arguments.span)
                inferred[parameter] = present(value)
            }
        }
    }
    for (arg_id, val, slot) in deferred_ints.as_slice() {
        let arg_span = node(parsed, arg_id).span
        let target_scalar = if let present(ga) = inferred[slot], let present(sc) = generic_arg_scalar(ga) { sc }
            else { Scalar.I32 }
        try require_type(context.types.store, mut body, present(val), ValueType.Concrete(target_scalar), arg_span)
        if inferred[slot].is_none() {
            let identity = GenericArgument.Store(DataType.from_scalar(target_scalar).id())
            try require_concrete_bounds(context, signature.bounds[slot], identity, node(parsed, id).span)
            inferred[slot] = present(identity)
        }
    }
    var actual_types = with_capacity<GenericArgument>(inferred.len())
    for i in 0usize..inferred.len() {
        let present(actual) = inferred[i] else {
            let message = if signature.const_parameters.contains_key(i) { "cannot infer generic const argument" }
                else { "cannot infer generic type argument" }
            throw CheckError(CheckPhase.Type, arguments.span, message)
        }
        actual_types.push(actual)
    }
    try super.super.super.generics.obligations.check_thread_bounds(context, signature, actual_types, node(parsed, id).span)
    let (result_data, computed_value): (DataType?, ValueType) = if let GenericType.DependentProduct(origin, slot) = signature.result {
        let present(product) = dependent_product_instance(context.declarations, origin, actual_types[slot]) else {
            body.product_demand = present(ProductDemand.UnaryDefault(origin, actual_types[slot], arguments.span))
            throw unsupported_reason(arguments.span, CheckReason.GenericProductDemand)
        }
        let dt = context.types.store.product_data(product)
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else if let GenericType.CopyProductParameter(origin, slot) = signature.result {
        let dt = context.types.store.product_data(try dependent_copy_product(context, mut body, origin, actual_types[slot], arguments.span))
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else if let GenericType.DependentEnumeration(origin, slot) = signature.result {
        let present(enumeration) = dependent_enum_instance(context.declarations, origin, actual_types[slot]) else {
            body.product_demand = present(ProductDemand.UnaryEnumDefault(origin, actual_types[slot], arguments.span))
            throw unsupported_reason(arguments.span, CheckReason.GenericEnumerationDemand)
        }
        let dt = context.types.store.enumeration_data(enumeration)
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else if let GenericType.TupleResult(_) = signature.result {
        return try specialize_typed_call(context, mut body, id, declaration, signature, none,
            arguments, reachable, capturing, projecting, expected_value)
    } else if let GenericType.Store(res_tid) = signature.result, res_tid.same(nylon_types.store.records.TypeId.unit()) {
        try resolve_generic_unit_result(context, mut body, declaration, signature, actual_types.as_slice(), expected_value, arguments.span)
    } else if let present(sub) = substitute(context.types.store, signature.result, actual_types.as_slice(), context.layouts) {
        (present(sub), ValueType.from_result(context.types.store, sub))
    } else if let present(sub_vt) = substitute_value(context.types.store, signature.result, actual_types.as_slice(), context.layouts) {
        (none, sub_vt)
    } else if let GenericType.DeferredResult(res_id) = signature.result {
        let decl_src = source_file(context.sources, declaration.module_index)
        let decl_parsed = read decl_src.syntax
        let decl_bytes = decl_src.bytes.as_slice()
        let res_node = node(decl_parsed, res_id)
        if res_node.kind.is(NodeKind.TypeOptional) {
            let inner = node(decl_parsed, child(decl_parsed, res_node, 0u32))
            if let present(slot) = try generic_parameter(decl_bytes, decl_parsed, inner, signature.names),
                let present(vt) = value_from_generic_arg(context, actual_types[slot]) {
                let cp = match vt {
                    ValueType.Concrete(s) => nylon_types.CopyPayload.Scalar(s),
                    ValueType.Product(p) => nylon_types.CopyPayload.Product(p),
                    ValueType.Enumeration(e) => nylon_types.CopyPayload.Enumeration(e),
                    ValueType.Store(tid) => nylon_types.CopyPayload.Store(tid),
                    _ => throw CheckError(CheckPhase.Feature, arguments.span, "cannot resolve generic optional result type")
                }
                (context.types.store.find_optional_data(cp), ValueType.Optional(cp))
            } else {
                throw CheckError(CheckPhase.Feature, arguments.span, "cannot resolve generic optional result type")
            }
        } else {
            throw CheckError(CheckPhase.Feature, arguments.span, "cannot resolve generic function result type")
        }
    } else if let GenericType.Store(tid) = signature.result, tid.same(nylon_types.store.records.TypeId.unit()),
        let present(ValueType.Product(exp)) = expected_value,
        context.declarations[exp.module_index].products[exp.index].application.is_present() {
        let dt = context.types.store.product_data(exp)
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else {
        throw CheckError(CheckPhase.Feature, arguments.span, "cannot resolve generic function result type")
    }
    // A region-product result views its by-value region-product argument.
    let regional_value = if header.method_receiver.is_none(), let present(dt) = result_data {
        try super.super.super.generics.specialization.read_calls.regional_generic_result(context, body, signature, arguments, dt, arguments.span)
    } else { none }
    let result_value = if let present(regional) = regional_value { regional } else { computed_value }
    let span = node(parsed, id).span
    let result_never = if let present(dt) = result_data { dt.is_scalar(Scalar.Never) } else { false }
    let (error, effect, value) = if let present(abstract) = signature.error {
        let resolved = if let GenericType.DependentProduct(origin, slot) = abstract {
            let present(product) = dependent_product_instance(context.declarations, origin, actual_types[slot]) else {
                body.product_demand = present(ProductDemand.UnaryDefault(origin, actual_types[slot], span))
                throw unsupported_reason(span, CheckReason.GenericProductDemand)
            }
            context.types.store.product_data(product)
        } else if let GenericType.CopyProductParameter(origin, slot) = abstract {
            context.types.store.product_data(try dependent_copy_product(context, mut body, origin, actual_types[slot], span))
        } else if let GenericType.Store(err_tid) = abstract, err_tid.same(nylon_types.store.records.TypeId.unit()),
            let present(err_node) = header.error {
            // A nested generic throws type (`E<P<T>>`) was deferred as Unit; resolve it per call.
            let (err_data, _) = try resolve_generic_unit_result(context, mut body, declaration, signature,
                actual_types.as_slice(), none, span, present(err_node))
            let present(err_resolved) = err_data else { throw unsupported_reason(span, CheckReason.UnsupportedGenericFailure) }
            err_resolved
        } else if let present(sub) = substitute(context.types.store, abstract, actual_types.as_slice(), context.layouts) {
            sub
        } else {
            throw unsupported_reason(span, CheckReason.UnsupportedGenericFailure)
        }
        if capturing {
            let ok = if let present(dt) = result_data, let present(p) = context.types.store.effect_payload(dt) { p }
                else if let present(dt) = result_data, let present((rp, _)) = context.types.store.region_product_of(dt) {
                    EffectPayload.Value(nylon_types.CopyPayload.Product(rp))
                }
                else if let ValueType.Optional(cp) = result_value { EffectPayload.Optional(cp) }
                else if result_never { EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.Never)) }
                else { throw unsupported_reason(span, CheckReason.UnsupportedGenericCapture) }
            let err = if let present(p) = context.types.store.effect_payload(resolved) { p }
                else if resolved.is_scalar(Scalar.Never) { EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.Unit)) }
                else if let present((ep, _)) = context.types.store.region_product_of(resolved) {
                    EffectPayload.Value(nylon_types.CopyPayload.Product(ep))
                }
                else { throw unsupported_reason(span, CheckReason.UnsupportedGenericCapture) }
            let outcome = OutcomeType(ok, err)
            (present(resolved), SpecializedEffect.Capture(outcome), ValueType.Outcome(outcome))
        } else {
            if !body.propagating { throw CheckError(CheckPhase.Effects, span, "throwing call requires try or capture") }
            try body.add_effect(resolved, span)
            (present(resolved), SpecializedEffect.Propagate(resolved), result_value)
        }
    } else {
        (none, SpecializedEffect.Plain, result_value)
    }
    body.specializations.push(Specialization(id, declaration,
        SpecializationArguments.Explicit(take actual_types, result_data, error, none, present(result_value)), effect))
    if completes && (!result_never || capturing) { present(value) } else { none }
}
