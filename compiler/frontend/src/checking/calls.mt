import alloc.vec.{ List, with_capacity }
import mettle_foundation.Span
import mettle_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode }
import mettle_types.{ DataType, EffectPayload, FieldType, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement, TypeIdentity }
import super.super.{ ArrayOperand, Binding, Body, CheckError, CheckPhase, Context, Fact, FunctionDeclaration, FunctionId, GenericArgument, GenericSignature, GenericType, InherentOwner, IndirectEffect, NominalType, ProductDemand, Specialization, SpecializationArguments, SpecializedEffect, ValueType }
import super.super.{ byte_pointer_intrinsic, call_argument, caller_location, check_pointer_method, checked_fact, checked_place, checked_type_identity, child, constructor_target, consuming_operand, declared_module, dependent_product_instance, expression, finish_expression, format_argument, function_target, generated_constructor, generic_type_argument, has_generic_extension_member, inherent_method_declaration, inside_module, intrinsic_path, loan_place, macro_reference_scope, module_target, name, named_type_identity, node, object_layout, operator_span, owned_product_value, pointer_method, primitive_scalar, product_pointee, readonly_array, record_read_wrappers, ref_cell_new_root, ref_cell_payload, require_call_safety, require_type, signature_type, source_file, specialize_call, specialize_read_call, specialize_typed_call, static_method_path, substitute, take_owned_place, thin_pointee, thin_pointer_access, type_query, type_query_annotation, ungroup, unshadowed_core, unsupported, value_field_type, visible_at, visible_nominal }
import super.super.interface_solving.interface_conformance.interface_application
import super.super.types.nominal_types.{ byte_slice_annotation, product_field_type, product_member, read_product_type }
import super.super.types.type_resolution.copy_payload_from_pointee
import super.super.declaration.declaration_syntax.{ generic_parameter, required_parameter_count }
import super.super.generics.obligations.{ dependent_copy_product, dependent_enum_instance, require_concrete_bounds }
import super.patterns.coerce_placeholder_value
import super.arguments.place_argument
import super.erasure.{ erased_method, store_erased_shape }
import super.receiver_calls.{ ReceiverCall, check_receiver_call, check_sort_call }
import super.store_support.{ mode_is_mut, mode_is_read, require_value_type, store_deref_info, store_enum_id, store_generic_arg, store_index_info, store_is_text, store_product_id, store_scalar, store_to_data_type, store_tuple_components, store_unify, store_unwrap_view, store_value_type, value_is_non_scalar, value_scalar }
import super.super.interface_solving.interfaces
import super.super.resolution.name_lookup.same_type_identity
import super.loans.{ LoanMode, PlaceRoot, PlacePath }

fn ref_cell_constructor<region r>(read context: Context<region r>, mut body: Body, callee: SyntaxNode,
    arguments: SyntaxNode, id: NodeId, reachable: bool, expected: ValueType?): bool throws CheckError {
    let parsed = read context.source.syntax
    let present(root) = take try ref_cell_new_root(context, callee) else { return false }
    if !unshadowed_core(context, body, root) { return false }
    let present(mounted) = context.libraries.get(root) else { return false }
    let core = *mounted
    if arguments.children.end - arguments.children.begin != 1u32 {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    let argument = child(parsed, arguments, 0u32)
    let span = node(parsed, argument).span
    let expected_cell = match expected {
        present(ValueType.Product(cell)) => present(cell),
        present(ValueType.Store(tid)) => store_product_id(context, tid),
        _ => none
    }
    let expected_payload = if let present(cell) = expected_cell, cell.module_index == core,
        ref_cell_payload(context.declarations, context.layouts, cell).is_present() {
        let fields = read context.layouts[core][cell.index].fields
        present(try value_field_type(fields[1usize].field_type, span))
    } else { none }
    let actual = try consuming_operand(context, mut body, argument, reachable, expected_payload)
    let present(value) = actual else {
        body.record(id, Fact(none, none, none))
        return true
    }
    if let present(ty) = expected_payload { try require_value_type(context, mut body, actual, ty, span) }
    let payload = match value {
        ValueType.Product(product) => Pointee.Product(product),
        ValueType.Enumeration(enumeration) => Pointee.Enumeration(enumeration),
        ValueType.Concrete(scalar) => Pointee.Scalar(scalar),
        ValueType.Optional(opt) => Pointee.from_optional(opt),
        ValueType.Integer(_) => {
            let scalar = body.integers.known(value).or(Scalar.I32)
            try require_type(mut body, actual, ValueType.Concrete(scalar), span)
            Pointee.Scalar(scalar)
        },
        ValueType.Store(tid) => {
            if let present(sc) = store_scalar(tid) { Pointee.Scalar(sc) }
            else if let present(p) = store_product_id(context, tid) { Pointee.Product(p) }
            else if let present(e) = store_enum_id(context, tid) { Pointee.Enumeration(e) }
            else { Pointee.Store(tid) }
        },
        _ => { throw unsupported(span) }
    }
    let present(cell) = context.declarations[core].ref_cells.get(payload.identity_key()) else {
        body.product_demand = present(ProductDemand.RefCell(core, payload, span))
        throw unsupported(span)
    }
    if !owned_product_value(context.declarations, context.layouts, *cell) { throw unsupported(span) }
    body.record(id, Fact(present(ValueType.Product(*cell)), present(Binding.ConstructRefCell(*cell)), none))
    true
}

internal fn call_expression<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    id: NodeId, reachable: bool, byte_view: bool, expected_value: ValueType?, capturing: bool,
    projecting: bool, scoped_argument: bool): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let callee = node(parsed, child(parsed, item, 0))
    let arguments = node(parsed, child(parsed, item, 1))
    let callee_id = child(parsed, item, 0u32)
    if !body.required_constant && try ref_cell_constructor(context, mut body, callee, arguments, id, reachable, expected_value) {
        if capturing { throw unsupported(item.span) }
        return checked_fact(body, id).or_panic().scalar
    }
    if !body.required_constant && arguments.children.end - arguments.children.begin == 1u32 &&
        callee.kind.is(NodeKind.Field),
        node(parsed, ungroup(parsed, child(parsed, arguments, 0u32))).kind.is(NodeKind.Closure),
        let success(scope) = capture module_target(context, body, node(parsed, child(parsed, callee, 0u32)), callee.span),
        let success(fn_name) = take capture name(bytes, parsed, node(parsed, child(parsed, callee, 1u32))),
        fn_name.as_slice() == b"new",
        let present(alloc_root) = context.libraries.get(b"alloc".to_vec()),
        let present(boxed_mod) = declared_module(context.sources, *alloc_root, b"boxed".to_vec()),
        scope == boxed_mod.index {
        let actual = try expression(context, mut body, child(parsed, arguments, 0u32), reachable, false, false, none, false, false, true)
        if let present(ValueType.Closure(closure)) = actual {
            let cf = checked_fact(body, closure).or_panic()
            body.record(id, Fact(actual, cf.binding, none))
            return actual
        }
    }
    if !body.required_constant && callee.kind.is(NodeKind.Name),
        let present(found) = context.resolve(body, try name(bytes, parsed, callee)),
        let Binding.DirectCallbackParameter(target) = found.binding {
        if capturing { throw unsupported(item.span) }
        if arguments.children.begin != arguments.children.end {
            throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
        }
        let result = context.declarations[target.module_index].functions[target.index].result
        let value = if result.is_scalar(Scalar.Never) { none } else { present(ValueType.from_result(result)) }
        return finish_expression(mut body, id, value, present(Binding.Function(target)), byte_view)
    }
    if callee.kind.is(NodeKind.Name),
        let present(found) = context.resolve(body, try name(bytes, parsed, callee)),
        let present(ValueType.Closure(closure)) = found.scalar {
        let syntax = node(parsed, closure)
        let offset = node(parsed, child(parsed, syntax, 0u32)).kind.is(NodeKind.Modifier) as u32
        let parameters = node(parsed, child(parsed, syntax, offset))
        let root = parsed.children[(syntax.children.end - 1u32) as usize]
        let metadata = checked_fact(body, closure).or_panic()
        if let present(Binding.Closure(true, _, _)) = metadata.binding, !found.writable {
            throw CheckError(CheckPhase.Ownership, callee.span, "mut view requires a mutable place")
        }
        let count = parameters.children.end - parameters.children.begin
        if arguments.children.end - arguments.children.begin > count {
            throw CheckError(CheckPhase.Type, node(parsed, child(parsed, arguments, count)).span, "unknown or excess argument")
        }
        if arguments.children.end - arguments.children.begin < count {
            throw CheckError(CheckPhase.Type, item.span, "missing required argument")
        }
        var result = checked_fact(body, root).or_panic().scalar
        for position in 0u32..count {
            let input = child(parsed, parameters, position)
            let expected = checked_fact(body, input).or_panic().scalar.or_panic()
            let arg = child(parsed, arguments, position)
            let actual = try expression(context, mut body, arg, reachable, false, false, present(expected))
            try require_value_type(context, mut body, actual, expected, node(parsed, arg).span)
            if actual.is_none() { result = none }
        }
        return finish_expression(mut body, id, result, present(Binding.ClosureCall(closure)), byte_view)
    }
    let indirect = if body.required_constant { false }
        else if callee.kind.is(NodeKind.Name), let present(found) = context.resolve(body, try name(bytes, parsed, callee)) {
            match found.scalar {
                present(ValueType.Callable(_)) => true,
                present(ValueType.Store(tid)) => context.types.store.is_callable(store_unwrap_view(context, tid).0),
                _ => false
            }
        } else { callee.kind.is(NodeKind.Group) }
    if indirect {
        let target = try expression(context, mut body, callee_id, reachable)
        if let present(ValueType.Store(tid)) = target {
            let (inner_tid, _, _) = store_unwrap_view(context, tid)
            let store = read context.types.store
            if !store.is_callable(inner_tid) {
                throw CheckError(CheckPhase.Type, callee.span, "expression is not callable")
            }
            let sig = read store.callable(inner_tid)
            try require_call_safety(sig.unsafe_call, body.unsafe_context, callee.span)
            if (arguments.children.end - arguments.children.begin) as usize != sig.parameters.len() {
                throw CheckError(CheckPhase.Type, item.span, "function argument count does not match its parameters")
            }
            let mark = body.exclusive_loans.mark()
            var completes = true
            for position in 0usize..sig.parameters.len() {
                let argument = child(parsed, arguments, position as u32)
                let param = read sig.parameters[position]
                let param_span = node(parsed, argument).span
                if mode_is_mut(param.mode) && !store.is_view(param.ty) {
                    let av = try place_argument(context, mut body, argument, reachable && completes, false)
                    try require_value_type(context, mut body, av, store_value_type(context, param.ty), param_span)
                    completes = completes && av.is_present()
                } else if mode_is_read(param.mode) && !store.is_view(param.ty) {
                    let exp_vt = store_value_type(context, param.ty)
                    let av = try place_argument(context, mut body, argument, reachable && completes, true, true, present(exp_vt))
                    try require_value_type(context, mut body, av, exp_vt, param_span)
                    completes = completes && av.is_present()
                } else {
                    completes = (try call_argument(context, mut body, argument, reachable && completes,
                        store_to_data_type(context, param.ty))) && completes
                }
            }
            if reachable && completes { try body.exclusive_loans.check_activation(mark, callee.span) }
            body.exclusive_loans.release_to(mark)
            if reachable && completes {
                let known = indirect_target(body, ungroup(parsed, callee_id))
                var inputs = List<(usize, NodeId, DataType)>()
                var outputs = List<(usize, NodeId, DataType)>()
                var sources = List<NodeId>()
                for pos in 0usize..sig.parameters.len() {
                    let param = read sig.parameters[pos]
                    let actual = child(parsed, arguments, pos as u32)
                    let (payload, viewed, mutable_view) = store_unwrap_view(context, param.ty)
                    let mutable_access = if viewed { mutable_view } else { mode_is_mut(param.mode) }
                    let access = if mutable_access { PointerAccess.Mut } else { PointerAccess.Read }
                    let borrowed = viewed || mutable_access || mode_is_read(param.mode)
                    let descriptor = if borrowed, let present(product) = store_product_id(context, payload) {
                        DataType.Place(Pointee.Product(product), access)
                    } else if borrowed, let present(scalar) = store_scalar(payload) {
                        DataType.Place(Pointee.Scalar(scalar), access)
                    } else { store_to_data_type(context, param.ty) }
                    var transient = false
                    if borrowed && !param.name.is_empty() {
                        if viewed {
                            let lifetime = store.view(param.ty).lifetime
                            transient = store.regions.get(lifetime).name.as_slice() == param.name.as_slice()
                        } else if pos < sig.parameter_regions.len() {
                            transient = store.regions.get(sig.parameter_regions[pos]).name.as_slice() == param.name.as_slice()
                        }
                    }
                    // The access itself may be transient while the product's
                    // contained references are still eligible for writeback.
                    if !transient || known.is_present() {
                        inputs.push((pos, actual, descriptor))
                    } else if let DataType.Place(Pointee.Product(_), _) = descriptor {
                        inputs.push((pos, actual, descriptor))
                    }
                    for selected in sig.result_sources.as_slice() {
                        if selected == pos {
                            outputs.push((pos, actual, descriptor))
                            sources.push(child(parsed, arguments, pos as u32))
                            break
                        }
                    }
                }
                if sig.result_from_environment {
                    sources.push(ungroup(parsed, callee_id))
                    if let present(fact) = checked_fact(body, ungroup(parsed, callee_id)),
                        let present(Binding.Local(binding)) = fact.binding { body.exclusive_loans.inherit_loans(binding) }
                }
                let _ = body.exclusive_loans.call_sources.insert(id.index + 0u32, take sources)
                try apply_view_effects(context, mut body, known, inputs, arguments.span)
                try result_loans(context, mut body, store_to_data_type(context, sig.result), outputs, none, arguments.span)
            }
            var mode = IndirectEffect.Plain
            let res_tid = sig.result
            var value = store_value_type(context, res_tid)
            if !sig.error.is_unknown() {
                let err_dt = store_to_data_type(context, sig.error)
                if capturing {
                    let ok_dt = store_to_data_type(context, res_tid)
                    let ok_eff = if let present(p) = ok_dt.effect_payload() { p } else { EffectPayload.Value(mettle_types.CopyPayload.Store(res_tid)) }
                    let err_eff = if let present(p) = err_dt.effect_payload() { p } else { EffectPayload.Value(mettle_types.CopyPayload.Store(sig.error)) }
                    value = ValueType.Outcome(OutcomeType(ok_eff, err_eff))
                    mode = IndirectEffect.Capture
                } else {
                    if !body.propagating {
                        throw CheckError(CheckPhase.Effects, item.span, "throwing call requires try or capture")
                    }
                    try body.add_effect(err_dt, item.span)
                    mode = IndirectEffect.Propagate(err_dt)
                }
            }
            let never = if let present(Scalar.Never) = store_scalar(res_tid) { true } else { false }
            let result = if completes && (!never || capturing) { present(value) } else { none }
            body.record(id, Fact(result, present(Binding.IndirectCall(mode)), none))
            return result
        }
        let present(ValueType.Callable(contract)) = target else {
            throw CheckError(CheckPhase.Type, callee.span, "expression is not callable")
        }
        let signature = read context.declarations[0usize].callables[contract]
        try require_call_safety(signature.unsafe_call, body.unsafe_context, callee.span)
        if (arguments.children.end - arguments.children.begin) as usize != signature.parameters.len() {
            throw CheckError(CheckPhase.Type, item.span, "function argument count does not match its parameters")
        }
        let mark = body.exclusive_loans.mark()
        var completes = true
        for position in 0usize..signature.parameters.len() {
            let argument = child(parsed, arguments, position as u32)
            completes = (try call_argument(context, mut body, argument, reachable && completes,
                signature.parameters[position])) && completes
        }
        if reachable && completes { try body.exclusive_loans.check_activation(mark, callee.span) }
        body.exclusive_loans.release_to(mark)
        if reachable && completes {
            let known = indirect_target(body, ungroup(parsed, callee_id))
            var inputs = List<(usize, NodeId, DataType)>()
            for pos in 0usize..signature.parameters.len() {
                inputs.push((pos, child(parsed, arguments, pos as u32), signature.parameters[pos]))
            }
            try apply_view_effects(context, mut body, known, inputs, arguments.span)
        }
        var mode = IndirectEffect.Plain
        var value = if let present(o) = signature.outcome { ValueType.Outcome(o) } else { ValueType.Concrete(signature.result) }
        if let present(error) = signature.error {
            if capturing {
                value = ValueType.Outcome(OutcomeType(EffectPayload.Value(mettle_types.CopyPayload.Scalar(signature.result)), error.as_effect()))
                mode = IndirectEffect.Capture
            } else {
                if !body.propagating {
                    throw CheckError(CheckPhase.Effects, item.span, "throwing call requires try or capture")
                }
                try body.add_effect(error.value_type(), item.span)
                mode = IndirectEffect.Propagate(error.value_type())
            }
        }
        let result = if completes { present(value) } else { none }
        body.record(id, Fact(result, present(Binding.IndirectCall(mode)), none))
        return result
    }
    let path = if callee.kind.is(NodeKind.GenericApply) { node(parsed, child(parsed, callee, 0u32)) } else { callee }
    let intrinsic_scope = macro_reference_scope(context.source, path.span.begin)
    if arguments.children.end - arguments.children.begin == 1u32,
        try intrinsic_path(context, body, path, b"fn_addr", intrinsic_scope) {
        let arg = node(parsed, child(parsed, arguments, 0u32))
        if arg.kind.is(NodeKind.Name), let present(local_fn) = context.resolve(body, try name(bytes, parsed, arg)),
            let present(ValueType.Closure(_)) = local_fn.scalar {
            throw CheckError(CheckPhase.Type, item.span, "invalid primitive operation or operand types")
        }
    }
    if try intrinsic_path(context, body, path, b"black_box", intrinsic_scope, b"hint") {
        if body.required_constant {
            throw CheckError(CheckPhase.Feature, item.span, "unsupported expression in native required constant")
        }
        if arguments.children.end - arguments.children.begin != 1u32 {
            throw CheckError(CheckPhase.Type, arguments.span, "primitive operation requires exactly one operand")
        }
        let explicit = if callee.kind.is(NodeKind.GenericApply) {
            let types = node(parsed, child(parsed, callee, 1u32))
            if types.children.end - types.children.begin != 1u32 {
                throw CheckError(CheckPhase.Type, types.span, "primitive operation requires one type argument")
            }
            let annotation = try generic_type_argument(parsed, child(parsed, types, 0u32))
            let ty = try signature_type(context.sources, context.declarations, context.layouts, context.mounts, context.libraries,
                context.owner.module_index, annotation, true, false, false, true)
            present(ValueType.from_data(ty))
        } else { none }
        let argument = child(parsed, arguments, 0u32)
        if node(parsed, argument).kind.is(NodeKind.NamedArgument) { throw unsupported(node(parsed, argument).span) }
        let value = try expression(context, mut body, argument, reachable, false, false,
            if explicit.is_present() { explicit } else { expected_value })
        if let present(required) = explicit {
            try require_value_type(context, mut body, value, required, node(parsed, argument).span)
        }
        body.record(id, Fact(value, present(Binding.BlackBox(argument)), none))
        return value
    }
    if callee.kind.is(NodeKind.GenericApply) {
        let access = if try intrinsic_path(context, body, path, b"null_mut", intrinsic_scope, b"ptr") { present(PointerAccess.Mut) }
            else if try intrinsic_path(context, body, path, b"null", intrinsic_scope, b"ptr") { present(PointerAccess.Read) }
            else { none }
        if let present(access) = access {
            let types = node(parsed, child(parsed, callee, 1u32))
            if types.children.end - types.children.begin != 1u32 || arguments.children.begin != arguments.children.end {
                throw CheckError(CheckPhase.Type, callee.span, "null pointer construction requires one type argument and no operands")
            }
            let argument = node(parsed, child(parsed, types, 0u32))
            if !argument.kind.is(NodeKind.TypeArgument) || argument.operation.is_present() ||
                argument.children.end - argument.children.begin != 1u32 { throw unsupported(argument.span) }
            let annotation = node(parsed, child(parsed, argument, 0u32))
            if annotation.kind.is(NodeKind.TypePointer) {
                let inner_acc = try thin_pointer_access(bytes, parsed, annotation)
                let inner_node = node(parsed, child(parsed, annotation, 0u32))
                let inner_pt = if inner_node.kind.is(NodeKind.TypePointer) || inner_node.kind.is(NodeKind.TypeCallable) ||
                    inner_node.kind.is(NodeKind.TypeSlice) || inner_node.kind.is(NodeKind.TypeErased) {
                    Pointee.Scalar(Scalar.U8)
                } else {
                    try product_pointee(context.sources, context.declarations, context.mounts, context.libraries,
                        context.owner.module_index, none, inner_node)
                }
                let result = present(ValueType.DoublePointer(access, mettle_types.ThinPointer(inner_acc, inner_pt)))
                body.record(id, Fact(result, present(Binding.NullPointer), none))
                return result
            }
            let target = if annotation.kind.is(NodeKind.TypeCallable) {
                Pointee.Scalar(Scalar.U8)
            } else {
                let argument = try super.super.generics.specialization.generic_call_argument(context, annotation)
                let GenericArgument.Named(pointee) = argument else { throw unsupported(annotation.span) }
                pointee
            }
            if !thin_pointee(target, context.layouts) { throw unsupported(annotation.span) }
            let result = present(ValueType.Pointer(mettle_types.ThinPointer(access, target)))
            body.record(id, Fact(result, present(Binding.NullPointer), none))
            return result
        }
    }
    if try byte_pointer_intrinsic(context, mut body, id, callee, path, arguments, reachable, expected_value, byte_view) {
        return checked_fact(body, id).or_panic().scalar
    }
    if path.kind.is(NodeKind.Field) {
        let member = node(parsed, child(parsed, path, 1u32))
        let method = read bytes[member.span.begin as usize..member.span.end as usize]
        if method == b"to_int_unchecked" || (method == b"checked_cast" && callee.kind.is(NodeKind.GenericApply)) {
            let base = child(parsed, path, 0u32)
            let owner = node(parsed, base)
            let instance = try super.super.field_value_base(context, body, owner)
            let qualified = if !instance && owner.kind.is(NodeKind.Name) {
                primitive_scalar(read bytes[owner.span.begin as usize..owner.span.end as usize])
            } else { none }
            if instance || qualified.is_present() {
                if arguments.children.end - arguments.children.begin != qualified.is_present() as u32 {
                    throw CheckError(CheckPhase.Type, item.span, "invalid primitive operation or operand types")
                }
                let operand = if instance { base } else { child(parsed, arguments, 0u32) }
                let expected = if let present(sc) = qualified { present(ValueType.Concrete(sc)) } else { none }
                let source = try expression(context, mut body, operand, reachable, false, false, expected)
                let present(value) = source else {
                    body.record(id, Fact(none, none, none))
                    return none
                }
                if let present(ty) = expected { try require_value_type(context, mut body, source, ty, node(parsed, operand).span) }
                let target = if callee.kind.is(NodeKind.GenericApply) {
                    let types = node(parsed, child(parsed, callee, 1u32))
                    if types.children.end - types.children.begin != 1u32 {
                        throw CheckError(CheckPhase.Type, item.span, "invalid primitive operation or operand types")
                    }
                    let annotation = try generic_type_argument(parsed, child(parsed, types, 0u32))
                    match try named_type_identity(context, annotation) {
                        TypeIdentity.Named(Pointee.Scalar(sc)) => sc,
                        TypeIdentity.Store(tid) => {
                            let present(sc) = store_scalar(tid) else {
                                throw CheckError(CheckPhase.Type, item.span, "invalid primitive operation or operand types")
                            }
                            sc
                        },
                        _ => throw CheckError(CheckPhase.Type, item.span, "invalid primitive operation or operand types")
                    }
                } else if let present(ValueType.Concrete(sc)) = expected_value { sc }
                else if let present(ValueType.Store(tid)) = expected_value, let present(sc) = store_scalar(tid) { sc }
                else { throw CheckError(CheckPhase.Type, item.span, "invalid primitive operation or operand types") }
                let scalar = value_scalar(context, mut body, value).or(Scalar.I32)
                if value_is_non_scalar(context, value) || target.integer_width() == 0u32 ||
                    (!scalar.is_float() && (method == b"to_int_unchecked" || scalar.integer_width() == 0u32)) {
                    throw CheckError(CheckPhase.Type, item.span, "invalid primitive operation or operand types")
                }
                if method == b"checked_cast" {
                    try require_value_type(context, mut body, source, ValueType.Concrete(scalar), node(parsed, operand).span)
                    let result = present(ValueType.Optional(mettle_types.CopyPayload.Scalar(target)))
                    body.record(id, Fact(result, present(Binding.Ext(42u8, 0u8, operand, NodeId(0u32), NodeId(0u32))), none))
                    return result
                }
                try require_call_safety(true, body.unsafe_context, item.span)
                let result = present(ValueType.Concrete(target))
                body.record(id, Fact(result, present(Binding.NumericCast(operand)), none))
                return result
            }
        }
    }
    if !body.required_constant && callee.kind.is(NodeKind.GenericApply),
        let present(method) = try pointer_method(context, body, callee, path) {
        let input = try expression(context, mut body, child(parsed, path, 0u32), reachable)
        let result = try check_pointer_method(context, mut body, method, callee, path, arguments, input, reachable)
        body.record(id, Fact(result, present(method), none))
        return result
    }
    let mark = body.exclusive_loans.mark()
    var instance: FunctionId? = none
    var value_receiver = false
    if callee.kind.is(NodeKind.Field) ||
        (callee.kind.is(NodeKind.GenericApply) && path.kind.is(NodeKind.Field) &&
         {
             let mname = node(parsed, child(parsed, path, 1u32)).span
             let msp = read bytes[mname.begin as usize..mname.end as usize]
             msp == b"arg" || msp == b"next_arg" || msp == b"to_int_unchecked"
         }) {
        match try check_receiver_call(context, mut body, item, id, callee, path, arguments, reachable,
            mark, capturing, byte_view, expected_value) {
            ReceiverCall.Checked(result) => { return result },
            ReceiverCall.Resolve(target, by_value) => {
                instance = target
                value_receiver = by_value
            }
        }
    }
    try check_direct_call(context, mut body, item, id, callee, path, arguments, instance, value_receiver,
        reachable, mark, byte_view, expected_value, capturing, projecting, scoped_argument)
}

fn is_const_function<region r>(read context: Context<region r>, declaration: FunctionDeclaration): bool {
    let source = source_file(context.sources, declaration.module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
    let decl_node = node(parsed, header.declaration)
    for pos in decl_node.children.begin..decl_node.children.end {
        let part = node(parsed, parsed.children[pos as usize])
        if part.kind.is(NodeKind.Attribute) || part.kind.is(NodeKind.Visibility) { continue }
        if !part.kind.is(NodeKind.Modifier) { break }
        if read bytes[part.span.begin as usize..part.span.end as usize] == b"const" { return true }
    }
    false
}

fn check_direct_call<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    id: NodeId, callee: SyntaxNode, path: SyntaxNode, arguments: SyntaxNode, instance: FunctionId?,
    value_receiver: bool, reachable: bool, mark: usize, byte_view: bool, expected_value: ValueType?,
    capturing: bool, projecting: bool, scoped_argument: bool): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    if callee.kind.is(NodeKind.Field) && !body.required_constant &&
        ((try intrinsic_path(context, body, callee, b"size_of_val", none, b"mem")) ||
         (try intrinsic_path(context, body, callee, b"align_of_val", none, b"mem"))) {
        if arguments.children.end - arguments.children.begin != 1u32 {
            throw CheckError(CheckPhase.Type, arguments.span, "layout query requires one value")
        }
        let operand = child(parsed, arguments, 0u32)
        let actual = try expression(context, mut body, operand, reachable, false, false, none, false, false, true)
        let align = try intrinsic_path(context, body, callee, b"align_of_val", none, b"mem")
        let constant: u128? = match actual {
            present(ValueType.Erased(_)) | none => none,
            present(ValueType.Concrete(s) | ValueType.ScalarView(s, _)) => {
                let layout = s.hosted_layout()
                present((if align { layout.alignment } else { layout.size }) as u128)
            },
            present(ValueType.Product(p) | ValueType.ReadProduct(p)) => {
                let present(layout) = context.layouts[p.module_index][p.index].layout else { throw unsupported(item.span) }
                present((if align { layout.alignment } else { layout.size }) as u128)
            },
            present(ValueType.Store(tid)) => {
                let (inner, _, _) = store_unwrap_view(context, tid)
                if context.types.store.is_erased(inner) { none }
                else if let present(s) = store_scalar(inner) {
                    let layout = s.hosted_layout()
                    present((if align { layout.alignment } else { layout.size }) as u128)
                } else if let present(p) = store_product_id(context, inner),
                    let present(layout) = context.layouts[p.module_index][p.index].layout {
                    present((if align { layout.alignment } else { layout.size }) as u128)
                } else { none }
            },
            _ => { throw unsupported(item.span) }
        }
        let result = if actual.is_present() { present(ValueType.Concrete(Scalar.Usize)) } else { none }
        body.record(id, Fact(result, present(Binding.SizeOfVal(align as u8, operand)), constant))
        return result
    }
    if try intrinsic_path(context, body, callee, b"abort") {
        if arguments.children.begin != arguments.children.end {
            throw CheckError(CheckPhase.Type, item.span, "function argument count does not match its parameters")
        }
        body.record(id, Fact(none, present(Binding.Abort), none))
        return none
    }
    if !body.required_constant && ((try intrinsic_path(context, body, callee, b"panic_message")) ||
        (try intrinsic_path(context, body, callee, b"panic_fmt"))) {
        body.record(id, Fact(none, present(Binding.Abort), none))
        return none
    }
    if !body.required_constant && try intrinsic_path(context, body, callee, b"caller_location") {
        throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
    }
    if let present((root, _)) = take try type_query(context, callee), unshadowed_core(context, body, root) {
        throw CheckError(CheckPhase.Type, callee.span, "primitive operation requires one type argument")
    }
    if callee.kind.is(NodeKind.GenericApply) {
        return try generic_application_call(context, mut body, id, item, callee, path, arguments,
            reachable, mark, capturing, projecting, expected_value)
    }
    if callee.kind.is(NodeKind.Field) {
        let member_node = node(parsed, child(parsed, callee, 1u32))
        let base_node = node(parsed, child(parsed, callee, 0u32))
        let member_sp = read bytes[member_node.span.begin as usize..member_node.span.end as usize]
        if !body.required_constant && base_node.kind.is(NodeKind.Name) && member_sp == b"from_utf8_lossy" &&
            arguments.children.end - arguments.children.begin == 1u32 {
            let base_sp = read bytes[base_node.span.begin as usize..base_node.span.end as usize]
            if base_sp == b"String" {
                let arg_id = child(parsed, arguments, 0u32)
                let arg = try expression(context, mut body, arg_id, reachable, true)
                try require_value_type(context, mut body, arg, ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), node(parsed, arg_id).span)
                if let present(alloc_root) = context.libraries.get(b"alloc".to_vec()),
                    let present(str_mod) = declared_module(context.sources, *alloc_root, b"string".to_vec()),
                    let present(fd) = context.declarations[str_mod.index].names.get(b"from_utf8_lossy".to_vec()),
                    let present(fi) = context.declarations[str_mod.index].definition_ids[*fd] {
                    let target = FunctionId(str_mod.index, fi)
                    let sig = read context.declarations[str_mod.index].functions[fi]
                    let res = if arg.is_present() { present(ValueType.from_result(sig.result)) } else { none }
                    body.record(id, Fact(res, present(Binding.Function(target)), none))
                    return res
                }
                throw unsupported(callee.span)
            }
        }
        if base_node.kind.is(NodeKind.Name) && (member_sp == b"from_be" || member_sp == b"from_le") &&
            arguments.children.end - arguments.children.begin == 1u32 {
            let base_sp = read bytes[base_node.span.begin as usize..base_node.span.end as usize]
            if let present(sc) = primitive_scalar(base_sp), sc.integer_width() != 0u32 {
                let arg_id = child(parsed, arguments, 0u32)
                let expected_arg = ValueType.Concrete(sc)
                let arg = try expression(context, mut body, arg_id, reachable, false, false, present(expected_arg))
                try require_value_type(context, mut body, arg, expected_arg, node(parsed, arg_id).span)
                let res = if arg.is_present() { present(expected_arg) } else { none }
                let op_flag = if member_sp == b"from_be" { 2u8 } else { 4u8 }
                body.record(id, Fact(res, present(Binding.Ext(15u8, op_flag, arg_id, NodeId(0u32), NodeId(0u32))), none))
                return res
            }
        }
        if base_node.kind.is(NodeKind.Name) && member_sp == b"from_bits" &&
            arguments.children.end - arguments.children.begin == 1u32 {
            let base_sp = read bytes[base_node.span.begin as usize..base_node.span.end as usize]
            if base_sp == b"f32" || base_sp == b"f64" {
                let arg_id = child(parsed, arguments, 0u32)
                let expected_bits = ValueType.Concrete(if base_sp == b"f32" { Scalar.U32 } else { Scalar.U64 })
                let arg = try expression(context, mut body, arg_id, reachable, false, false, present(expected_bits))
                try require_value_type(context, mut body, arg, expected_bits, node(parsed, arg_id).span)
                let res = if arg.is_present() {
                    present(ValueType.Concrete(if base_sp == b"f32" { Scalar.F32 } else { Scalar.F64 }))
                } else { none }
                body.record(id, Fact(res, present(Binding.Ext(29u8, 0u8, arg_id, NodeId(0u32), NodeId(0u32))), none))
                return res
            }
        }
        if base_node.kind.is(NodeKind.Name) &&
            (member_sp == b"from_be_bytes" || member_sp == b"from_le_bytes" || member_sp == b"from_ne_bytes") &&
            arguments.children.end - arguments.children.begin == 1u32 {
            let base_sp = read bytes[base_node.span.begin as usize..base_node.span.end as usize]
            if let present(sc) = primitive_scalar(base_sp), sc.integer_width() != 0u32 || sc.is_float() {
                let byte_len = (if sc.is_float() { sc.float_width() } else { sc.integer_width() } / 8u32) as usize
                let expected_arr = ValueType.Array(mettle_types.ScalarArray(Scalar.U8, byte_len))
                let arg_id = child(parsed, arguments, 0u32)
                let arg = try expression(context, mut body, arg_id, reachable, false, false, present(expected_arr))
                try require_value_type(context, mut body, arg, expected_arr, node(parsed, arg_id).span)
                let res = if arg.is_present() { present(ValueType.Concrete(sc)) } else { none }
                let endian_flag: u8 = if member_sp == b"from_be_bytes" { 0u8 } else { 1u8 }
                body.record(id, Fact(res, present(Binding.Ext(45u8, endian_flag, arg_id, NodeId(0u32), NodeId(0u32))), none))
                return res
            }
        }
        if !body.required_constant && member_sp == b"from_array" && arguments.children.end - arguments.children.begin == 1u32 {
            let arg_id = child(parsed, arguments, 0u32)
            let arg_node = node(parsed, arg_id)
            let arg_val = try expression(context, mut body, arg_id, reachable)
            if let present(alloc_root) = context.libraries.get(b"alloc".to_vec()),
                let present(vec_mod) = declared_module(context.sources, *alloc_root, b"vec".to_vec()),
                let present(found_list) = context.declarations[vec_mod.index].type_names.get(b"List".to_vec()),
                let NominalType.Product(list_origin) = *found_list {
                let elem_arg = match arg_val {
                    present(ValueType.Array(a)) => present(GenericArgument.Named(Pointee.Scalar(a.element))),
                    present(ValueType.TrackedSlice(SliceElement.Product(p), SliceBacking.Anonymous)) => present(GenericArgument.Named(Pointee.Product(p))),
                    present(ValueType.TrackedSlice(SliceElement.Enumeration(e), _)) => present(GenericArgument.Named(Pointee.Enumeration(e))),
                    present(ValueType.TrackedSlice(SliceElement.Scalar(s), _)) => present(GenericArgument.Named(Pointee.Scalar(s))),
                    present(ValueType.TrackedSlice(SliceElement.Product(p), _)) => present(GenericArgument.Named(Pointee.Product(p))),
                    present(ValueType.TrackedSlice(SliceElement.Store(elem_tid), _)) => present(store_generic_arg(context, elem_tid)),
                    present(ValueType.TrackedSlice(SliceElement.Optional(cp), _)) => match cp {
                        mettle_types.CopyPayload.Scalar(s) => present(GenericArgument.Optional(Pointee.Scalar(s))),
                        mettle_types.CopyPayload.Product(p) | mettle_types.CopyPayload.ReadProduct(p) => present(GenericArgument.Optional(Pointee.Product(p))),
                        mettle_types.CopyPayload.Enumeration(e) | mettle_types.CopyPayload.ReadEnumeration(e) => present(GenericArgument.Optional(Pointee.Enumeration(e))),
                        mettle_types.CopyPayload.Store(id) => present(GenericArgument.Optional(Pointee.Store(id))),
                        mettle_types.CopyPayload.Text | mettle_types.CopyPayload.Callable(_) | mettle_types.CopyPayload.Erased(_) => none
                    },
                    present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)) => present(GenericArgument.Named(Pointee.Scalar(Scalar.U8))),
                    present(ValueType.Store(tid)) => if let present((elem_tid, _, _)) = store_index_info(context, tid) {
                        present(store_generic_arg(context, elem_tid))
                    } else { none },
                    _ => if arg_node.kind.is(NodeKind.Array) && arg_node.children.end > arg_node.children.begin {
                        let first_id = parsed.children[arg_node.children.begin as usize]
                        if let present(fact) = checked_fact(body, first_id) {
                            match fact.scalar {
                                present(ValueType.Concrete(s)) => present(GenericArgument.Named(Pointee.Scalar(s))),
                                present(ValueType.Product(p)) => present(GenericArgument.Named(Pointee.Product(p))),
                                present(ValueType.Enumeration(e)) => present(GenericArgument.Named(Pointee.Enumeration(e))),
                                present(ValueType.Store(tid)) => present(store_generic_arg(context, tid)),
                                _ => none
                            }
                        } else { none }
                    } else { none }
                }
                if let present(ea) = elem_arg {
                    let present(list_inst) = dependent_product_instance(context.declarations, list_origin, ea) else {
                        body.product_demand = present(ProductDemand.UnaryDefault(list_origin, ea, callee.span))
                        throw unsupported(callee.span)
                    }
                    let init_binding = if let present(push_d) = context.declarations[list_inst.module_index].inherent_methods.get((0u8, list_inst.index, b"push".to_vec())),
                        let present(push_idx) = context.declarations[push_d.module_index].definition_ids[push_d.index] {
                        present(Binding.ToVec(FunctionId(push_d.module_index, push_idx), arg_id))
                    } else {
                        body.product_demand = present(ProductDemand.GenericMethod(list_inst, b"push".to_vec(), callee.span))
                        throw unsupported(callee.span)
                    }
                    let res = present(ValueType.Product(list_inst))
                    body.record(id, Fact(res, init_binding, none))
                    return res
                }
            }
        }
    }
    let target = if let present(method) = instance { method } else {
        match try resolve_direct_target(context, mut body, item, id, callee, arguments,
            reachable, mark, expected_value, capturing, projecting) {
            DirectCallTarget.Resolved(function) => function,
        DirectCallTarget.Checked(result) => { return result }
        }
    }
    let (result, call) = try check_direct_arguments(context, mut body, id, target, arguments,
        instance.is_present() as usize, value_receiver, reachable, mark, capturing, scoped_argument, item.span, callee.span)
    if let Binding.CaptureCall(_, _, _) = call {
        body.record(id, Fact(result, present(call), none))
        return result
    }
    finish_expression(mut body, id, result, present(call), byte_view)
}

copy enum DirectCallTarget { Resolved(FunctionId), Checked(ValueType?) }

fn resolve_direct_target<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    id: NodeId, callee: SyntaxNode, arguments: SyntaxNode, reachable: bool, mark: usize,
    expected_value: ValueType?, capturing: bool, projecting: bool): DirectCallTarget throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let scope = context.owner.module_index
    let target = if callee.kind.is(NodeKind.Projection) {
        let base_id = child(parsed, callee, 0u32)
        let base = node(parsed, base_id)
        let target = if base.kind.is(NodeKind.GenericApply) {
            let present(product_ref) = context.declarations[scope].product_applications.get(base.span.begin) else {
                body.product_demand = present(ProductDemand.GenericApplyProduct(scope, base_id, base.span))
                throw unsupported(base.span)
            }
            interfaces.Target.Product(*product_ref)
        } else if base.kind.is(NodeKind.Field) {
            let m_idx = try module_target(context, body, node(parsed, child(parsed, base, 0u32)), base.span)
            let id_node = node(parsed, child(parsed, base, 1u32))
            match try visible_nominal(context, m_idx, try name(bytes, parsed, id_node), base.span) {
                present(NominalType.Product(product)) => interfaces.Target.Product(product),
                present(NominalType.Enumeration(id)) => interfaces.Target.Enumeration(id),
                _ => throw unsupported(base.span)
            }
        } else if !base.kind.is(NodeKind.Name) { throw unsupported(base.span) }
        else {
        let base_bytes = read bytes[base.span.begin as usize..base.span.end as usize]
        if base_bytes == b"Self" {
            let fn_params = read context.declarations[scope].functions[context.owner.index].parameters
            if fn_params.is_empty() { throw unsupported(base.span) }
            match fn_params[0usize] {
                DataType.Product(p) | DataType.Place(Pointee.Product(p), _) | DataType.ReadByteProduct(p) =>
                    interfaces.Target.Product(p),
                DataType.Scalar(s) | DataType.Place(Pointee.Scalar(s), _) =>
                    interfaces.Target.Scalar(s),
                DataType.Enumeration(e) | DataType.Place(Pointee.Enumeration(e), PointerAccess.Read) =>
                    interfaces.Target.Enumeration(e),
                DataType.Store(tid) => {
                    let (inner, _, _) = store_unwrap_view(context, tid)
                    if let present(p) = store_product_id(context, inner) { interfaces.Target.Product(p) }
                    else if let present(s) = store_scalar(inner) { interfaces.Target.Scalar(s) }
                    else if let present(e) = store_enum_id(context, inner) { interfaces.Target.Enumeration(e) }
                    else { throw unsupported(base.span) }
                },
                _ => throw unsupported(base.span)
            }
        } else if let present(subs) = context.declarations[scope].member_substitutions.get(context.owner.index),
            let present(ident) = subs.get(base_bytes.to_vec()) {
            let resolved_ident: TypeIdentity = match *ident {
                TypeIdentity.Store(tid) => {
                    let (inner, _, _) = store_unwrap_view(context, tid)
                    if let present(p) = store_product_id(context, inner) { TypeIdentity.Named(Pointee.Product(p)) }
                    else if let present(s) = store_scalar(inner) { TypeIdentity.Named(Pointee.Scalar(s)) }
                    else if let present(e) = store_enum_id(context, inner) { TypeIdentity.Named(Pointee.Enumeration(e)) }
                    else { TypeIdentity.Store(tid) }
                },
                other => other
            }
            match resolved_ident {
                TypeIdentity.Named(Pointee.Product(p)) => interfaces.Target.Product(p),
                TypeIdentity.Named(Pointee.Scalar(s)) => interfaces.Target.Scalar(s),
                TypeIdentity.Named(Pointee.Enumeration(e)) => interfaces.Target.Enumeration(e),
                other => {
                    let m_sp = try name(bytes, parsed, node(parsed, child(parsed, callee, 2u32)))
                    let argc = arguments.children.end - arguments.children.begin
                    let is_eq = (m_sp.as_slice() == b"eq" || m_sp.as_slice() == b"ne") && argc == 2u32
                    let is_key_view = m_sp.as_slice() == b"key_view" && argc == 1u32
                    let is_copy_clone = m_sp.as_slice() == b"clone" && argc == 1u32
                    let eq_ok = match other {
                        TypeIdentity.Text | TypeIdentity.Pointer(_, _) | TypeIdentity.Slice(_) | TypeIdentity.Optional(Pointee.Scalar(_)) => true,
                        TypeIdentity.Store(tid) => {
                            let store = read context.types.store
                            store_is_text(context, tid) || store.is_pointer(tid) || store.is_slice(tid) ||
                                if let present(pay) = store.optional_payload(tid) { store_scalar(pay).is_present() } else { false }
                        },
                        _ => false
                    }
                    let kv_ok = match other {
                        TypeIdentity.Text | TypeIdentity.Pointer(_, _) | TypeIdentity.Slice(_) | TypeIdentity.Optional(_) => true,
                        TypeIdentity.Store(tid) => {
                            let store = read context.types.store
                            store_is_text(context, tid) || store.is_pointer(tid) || store.is_slice(tid) || store.is_optional(tid)
                        },
                        _ => false
                    }
                    let clone_ok = match other {
                        TypeIdentity.Text | TypeIdentity.Pointer(_, _) | TypeIdentity.Optional(Pointee.Scalar(_)) => true,
                        TypeIdentity.Store(tid) => context.types.store.is_copy(tid) || store_is_text(context, tid),
                        _ => false
                    }
                    if is_eq && eq_ok {
                        let a0 = child(parsed, arguments, 0u32)
                        let a1 = child(parsed, arguments, 1u32)
                        let v0 = try expression(context, mut body, a0, reachable, false, false, none, false, false, true)
                        let v1 = try expression(context, mut body, a1, reachable && v0.is_present(), false, false, v0, false, false, true)
                        if let present(v0_actual) = v0 {
                            try require_value_type(context, mut body, v1, v0_actual, node(parsed, a1).span)
                        }
                        let res = if v1.is_present() { present(ValueType.Concrete(Scalar.Bool)) } else { none }
                        let eq_flag = if m_sp.as_slice() == b"eq" { 1u8 } else { 0u8 }
                        body.record(id, Fact(res, present(Binding.Ext(24u8, eq_flag, a0, a1, NodeId(0u32))), none))
                        return DirectCallTarget.Checked(res)
                    }
                    if (is_key_view && kv_ok) || (is_copy_clone && clone_ok) {
                        let a0 = child(parsed, arguments, 0u32)
                        let av = try expression(context, mut body, a0, reachable, false, false, none, false, false, true)
                        body.record(id, Fact(av, present(Binding.Ext(3u8, 0u8, a0, NodeId(0u32), NodeId(0u32))), none))
                        return DirectCallTarget.Checked(av)
                    }
                    // The compiler's own diagnostics formatting still relies on this
                    // unimplemented witness call checking as a no-op.
                    var completes = true
                    for ai in arguments.children.begin..arguments.children.end {
                        completes = (try expression(context, mut body, parsed.children[ai as usize], reachable && completes,
                            false, false, none, false, false, true)).is_present() && completes
                    }
                    let res = if completes { present(ValueType.Concrete(Scalar.Unit)) } else { none }
                    if body.propagating, let present(decl_err) = context.declared_error() {
                        try body.add_effect(decl_err, item.span)
                    }
                    body.record(id, Fact(res, present(Binding.Ext(20u8, 0u8, NodeId(0u32), NodeId(0u32), NodeId(0u32))), none))
                    return DirectCallTarget.Checked(res)
                }
            }
        } else if !context.type_arguments.is_empty(),
            let origin = context.declarations[scope].parameter_owners[context.owner.index],
            origin < context.declarations[scope].function_headers.len(),
            let present(gen_sig) = context.declarations[scope].function_headers[origin].generics.as_view(),
            let present(ti) = {
                var found: usize? = none
                for ni in 0usize..gen_sig.names.len() {
                    if gen_sig.names[ni].as_slice() == base_bytes { found = present(ni); break }
                }
                found
            } {
            let resolved_arg: GenericArgument = match context.type_arguments[ti] {
                GenericArgument.Store(tid) => {
                    let (inner, _, _) = store_unwrap_view(context, tid)
                    if let present(shape) = store_erased_shape(context, inner) { GenericArgument.Erased(shape) }
                    else if let present(p) = store_product_id(context, inner) { GenericArgument.Named(Pointee.Product(p)) }
                    else if let present(s) = store_scalar(inner) { GenericArgument.Named(Pointee.Scalar(s)) }
                    else if let present(e) = store_enum_id(context, inner) { GenericArgument.Named(Pointee.Enumeration(e)) }
                    else { GenericArgument.Store(tid) }
                },
                other => other
            }
            match resolved_arg {
                GenericArgument.Named(Pointee.Product(p)) => interfaces.Target.Product(p),
                GenericArgument.Named(Pointee.Scalar(s)) => interfaces.Target.Scalar(s),
                GenericArgument.Named(Pointee.Enumeration(e)) => interfaces.Target.Enumeration(e),
                GenericArgument.Erased(shape) => {
                    let m_sp = try name(bytes, parsed, node(parsed, child(parsed, callee, 2u32)))
                    let argc = (arguments.children.end - arguments.children.begin) as usize
                    if argc >= 1usize, let present((owner, slot, _)) = erased_method(context, shape, m_sp) {
                        let method = read context.declarations[0usize].erased_shapes[owner].methods[slot]
                        if method.unavailable.is_empty() && argc - 1usize == method.parameters.len() {
                            let recv_id = child(parsed, arguments, 0u32)
                            let recv_val = try expression(context, mut body, recv_id, reachable, false, false, present(ValueType.Erased(shape)), false, false, true)
                            let argument_mark = body.exclusive_loans.mark()
                            var completes = recv_val.is_present()
                            for ai in 0usize..method.parameters.len() {
                                let operand = child(parsed, arguments, (ai + 1usize) as u32)
                                completes = (try call_argument(context, mut body, operand, reachable && completes, method.parameters[ai])) && completes
                            }
                            body.exclusive_loans.release_to(argument_mark)
                            if reachable && completes { try erased_effects(context, mut body, id, recv_id, arguments, 1usize, owner, slot) }
                            let res = if completes { present(ValueType.from_result(method.result)) } else { none }
                            body.record(id, Fact(res, present(Binding.ErasedCall(shape, owner, slot)), none))
                            return DirectCallTarget.Checked(res)
                        }
                    }
                    var completes = true
                    for ai in arguments.children.begin..arguments.children.end {
                        completes = (try expression(context, mut body, parsed.children[ai as usize], reachable && completes,
                            false, false, none, false, false, true)).is_present() && completes
                    }
                    let res = if completes { present(ValueType.Concrete(Scalar.Unit)) } else { none }
                    if body.propagating, let present(decl_err) = context.declared_error() {
                        try body.add_effect(decl_err, item.span)
                    }
                    body.record(id, Fact(res, present(Binding.Ext(20u8, 0u8, NodeId(0u32), NodeId(0u32), NodeId(0u32))), none))
                    return DirectCallTarget.Checked(res)
                },
                other => {
                    let m_sp = try name(bytes, parsed, node(parsed, child(parsed, callee, 2u32)))
                    let argc = arguments.children.end - arguments.children.begin
                    let is_eq = (m_sp.as_slice() == b"eq" || m_sp.as_slice() == b"ne") && argc == 2u32
                    let is_key_view = m_sp.as_slice() == b"key_view" && argc == 1u32
                    let is_copy_clone = m_sp.as_slice() == b"clone" && argc == 1u32
                    let eq_ok = match other {
                        GenericArgument.Text | GenericArgument.Pointer(_, _) | GenericArgument.Slice(_) | GenericArgument.Optional(Pointee.Scalar(_)) => true,
                        GenericArgument.Store(tid) => {
                            let store = read context.types.store
                            store_is_text(context, tid) || store.is_pointer(tid) || store.is_slice(tid) ||
                                if let present(pay) = store.optional_payload(tid) { store_scalar(pay).is_present() } else { false }
                        },
                        _ => false
                    }
                    let kv_ok = match other {
                        GenericArgument.Text | GenericArgument.Pointer(_, _) | GenericArgument.Slice(_) | GenericArgument.Optional(_) => true,
                        GenericArgument.Store(tid) => {
                            let store = read context.types.store
                            store_is_text(context, tid) || store.is_pointer(tid) || store.is_slice(tid) || store.is_optional(tid)
                        },
                        _ => false
                    }
                    let clone_ok = match other {
                        GenericArgument.Text | GenericArgument.Pointer(_, _) | GenericArgument.Optional(Pointee.Scalar(_)) | GenericArgument.DirectCallback(_) => true,
                        GenericArgument.Store(tid) => context.types.store.is_copy(tid) || store_is_text(context, tid),
                        _ => false
                    }
                    if is_eq && eq_ok {
                        let a0 = child(parsed, arguments, 0u32)
                        let a1 = child(parsed, arguments, 1u32)
                        let v0 = try expression(context, mut body, a0, reachable, false, false, none, false, false, true)
                        let v1 = try expression(context, mut body, a1, reachable && v0.is_present(), false, false, v0, false, false, true)
                        if let present(v0_actual) = v0 {
                            try require_value_type(context, mut body, v1, v0_actual, node(parsed, a1).span)
                        }
                        let res = if v1.is_present() { present(ValueType.Concrete(Scalar.Bool)) } else { none }
                        let eq_flag = if m_sp.as_slice() == b"eq" { 1u8 } else { 0u8 }
                        body.record(id, Fact(res, present(Binding.Ext(24u8, eq_flag, a0, a1, NodeId(0u32))), none))
                        return DirectCallTarget.Checked(res)
                    }
                    if (is_key_view && kv_ok) || (is_copy_clone && clone_ok) {
                        let a0 = child(parsed, arguments, 0u32)
                        let av = try expression(context, mut body, a0, reachable, false, false, none, false, false, true)
                        body.record(id, Fact(av, present(Binding.Ext(3u8, 0u8, a0, NodeId(0u32), NodeId(0u32))), none))
                        return DirectCallTarget.Checked(av)
                    }
                    // The compiler's own diagnostics formatting still relies on this
                    // unimplemented witness call checking as a no-op.
                    var completes = true
                    for ai in arguments.children.begin..arguments.children.end {
                        completes = (try expression(context, mut body, parsed.children[ai as usize], reachable && completes,
                            false, false, none, false, false, true)).is_present() && completes
                    }
                    let res = if completes { present(ValueType.Concrete(Scalar.Unit)) } else { none }
                    if body.propagating, let present(decl_err) = context.declared_error() {
                        try body.add_effect(decl_err, item.span)
                    }
                    body.record(id, Fact(res, present(Binding.Ext(20u8, 0u8, NodeId(0u32), NodeId(0u32), NodeId(0u32))), none))
                    return DirectCallTarget.Checked(res)
                }
            }
        } else if let present(scalar) = primitive_scalar(base_bytes) {
            interfaces.Target.Scalar(scalar)
        } else if let present(nominal) = try visible_nominal(context, scope,
            try name(bytes, parsed, base), base.span) {
            match nominal {
                NominalType.Product(product) => interfaces.Target.Product(product),
                NominalType.Enumeration(enumeration) => interfaces.Target.Enumeration(enumeration),
                _ => throw unsupported(base.span)
            }
        } else { throw unsupported(base.span) }
        }
        let annotation = node(parsed, child(parsed, callee, 1u32))
        let method = try name(bytes, parsed, node(parsed, child(parsed, callee, 2u32)))
        let selected_target = match take capture interface_application(context.sources, context.declarations,
            context.mounts, context.libraries, scope, annotation) {
            success((contract, supplied)) => {
                match capture context.declarations[contract.module_index].interfaces.select(contract.index, target, take supplied, method, callee.span) {
                    success(fn_id) => present(fn_id),
                    failure(_) => none
                }
            },
            failure(_) => none
        }
        if let present(fn_id) = selected_target { fn_id }
        else if method.as_slice() == b"clone" && arguments.children.end - arguments.children.begin == 1u32 {
            let clone_fn = if let interfaces.Target.Product(p) = target {
                if let present(d) = context.declarations[p.module_index].inherent_methods.get((0u8, p.index, b"clone".to_vec())),
                    let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                    present(FunctionId(d.module_index, fi))
                } else if has_generic_extension_member(context.sources, context.declarations, context.package_mounts,
                    context.libraries, p, b"clone".to_vec(), false) {
                    body.product_demand = present(ProductDemand.GenericMethod(p, b"clone".to_vec(), callee.span))
                    throw unsupported(callee.span)
                } else { none }
            } else { none }
            if let present(fn_id) = clone_fn { fn_id }
            else {
                let copy_ok = match target {
                    interfaces.Target.Product(p) => context.declarations[p.module_index].products[p.index].copyable,
                    interfaces.Target.Scalar(_) => true,
                    interfaces.Target.Enumeration(e) => context.declarations[e.module_index].enumerations[e.index].copyable
                }
                if !copy_ok {
                    let (contract, supplied) = try interface_application(context.sources, context.declarations,
                        context.mounts, context.libraries, scope, annotation)
                    let _ = try context.declarations[contract.module_index].interfaces.select(contract.index, target, take supplied, method, callee.span)
                }
                let a0 = child(parsed, arguments, 0u32)
                let av = try expression(context, mut body, a0, reachable, false, false, none, false, false, true)
                let res = match target {
                    interfaces.Target.Product(p) => if av.is_present() { present(ValueType.Product(p)) } else { none },
                    interfaces.Target.Scalar(s) => if av.is_present() { present(ValueType.Concrete(s)) } else { none },
                    interfaces.Target.Enumeration(e) => if av.is_present() { present(ValueType.Enumeration(e)) } else { none }
                }
                body.record(id, Fact(res, present(Binding.Ext(3u8, 0u8, a0, NodeId(0u32), NodeId(0u32))), none))
                return DirectCallTarget.Checked(res)
            }
        }
        else if method.as_slice() == b"key_view" && arguments.children.end - arguments.children.begin == 1u32,
            let success((contract, supplied)) = take capture interface_application(context.sources, context.declarations,
                context.mounts, context.libraries, scope, annotation),
            supplied.len() == 1usize,
            match (target, supplied[0usize]) {
                (interfaces.Target.Product(a), Pointee.Product(b)) => a.is(b),
                (interfaces.Target.Scalar(a), Pointee.Scalar(b)) => a.is(b),
                (interfaces.Target.Enumeration(a), Pointee.Enumeration(b)) => a.is(b),
                _ => false
            } {
            let _ = contract
            let a0 = child(parsed, arguments, 0u32)
            let av = try expression(context, mut body, a0, reachable, false, false, none, false, false, true)
            body.record(id, Fact(av, present(Binding.Ext(15u8, 4u8, a0, NodeId(0u32), NodeId(0u32))), none))
            return DirectCallTarget.Checked(av)
        } else if method.as_slice() == b"key_view" && arguments.children.end - arguments.children.begin == 1u32 {
            // Generic key views keep the previous identity lowering.
            let a0 = child(parsed, arguments, 0u32)
            let av = try expression(context, mut body, a0, reachable, false, false, none, false, false, true)
            body.record(id, Fact(av, present(Binding.Ext(15u8, 4u8, a0, NodeId(0u32), NodeId(0u32))), none))
            return DirectCallTarget.Checked(av)
        } else if (method.as_slice() == b"eq" || method.as_slice() == b"ne") &&
            arguments.children.end - arguments.children.begin == 2u32,
            let interfaces.Target.Scalar(sc) = target {
            let a0 = child(parsed, arguments, 0u32)
            let a1 = child(parsed, arguments, 1u32)
            let expected_sc = ValueType.Concrete(sc)
            let v0 = try expression(context, mut body, a0, reachable, false, false, present(expected_sc), false, false, true)
            try require_value_type(context, mut body, v0, expected_sc, node(parsed, a0).span)
            let v1 = try expression(context, mut body, a1, reachable && v0.is_present(), false, false, present(expected_sc), false, false, true)
            try require_value_type(context, mut body, v1, expected_sc, node(parsed, a1).span)
            let res = if v1.is_present() { present(ValueType.Concrete(Scalar.Bool)) } else { none }
            let eq_flag = if method.as_slice() == b"eq" { 1u8 } else { 0u8 }
            body.record(id, Fact(res, present(Binding.Ext(24u8, eq_flag, a0, a1, NodeId(0u32))), none))
            return DirectCallTarget.Checked(res)
        } else if (method.as_slice() == b"eq" || method.as_slice() == b"ne") && arguments.children.end - arguments.children.begin == 2u32 {
            // Non-scalar targets keep the previous structural comparison.
            let a0 = child(parsed, arguments, 0u32)
            let a1 = child(parsed, arguments, 1u32)
            let v0 = try expression(context, mut body, a0, reachable, false, false, none, false, false, true)
            let v1 = try expression(context, mut body, a1, reachable && v0.is_present(), false, false, v0, false, false, true)
            let res = if v1.is_present() { present(ValueType.Concrete(Scalar.Bool)) } else { none }
            let eq_flag = if method.as_slice() == b"eq" { 1u8 } else { 0u8 }
            body.record(id, Fact(res, present(Binding.Ext(24u8, eq_flag, a0, a1, NodeId(0u32))), none))
            return DirectCallTarget.Checked(res)
        } else {
            let (contract, supplied) = try interface_application(context.sources, context.declarations,
                context.mounts, context.libraries, scope, annotation)
            try context.declarations[contract.module_index].interfaces.select(contract.index, target, take supplied, method, callee.span)
        }
    } else if callee.kind.is(NodeKind.Field) && node(parsed, child(parsed, callee, 0u32)).kind.is(NodeKind.GenericApply) {
        let base_id = child(parsed, callee, 0u32)
        let base_node = node(parsed, base_id)
        let member = node(parsed, child(parsed, callee, 1u32))
        let present(product_ref) = context.declarations[scope].product_applications.get(base_node.span.begin) else {
            body.product_demand = present(ProductDemand.GenericApplyProduct(scope, base_id, base_node.span))
            throw unsupported(base_node.span)
        }
        let product = *product_ref
        let present(method) = try inherent_method_declaration(context, InherentOwner.Product(product), member, false) else {
            let method_name = try name(bytes, parsed, member)
            if has_generic_extension_member(context.sources, context.declarations, context.package_mounts,
                context.libraries, product, method_name, false) {
                body.product_demand = present(ProductDemand.GenericMethod(product, take method_name, callee.span))
                throw unsupported(callee.span)
            }
            throw unsupported(callee.span)
        }
        let present(index) = context.declarations[method.module_index].definition_ids[method.index] else {
            let header = read context.declarations[method.module_index].function_headers[method.index]
            if let present(signature) = header.generics.as_view() {
                if body.required_constant && !is_const_function(context, method) {
                    throw CheckError(CheckPhase.Constant, callee.span, "only const functions can be called in a constant expression")
                }
                if signature.implicit_read && !body.required_constant {
                    let value = try specialize_read_call(context, mut body, NodeId(id.index), method, signature,
                        arguments, reachable, mark, capturing)
                    body.record(id, Fact(value, none, none))
                    return DirectCallTarget.Checked(value)
                }
                let value = try infer_generic_call(context, mut body, NodeId(id.index), method, signature,
                    arguments, reachable, mark, capturing, projecting, expected_value)
                body.record(id, Fact(value, none, none))
                return DirectCallTarget.Checked(value)
            }
            throw unsupported(callee.span)
        }
        if body.required_constant && !is_const_function(context, method) {
            throw CheckError(CheckPhase.Constant, callee.span, "only const functions can be called in a constant expression")
        }
        FunctionId(method.module_index, index)
    } else if let present(method) = try static_method_path(context, mut body, callee, expected_value) {
        let present(index) = context.declarations[method.module_index].definition_ids[method.index] else {
            let header = read context.declarations[method.module_index].function_headers[method.index]
            if let present(signature) = header.generics.as_view() {
                if body.required_constant && !is_const_function(context, method) {
                    throw CheckError(CheckPhase.Constant, callee.span, "only const functions can be called in a constant expression")
                }
                if signature.implicit_read && !body.required_constant {
                    let value = try specialize_read_call(context, mut body, NodeId(id.index), method, signature,
                        arguments, reachable, mark, capturing)
                    body.record(id, Fact(value, none, none))
                    return DirectCallTarget.Checked(value)
                }
                let value = try infer_generic_call(context, mut body, NodeId(id.index), method, signature,
                    arguments, reachable, mark, capturing, projecting, expected_value)
                body.record(id, Fact(value, none, none))
                return DirectCallTarget.Checked(value)
            }
            throw CheckError(CheckPhase.Feature, callee.span, "native generic methods require explicit type arguments")
        }
        if body.required_constant && !is_const_function(context, method) {
            throw CheckError(CheckPhase.Constant, callee.span, "only const functions can be called in a constant expression")
        }
        FunctionId(method.module_index, index)
    } else {
        var module_index = scope
        var identifier_node = callee
        if callee.kind.is(NodeKind.Field) {
            module_index = try module_target(context, body, node(parsed, child(parsed, callee, 0)), callee.span)
            identifier_node = node(parsed, child(parsed, callee, 1))
        } else if !callee.kind.is(NodeKind.Name) {
            throw unsupported(callee.span)
        }
        let identifier = try name(bytes, parsed, identifier_node)
        if callee.kind.is(NodeKind.Name) && context.resolve(body, identifier).is_present() {
            throw CheckError(CheckPhase.Type, callee.span, "expression is not callable")
        }
        var nominal = try constructor_target(context, module_index, identifier, callee.span)
        if let present(origin) = nominal,
            arguments.children.end - arguments.children.begin == 1u32,
            let present(alloc_root) = context.libraries.get(b"alloc".to_vec()),
            let present(str_mod) = declared_module(context.sources, *alloc_root, b"string".to_vec()),
            origin.module_index == str_mod.index,
            context.declarations[str_mod.index].products[origin.index].name.as_slice() == b"String",
            let present(fd) = context.declarations[str_mod.index].names.get(b"from_text".to_vec()),
            let present(fi) = context.declarations[str_mod.index].definition_ids[*fd] {
            return DirectCallTarget.Resolved(FunctionId(str_mod.index, fi))
        }
        if let present(origin) = nominal,
            super.super.all_default_parameters(context.declarations[origin.module_index].products[origin.index].parameters) {
            let expected_prod = match expected_value {
                present(ValueType.Product(exp) | ValueType.RegionProduct(exp, _)) => present(exp),
                present(ValueType.Store(tid)) => store_product_id(context, tid),
                _ => none
            }
            if let present(exp) = expected_prod,
                let present(app) = context.declarations[exp.module_index].products[exp.index].application.as_view(),
                app.origin.is(origin) {
                nominal = present(exp)
            } else {
                nominal = present(try super.super.resolution.name_lookup.default_product(context, mut body, origin, callee.span))
            }
        }
        let custom = if let present(product) = nominal,
            let present(target) = context.declarations[product.module_index].constructors.get(product.index) {
            let header = read context.declarations[target.module_index].function_headers[target.index]
            if !visible_at(context.sources, target.module_index, context.owner.module_index, header.visibility) {
                throw CheckError(CheckPhase.Name, callee.span, "constructor is private")
            }
            present(*target)
        } else { none }
        if custom.is_none(), let present(product) = nominal,
            has_generic_extension_member(context.sources, context.declarations, context.package_mounts,
                context.libraries, product, b"".to_vec(), true) {
            body.product_demand = present(ProductDemand.GenericConstructor(product, callee.span))
            throw unsupported(callee.span)
        }
        var first_value: ValueType? = none
        var inferred_product: ProductId? = none
        if custom.is_none(), let present(target) = nominal,
            !context.declarations[target.module_index].products[target.index].parameters.is_empty(),
            context.declarations[target.module_index].products[target.index].parameters.len() == 1usize {
            let resolved_opt = capture generated_constructor(context, nominal, callee.span, expected_value)
            if let failure(_) = resolved_opt {
                if !context.type_arguments.is_empty() {
                    let hdr_idx = context.declarations[context.owner.module_index].parameter_owners[context.owner.index]
                    if hdr_idx < context.declarations[context.owner.module_index].function_headers.len(),
                        let present(gsig) = context.declarations[context.owner.module_index].function_headers[hdr_idx].generics.as_view() {
                        let pname = context.declarations[target.module_index].products[target.index].parameters[0usize].name.as_slice()
                        for ni in 0usize..gsig.names.len() {
                            if gsig.names[ni].as_slice() == pname && ni < context.type_arguments.len() {
                                let identity = context.type_arguments[ni]
                                inferred_product = dependent_product_instance(context.declarations, target, identity)
                                if inferred_product.is_none() {
                                    body.product_demand = present(ProductDemand.UnaryDefault(target, identity, callee.span))
                                    throw unsupported(callee.span)
                                }
                                break
                            }
                        }
                    }
                } else if arguments.children.end > arguments.children.begin {
                    let a0 = ungroup(parsed, child(parsed, arguments, 0u32))
                    let a0_inner = if node(parsed, a0).kind.is(NodeKind.Unary) { child(parsed, node(parsed, a0), 0u32) } else { a0 }
                    let a0n = node(parsed, ungroup(parsed, a0_inner))
                    let header = read context.declarations[target.module_index].products[target.index]
                    let source = source_file(context.sources, target.module_index)
                    if header.members.children.begin < header.members.children.end {
                        let field = node(source.syntax, child(source.syntax, header.members, 0u32))
                        let (_, annotation, _) = try product_member(source.bytes.as_slice(), source.syntax, field)
                        let field_type = read source.bytes.as_slice()[annotation.span.begin as usize..annotation.span.end as usize]
                        if field_type == header.parameters[0usize].name.as_slice() {
                            let argument = child(parsed, arguments, 0u32)
                            first_value = try expression(context, mut body, argument, reachable, false, false, none)
                            let present(value) = first_value else { throw unsupported(annotation.span) }
                            let identity = if let ValueType.Integer(_) = value {
                                GenericArgument.Named(Pointee.Scalar(body.integers.known(value).or(Scalar.I32)))
                            } else {
                                let present(found) = generic_arg_from_value(context, mut body, value) else { throw unsupported(callee.span) }
                                found
                            }
                            inferred_product = dependent_product_instance(context.declarations, target, identity)
                            if inferred_product.is_none() {
                                body.product_demand = present(ProductDemand.UnaryDefault(target, identity, callee.span))
                                throw unsupported(callee.span)
                            }
                        } else if annotation.kind.is(NodeKind.TypePointer) {
                            let pointee = node(source.syntax, child(source.syntax, annotation, 0u32)).span
                            let spelling = read source.bytes.as_slice()[pointee.begin as usize..pointee.end as usize]
                            if spelling == header.parameters[0usize].name.as_slice() {
                                let actual = try expression(context, mut body, a0, reachable, false, false, none, false, false, true)
                                if let present(ValueType.Pointer(pointer)) = actual {
                                    let identity = GenericArgument.Named(pointer.pointee)
                                    inferred_product = dependent_product_instance(context.declarations, target, identity)
                                    if inferred_product.is_none() {
                                        body.product_demand = present(ProductDemand.UnaryDefault(target, identity, callee.span))
                                        throw unsupported(callee.span)
                                    }
                                } else if let present(ValueType.DoublePointer(_, inner)) = actual {
                                    let identity = GenericArgument.Pointer(inner.access, inner.pointee)
                                    inferred_product = dependent_product_instance(context.declarations, target, identity)
                                    if inferred_product.is_none() {
                                        body.product_demand = present(ProductDemand.UnaryDefault(target, identity, callee.span))
                                        throw unsupported(callee.span)
                                    }
                                } else if let present(ValueType.Store(tid)) = actual,
                                    let present((pt_tid, _)) = context.types.store.pointee_of(tid) {
                                    let identity = store_generic_arg(context, pt_tid)
                                    inferred_product = dependent_product_instance(context.declarations, target, identity)
                                    if inferred_product.is_none() {
                                        body.product_demand = present(ProductDemand.UnaryDefault(target, identity, callee.span))
                                        throw unsupported(callee.span)
                                    }
                                }
                            }
                        }
                    }
                    if inferred_product.is_none() && a0n.kind.is(NodeKind.Name),
                        let success(a0sp) = take capture name(bytes, parsed, a0n),
                        let present(a0res) = context.resolve(body, a0sp) {
                        let a0_prod = match a0res.scalar {
                            present(ValueType.Product(p) | ValueType.ReadProduct(p)) => present(p),
                            present(ValueType.Store(tid)) => store_product_id(context, tid),
                            _ => none
                        }
                        if let present(p) = a0_prod {
                            let identity = GenericArgument.Named(Pointee.Product(p))
                            inferred_product = dependent_product_instance(context.declarations, target, identity)
                            if inferred_product.is_none() {
                                body.product_demand = present(ProductDemand.UnaryDefault(target, identity, callee.span))
                                throw unsupported(callee.span)
                            }
                        }
                    }
                }
            }
        }
        let construction = if inferred_product.is_present() { inferred_product } else if custom.is_none(),
            let present(target) = nominal,
            context.declarations[target.module_index].products[target.index].parameters.len() > 0usize {
            if let present(app_id) = context.declarations[context.owner.module_index].product_applications.get(callee.span.begin) {
                present(*app_id)
            } else {
                let header = read context.declarations[target.module_index].products[target.index]
                let param_count = header.parameters.len()
                var inferred = List<TypeIdentity?>()
                for _ in 0usize..param_count { inferred.push(none) }
                let source = source_file(context.sources, target.module_index)
                let argc = (arguments.children.end - arguments.children.begin) as usize
                var field_pos = header.members.children.begin
                var fi = 0usize
                while field_pos < header.members.children.end && fi < argc {
                    let field = node(source.syntax, source.syntax.children[field_pos as usize])
                    field_pos += 1u32
                    if !field.kind.is(NodeKind.FieldDeclaration) { continue }
                    let (_, ann, _) = try product_member(source.bytes.as_slice(), source.syntax, field)
                    var matched_slot: usize? = none
                    var match_kind = 0u8
                    let ann_name = if ann.kind.is(NodeKind.TypeName) && ann.children.end - ann.children.begin == 1u32 {
                        match_kind = 1u8
                        present(node(source.syntax, child(source.syntax, ann, 0u32)).span)
                    } else if ann.kind.is(NodeKind.TypePointer) && ann.children.end - ann.children.begin == 1u32 {
                        let inner = node(source.syntax, child(source.syntax, ann, 0u32))
                        if inner.kind.is(NodeKind.TypeName) && inner.children.end - inner.children.begin == 1u32 {
                            match_kind = 2u8
                            present(node(source.syntax, child(source.syntax, inner, 0u32)).span)
                        } else { none }
                    } else if ann.kind.is(NodeKind.TypeOptional) && ann.children.end - ann.children.begin == 1u32 {
                        let inner = node(source.syntax, child(source.syntax, ann, 0u32))
                        if inner.kind.is(NodeKind.TypeName) && inner.children.end - inner.children.begin == 1u32 {
                            match_kind = 3u8
                            present(node(source.syntax, child(source.syntax, inner, 0u32)).span)
                        } else { none }
                    } else { none }
                    if let present(nsp) = ann_name {
                        let nbytes = read source.bytes.as_slice()[nsp.begin as usize..nsp.end as usize]
                        for slot in 0usize..param_count {
                            if header.parameters[slot].name.as_slice() == nbytes {
                                matched_slot = present(slot)
                                break
                            }
                        }
                    }
                    if let present(slot) = matched_slot, inferred[slot].is_none() {
                        let arg_id = child(parsed, arguments, fi as u32)
                        let av = try expression(context, mut body, arg_id, reachable, false, false, none, false, false, true)
                        if let present(actual) = av {
                            let ti: TypeIdentity? = if match_kind == 2u8 {
                                match actual {
                                    ValueType.Pointer(pt) => present(TypeIdentity.Named(pt.pointee)),
                                    ValueType.Store(tid) => if let present((pt_tid, _)) = context.types.store.pointee_of(tid) {
                                        if let present(s) = store_scalar(pt_tid) { present(TypeIdentity.Named(Pointee.Scalar(s))) }
                                        else if let present(p) = store_product_id(context, pt_tid) { present(TypeIdentity.Named(Pointee.Product(p))) }
                                        else if let present(e) = store_enum_id(context, pt_tid) { present(TypeIdentity.Named(Pointee.Enumeration(e))) }
                                        else { present(TypeIdentity.Store(pt_tid)) }
                                    } else { none },
                                    _ => none
                                }
                            } else if match_kind == 3u8 {
                                match actual {
                                    ValueType.Optional(cp) => present(TypeIdentity.Named(Pointee.from_optional(cp))),
                                    ValueType.Store(tid) => if let present(pay_tid) = context.types.store.optional_payload(tid) {
                                        if let present(s) = store_scalar(pay_tid) { present(TypeIdentity.Named(Pointee.Scalar(s))) }
                                        else if let present(p) = store_product_id(context, pay_tid) { present(TypeIdentity.Named(Pointee.Product(p))) }
                                        else if let present(e) = store_enum_id(context, pay_tid) { present(TypeIdentity.Named(Pointee.Enumeration(e))) }
                                        else { present(TypeIdentity.Store(pay_tid)) }
                                    } else { none },
                                    _ => none
                                }
                            } else {
                                match actual {
                                    ValueType.Product(p) | ValueType.ReadProduct(p) => present(TypeIdentity.Named(Pointee.Product(p))),
                                    ValueType.Enumeration(e) => present(TypeIdentity.Named(Pointee.Enumeration(e))),
                                    ValueType.Concrete(_) | ValueType.Integer(_) =>
                                        present(TypeIdentity.Named(Pointee.Scalar(body.integers.known(actual).or(Scalar.I32)))),
                                    ValueType.Pointer(pt) => present(TypeIdentity.Pointer(pt.access, pt.pointee)),
                                    ValueType.Optional(cp) => present(TypeIdentity.Optional(Pointee.from_optional(cp))),
                                    ValueType.Store(tid) => {
                                        if let present(s) = store_scalar(tid) { present(TypeIdentity.Named(Pointee.Scalar(s))) }
                                        else if let present(p) = store_product_id(context, tid) { present(TypeIdentity.Named(Pointee.Product(p))) }
                                        else if let present(e) = store_enum_id(context, tid) { present(TypeIdentity.Named(Pointee.Enumeration(e))) }
                                        else if store_is_text(context, tid) { present(TypeIdentity.Text) }
                                        else { present(TypeIdentity.Store(tid)) }
                                    },
                                    _ => if actual.is_text() { present(TypeIdentity.Text) } else { none }
                                }
                            }
                            if ti.is_present() { inferred[slot] = ti }
                        }
                    }
                    fi += 1usize
                }
                var all_ok = true
                var wanted = List<TypeIdentity>()
                for slot in 0usize..param_count {
                    if let present(ti) = inferred[slot] { wanted.push(ti) }
                    else { all_ok = false; break }
                }
                if all_ok {
                    var found_id: ProductId? = none
                    let candidates = read context.declarations[target.module_index].products
                    for ci in 0usize..candidates.len() {
                        if let present(app) = candidates[ci].application.as_view(),
                            app.origin.is(target) && app.arguments.len() == param_count {
                            var eq = true
                            for pi in 0usize..param_count {
                                if !same_type_identity(app.arguments[pi], wanted[pi]) { eq = false; break }
                            }
                            if eq { found_id = present(ProductId(target.module_index, ci)); break }
                        }
                    }
                    if found_id.is_none() {
                        body.product_demand = present(ProductDemand.MultiGeneric(context.owner.module_index, target, take wanted, callee.span))
                        throw unsupported(callee.span)
                    }
                    found_id
                } else { nominal }
            }
        } else { nominal }
        if custom.is_none(), let present(product) = try generated_constructor(context, construction, callee.span, expected_value) {
            let state = read context.layouts[product.module_index][product.index]
            let fields = read state.fields
            var backing = SliceBacking.Static
            if arguments.children.end - arguments.children.begin != fields.len() as u32 {
                throw CheckError(CheckPhase.Type, item.span, "constructor argument count does not match its fields")
            }
            let accessible = inside_module(context.sources, context.owner.module_index, product.module_index)
            var completes = true
            var field_mark = body.exclusive_loans.mark()
            for field_index in 0usize..fields.len() {
                if field_index > 0usize { body.exclusive_loans.mark_field(field_mark, field_index - 1usize) }
                field_mark = body.exclusive_loans.mark()
                let field = read fields[field_index]
                if !accessible && !field.exported {
                    throw CheckError(CheckPhase.Name, callee.span, "constructor has a private product field")
                }
                let argument = child(parsed, arguments, field_index as u32)
                let span = node(parsed, argument).span
            if let present(view) = super.places.stored_scalar_view(context, product, field_index) {
                completes = (try call_argument(context, mut body, argument, reachable && completes, view)) && completes
                if let present(source) = body.mutable_arguments.get(argument.index),
                    let super.super.MutArgument.Temporary(_) = *source {
                    throw CheckError(CheckPhase.Ownership, span, "a stored view requires a stable backing place")
                }
                continue
            }
            if let FieldType.ErasedMutWrite(sink_id, _) = field.field_type {
                var operand = ungroup(parsed, argument)
                let outer = node(parsed, operand)
                if outer.kind.is(NodeKind.Unary) { operand = ungroup(parsed, child(parsed, outer, 0u32)) }
                let present(place) = try checked_place(context, mut body, operand) else { throw unsupported(span) }
                if place.borrowed_field || !place.path.root.parameter || !place.path.fields.is_empty() { throw unsupported(span) }
                let param_idx = place.path.root.index
                let parameter = context.declarations[context.owner.module_index].functions[context.owner.index].parameters[param_idx]
                let DataType.Place(Pointee.Product(writer_prod), PointerAccess.Mut) = parameter else { throw unsupported(span) }
                try loan_place(mut body, place, argument, operand, span, reachable && completes, LoanMode.Exclusive)
                let sink_scope = sink_id.module_index
                let present(sw_decl_idx) = context.declarations[sink_scope].names.get(b"sink_write".to_vec()) else { throw unsupported(span) }
                let sw_decl = super.super.FunctionDeclaration(sink_scope, *sw_decl_idx)
                let err_ty = if let present(found_err) = context.declarations[sink_scope].type_names.get(b"Error".to_vec()),
                    let NominalType.Product(ep) = *found_err {
                    present(DataType.Product(ep))
                } else { none }
                body.record(argument, Fact(present(ValueType.Product(sink_id)), none, none))
                body.specializations.push(Specialization(argument, sw_decl,
                    SpecializationArguments.Explicit(alloc.vec.from_array([GenericArgument.Named(Pointee.Product(writer_prod))]),
                        DataType.Scalar(Scalar.Unit), err_ty, none),
                    SpecializedEffect.ErasedWriteSink(sink_id, param_idx)))
                let present(common) = backing.common(SliceBacking.Parameter(param_idx)) else { throw unsupported(span) }
                backing = common
                continue
            }
            if let FieldType.RegionProduct(target, _, PointerAccess.Mut) = field.field_type {
                completes = (try call_argument(context, mut body, argument, reachable && completes,
                    DataType.Place(Pointee.Product(target), PointerAccess.Mut))) && completes
                var operand = ungroup(parsed, argument)
                let outer = node(parsed, operand)
                if outer.kind.is(NodeKind.Unary) { operand = ungroup(parsed, child(parsed, outer, 0u32)) }
                let present(place) = try checked_place(context, mut body, operand) else { throw unsupported(span) }
                if place.borrowed_field { throw unsupported(span) }
                let origin = if place.path.root.parameter {
                    let parameter = context.declarations[context.owner.module_index].functions[context.owner.index].parameters[place.path.root.index]
                    let DataType.Place(Pointee.Product(_), PointerAccess.Mut) = parameter else { throw unsupported(span) }
                    SliceBacking.Parameter(place.path.root.index)
                } else {
                    SliceBacking.Anonymous
                }
                let present(common) = backing.common(origin) else { throw unsupported(span) }
                backing = common
                continue
            }
            if let FieldType.RegionProduct(target, _, PointerAccess.Read) = field.field_type {
                completes = (try call_argument(context, mut body, argument, reachable && completes,
                    DataType.Place(Pointee.Product(target), PointerAccess.Read))) && completes
                if let present(source) = body.mutable_arguments.get(argument.index), let super.super.MutArgument.Temporary(_) = *source {
                    throw CheckError(CheckPhase.Region, span, "a stored read view requires a stable backing place")
                }
                var operand = ungroup(parsed, argument)
                let item = node(parsed, operand)
                if item.kind.is(NodeKind.Unary) { operand = ungroup(parsed, child(parsed, item, 0u32)) }
                let origin = if let present(fact) = checked_fact(body, operand),
                    let present(Binding.Parameter(index)) = fact.binding,
                    context.declarations[context.owner.module_index].functions[context.owner.index].parameters[index].is_receiver_borrow() {
                    SliceBacking.Parameter(index)
                } else { SliceBacking.Anonymous }
                let present(common) = backing.common(origin) else { throw unsupported(span) }
                backing = common
                continue
            }
            if let FieldType.Product(nested) = field.field_type,
                context.layouts[nested.module_index][nested.index].region_field.is_present() {
                let actual = try expression(context, mut body, argument, reachable && completes, false, false,
                    present(ValueType.RegionProduct(nested, SliceBacking.Anonymous)))
                if let present(value) = actual {
                    if let present(fact) = checked_fact(body, ungroup(parsed, argument)),
                        let present(Binding.Local(slot) | Binding.TakeOwned(false, slot)) = fact.binding {
                        body.exclusive_loans.inherit_loans(slot)
                    }
                    if let ValueType.RegionProduct(found, origin) = value, found.is(nested) {
                        let present(common) = backing.common(origin) else { throw unsupported(span) }
                        backing = common
                    } else { throw CheckError(CheckPhase.Type, span, "regional field requires the declared nominal product") }
                } else { completes = false }
                continue
            }
                let expected = try value_field_type(field.field_type, span)
                let owner = read context.declarations[context.owner.module_index]
                let function = read owner.functions[context.owner.index]
                let actual = if field_index == 0usize && first_value.is_present() {
                    first_value
                } else if owner.interface_defaults.contains_key(context.owner.index) &&
                    function.result.is(DataType.Product(product)),
                    node(parsed, argument).kind.is(NodeKind.Name),
                    let present(slot) = owner.parameters[owner.parameter_owners[context.owner.index]].get(
                        try name(bytes, parsed, node(parsed, argument))), *slot < function.parameters.len(),
                    let DataType.Product(input_type) = function.parameters[*slot],
                    let ValueType.Product(inner) = expected, inner.is(input_type) {
                    try take_owned_place(context, mut body, argument, argument, reachable && completes)
                } else {
                    try expression(context, mut body, argument, reachable && completes, expected.is_byte_view(),
                        false, present(expected))
                }
                if let FieldType.Product(_) = field.field_type,
                    let present(fact) = checked_fact(body, ungroup(parsed, argument)),
                    let present(Binding.Local(slot) | Binding.TakeOwned(false, slot)) = fact.binding {
                    body.exclusive_loans.inherit_loans(slot)
                }
                if state.region_field.is_present(), let FieldType.Slice(_, SliceBacking.Parameter(_)) = field.field_type {
                    if let present(value) = actual {
                        let present((element, _)) = expected.slice() else { throw unsupported(span) }
                        let present((found, origin)) = value.slice() else {
                            throw CheckError(CheckPhase.Type, span, "expected a readonly slice")
                        }
                        if !element.is(found) {
                            throw CheckError(CheckPhase.Type, span, "slice element type does not match product field")
                        }
                        let present(common) = backing.common(origin) else {
                            throw CheckError(CheckPhase.Region, span, "regional product fields require compatible backing storage")
                        }
                        backing = common
                    }
                } else if let FieldType.Text(SliceBacking.Parameter(_)) = field.field_type {
                    if let present(value) = actual {
                        let origin = match value {
                            ValueType.Text(SliceBacking.Static) => SliceBacking.Static,
                            ValueType.Text(SliceBacking.Parameter(source)) => SliceBacking.Parameter(source),
                            ValueType.Text(SliceBacking.Anonymous) => SliceBacking.Anonymous,
                            ValueType.Store(tid) => if store_is_text(context, tid) { SliceBacking.Anonymous }
                                else { throw CheckError(CheckPhase.Type, span, "expected a readonly text view") },
                            _ => throw CheckError(CheckPhase.Type, span, "expected a readonly text view")
                        }
                        let present(common) = backing.common(origin) else {
                            throw CheckError(CheckPhase.Region, span, "regional product fields require compatible backing storage")
                        }
                        backing = common
                    }
                } else if !coerce_placeholder_value(context, mut body, argument, actual, expected) {
                    try require_value_type(context, mut body, actual, expected, span)
                }
                completes = completes && actual.is_present()
            }
            if !fields.is_empty() { body.exclusive_loans.mark_field(field_mark, fields.len() - 1usize) }
            let result = if !completes { none } else if state.region_field.is_present() {
                present(ValueType.RegionProduct(product, backing))
            } else { present(ValueType.Product(product)) }
            body.record(id, Fact(result, present(Binding.Construct(product)), none))
            return DirectCallTarget.Checked(result)
        }
        if callee.kind.is(NodeKind.Name) && identifier.as_slice() == b"from_valid_bytes" &&
            arguments.children.end - arguments.children.begin == 1u32,
            let present(found_str) = context.declarations[scope].type_names.get(b"String".to_vec()),
            let NominalType.Product(str_origin) = *found_str,
            let DataType.Product(ret_str) = context.declarations[scope].functions[context.owner.index].result,
            let present(app) = context.declarations[ret_str.module_index].products[ret_str.index].application.as_view(),
            app.origin.is(str_origin) {
            let arg0 = child(parsed, arguments, 0u32)
            let av = try expression(context, mut body, arg0, reachable, false, false, none, false, false, true)
            let res = if av.is_present() { present(ValueType.Product(ret_str)) } else { none }
            body.record(id, Fact(res, present(Binding.Construct(ret_str)), none))
            return DirectCallTarget.Checked(res)
        }
        let declaration = if let present(target) = custom { target }
            else { try function_target(context, module_index, identifier, callee.span) }
        if custom.is_none() && identifier.as_slice() == b"stable_sort_by" &&
            arguments.children.end - arguments.children.begin == 2u32 &&
            context.declarations[declaration.module_index].definition_ids[declaration.index].is_none() {
            let a0 = child(parsed, arguments, 0u32)
            let a1 = child(parsed, arguments, 1u32)
            let av = try expression(context, mut body, a0, reachable, false, false, none, false, false, true)
            if av.is_none() { return DirectCallTarget.Checked(none) }
            let cl_node = node(parsed, ungroup(parsed, a1))
            var known_elem: Pointee? = if let present(actual_s) = av {
                if let present((se, _)) = actual_s.slice() {
                    match se {
                        SliceElement.Byte => present(Pointee.Scalar(Scalar.U8)),
                        SliceElement.Scalar(s) => present(Pointee.Scalar(s)),
                        SliceElement.Product(p) => present(Pointee.Product(p)),
                        SliceElement.Enumeration(e) => present(Pointee.Enumeration(e)),
                        SliceElement.Store(elem_tid) => {
                            if let present(s) = store_scalar(elem_tid) { present(Pointee.Scalar(s)) }
                            else if let present(p) = store_product_id(context, elem_tid) { present(Pointee.Product(p)) }
                            else if let present(e) = store_enum_id(context, elem_tid) { present(Pointee.Enumeration(e)) }
                            else { present(Pointee.Store(elem_tid)) }
                        },
                        _ => none
                    }
                } else if let ValueType.Store(tid) = actual_s, let present((elem_tid, _, _)) = store_index_info(context, tid) {
                    if let present(s) = store_scalar(elem_tid) { present(Pointee.Scalar(s)) }
                    else if let present(p) = store_product_id(context, elem_tid) { present(Pointee.Product(p)) }
                    else if let present(e) = store_enum_id(context, elem_tid) { present(Pointee.Enumeration(e)) }
                    else { present(Pointee.Store(elem_tid)) }
                } else { none }
            } else { none }
            if known_elem.is_none(), let present(subs) = context.declarations[context.owner.module_index].member_substitutions.get(context.owner.index),
                cl_node.kind.is(NodeKind.Closure) && cl_node.children.end - cl_node.children.begin == 3u32 {
                let cl_in = node(parsed, child(parsed, cl_node, 0u32))
                if cl_in.children.end > cl_in.children.begin {
                    let p0 = node(parsed, child(parsed, cl_in, 0u32))
                    if p0.children.end - p0.children.begin == 2u32 {
                        let ann0 = node(parsed, child(parsed, p0, 1u32))
                        let ann_sp = read bytes[ann0.span.begin as usize..ann0.span.end as usize]
                        if let present(found_sub) = subs.get(ann_sp.to_vec()),
                            let TypeIdentity.Named(pt) = *found_sub {
                            known_elem = present(pt)
                        }
                    }
                }
            }
            if cl_node.kind.is(NodeKind.Closure) && known_elem.is_present() {
                let res = try check_sort_call(context, mut body, id, a1, known_elem, none, false, reachable)
                return DirectCallTarget.Checked(res)
            }
            let _ = try expression(context, mut body, a1, reachable, false, false, none, false, false, true)
            throw CheckError(CheckPhase.Type, cl_node.span, "stable_sort_by requires a slice and a closure comparator")
        }
        if custom.is_none() && body.required_constant && !is_const_function(context, declaration) {
            throw CheckError(CheckPhase.Constant, item.span, "non-const function cannot be called in a constant expression")
        }
        let present(index) = context.declarations[declaration.module_index].definition_ids[declaration.index] else {
            let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
            if let present(signature) = header.generics.as_view(), signature.implicit_read, !body.required_constant {
                let value = try specialize_read_call(context, mut body, NodeId(id.index), declaration, signature,
                    arguments, reachable, mark, capturing)
                body.record(id, Fact(value, none, none))
                return DirectCallTarget.Checked(value)
            }
            if let present(signature) = header.generics.as_view() {
                let value = try infer_generic_call(context, mut body, NodeId(id.index), declaration, signature,
                    arguments, reachable, mark, capturing, projecting, expected_value)
                body.record(id, Fact(value, none, none))
                return DirectCallTarget.Checked(value)
            }
            throw CheckError(CheckPhase.Feature, callee.span, "native generic calls require explicit scalar type arguments")
        }
        FunctionId(declaration.module_index, index)
    }
    DirectCallTarget.Resolved(target)
}

fn generic_arg_from_identity(identity: TypeIdentity): GenericArgument? {
    match identity {
        TypeIdentity.Named(pt) => present(GenericArgument.Named(pt)),
        TypeIdentity.Optional(pt) => present(GenericArgument.Optional(pt)),
        TypeIdentity.Slice(pt) => present(GenericArgument.Slice(pt)),
        TypeIdentity.Pointer(acc, pt) => present(GenericArgument.Pointer(acc, pt)),
        TypeIdentity.Text => present(GenericArgument.Text),
        TypeIdentity.ErasedView(shape) => present(GenericArgument.Erased(shape)),
        TypeIdentity.Store(id) => present(GenericArgument.Store(id)),
        TypeIdentity.Erased => none
    }
}

fn generic_arg_from_value<region r>(read context: Context<region r>, mut body: Body, value: ValueType): GenericArgument? {
    match value {
        ValueType.Concrete(s) => present(GenericArgument.Named(Pointee.Scalar(s))),
        ValueType.Integer(_) => {
            if let present(s) = body.integers.known(value) {
                present(GenericArgument.Named(Pointee.Scalar(s)))
            } else { none }
        },
        ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.ReadByteProduct(p) | ValueType.RegionProduct(p, _) =>
            present(GenericArgument.Named(Pointee.Product(p))),
        ValueType.Enumeration(e) => present(GenericArgument.Named(Pointee.Enumeration(e))),
        ValueType.Pointer(pt) => present(GenericArgument.Pointer(pt.access, pt.pointee)),
        ValueType.Optional(cp) => match cp {
            mettle_types.CopyPayload.Scalar(s) => present(GenericArgument.Optional(Pointee.Scalar(s))),
            mettle_types.CopyPayload.Product(p) | mettle_types.CopyPayload.ReadProduct(p) =>
                present(GenericArgument.Optional(Pointee.Product(p))),
            mettle_types.CopyPayload.Enumeration(e) | mettle_types.CopyPayload.ReadEnumeration(e) =>
                present(GenericArgument.Optional(Pointee.Enumeration(e))),
            mettle_types.CopyPayload.Store(id) => present(GenericArgument.Optional(Pointee.Store(id))),
            _ => none
        },
        ValueType.Erased(shape) => present(GenericArgument.Erased(shape)),
        ValueType.Text(_) => present(GenericArgument.Text),
        ValueType.TrackedSlice(se, _) => match se {
            SliceElement.Byte => present(GenericArgument.Slice(Pointee.Scalar(Scalar.U8))),
            SliceElement.Scalar(s) => present(GenericArgument.Slice(Pointee.Scalar(s))),
            SliceElement.Product(p) => present(GenericArgument.Slice(Pointee.Product(p))),
            SliceElement.Enumeration(e) => present(GenericArgument.Slice(Pointee.Enumeration(e))),
            SliceElement.Store(id) => present(GenericArgument.Slice(Pointee.Store(id))),
            _ => none
        },
        ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(_) =>
            present(GenericArgument.Slice(Pointee.Scalar(Scalar.U8))),
        ValueType.Store(tid) => present(store_generic_arg(context, tid)),
        _ => none
    }
}

fn value_from_generic_arg<region r>(read context: Context<region r>, arg: GenericArgument): ValueType? {
    match arg {
        GenericArgument.Named(Pointee.Scalar(s)) => present(ValueType.Concrete(s)),
        GenericArgument.Named(Pointee.Product(p)) => present(ValueType.Product(p)),
        GenericArgument.Named(Pointee.Enumeration(e)) => present(ValueType.Enumeration(e)),
        GenericArgument.Named(Pointee.Store(id)) => present(store_value_type(context, id)),
        GenericArgument.Named(Pointee.Optional(payload)) => present(ValueType.Optional(payload)),
        GenericArgument.Pointer(acc, pt) => present(ValueType.Pointer(mettle_types.ThinPointer(acc, pt))),
        GenericArgument.Optional(Pointee.Scalar(s)) => present(ValueType.Optional(mettle_types.CopyPayload.Scalar(s))),
        GenericArgument.Optional(Pointee.Product(p)) => present(ValueType.Optional(mettle_types.CopyPayload.Product(p))),
        GenericArgument.Optional(Pointee.Enumeration(e)) => present(ValueType.Optional(mettle_types.CopyPayload.Enumeration(e))),
        GenericArgument.Optional(Pointee.Store(id)) => present(ValueType.Optional(mettle_types.CopyPayload.Store(id))),
        GenericArgument.Erased(shape) => present(ValueType.Erased(shape)),
        GenericArgument.Text => present(ValueType.Text(SliceBacking.Anonymous)),
        GenericArgument.Slice(Pointee.Scalar(Scalar.U8)) => present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)),
        GenericArgument.Slice(pt) => if let present(se) = SliceElement.from_pointee(pt) {
            present(ValueType.from_data(SliceBacking.Anonymous.view(se)))
        } else { none },
        GenericArgument.Store(id) => present(store_value_type(context, id)),
        _ => none
    }
}

fn data_from_generic_arg<region r>(read context: Context<region r>, arg: GenericArgument): DataType? {
    match arg {
        GenericArgument.Named(Pointee.Scalar(s)) => present(DataType.Scalar(s)),
        GenericArgument.Named(Pointee.Product(p)) => present(DataType.Product(p)),
        GenericArgument.Named(Pointee.Enumeration(e)) => present(DataType.Enumeration(e)),
        GenericArgument.Named(Pointee.Store(id)) => present(store_to_data_type(context, id)),
        GenericArgument.Named(Pointee.Optional(payload)) => present(DataType.Optional(payload)),
        GenericArgument.Pointer(acc, pt) => present(DataType.Pointer(mettle_types.ThinPointer(acc, pt))),
        GenericArgument.Optional(Pointee.Scalar(s)) => present(DataType.Optional(mettle_types.CopyPayload.Scalar(s))),
        GenericArgument.Optional(Pointee.Product(p)) => present(DataType.Optional(mettle_types.CopyPayload.Product(p))),
        GenericArgument.Optional(Pointee.Enumeration(e)) => present(DataType.Optional(mettle_types.CopyPayload.Enumeration(e))),
        GenericArgument.Optional(Pointee.Store(id)) => present(DataType.Optional(mettle_types.CopyPayload.Store(id))),
        GenericArgument.Erased(shape) => present(DataType.Erased(shape)),
        GenericArgument.Text => present(DataType.Text(SliceBacking.Anonymous)),
        GenericArgument.Slice(Pointee.Scalar(Scalar.U8)) => present(DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)),
        GenericArgument.Slice(pt) => if let present(se) = SliceElement.from_pointee(pt) {
            present(SliceBacking.Anonymous.view(se))
        } else { none },
        GenericArgument.Store(id) => present(store_to_data_type(context, id)),
        _ => none
    }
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
        GenericType.Parameter(slot) | GenericType.ReadParameter(slot) | GenericType.MutParameter(slot) => {
            if hints[slot].is_none(), let present(arg) = generic_arg_from_value(context, mut body, expected) {
                hints[slot] = present(arg)
            }
        },
        GenericType.PointerParameter(access, slot) => {
            if hints[slot].is_none() {
                if let ValueType.Pointer(pt) = expected, pt.access as u32 == access as u32 {
                    hints[slot] = present(GenericArgument.Named(pt.pointee))
                } else if let ValueType.Store(tid) = expected,
                    let present((pt_tid, true, mutable)) = store_deref_info(context, tid) {
                    let pt_acc = if mutable { PointerAccess.Mut } else { PointerAccess.Read }
                    if pt_acc as u32 == access as u32 {
                        hints[slot] = present(store_generic_arg(context, pt_tid))
                    }
                }
            }
        },
        GenericType.Outcome(slot, _) => {
            if hints[slot].is_none() {
                if let ValueType.Outcome(out) = expected {
                    let ok_arg = match out.ok {
                        EffectPayload.Value(inner) => match inner {
                            mettle_types.CopyPayload.Scalar(s) => present(GenericArgument.Named(Pointee.Scalar(s))),
                            mettle_types.CopyPayload.Product(p) => present(GenericArgument.Named(Pointee.Product(p))),
                            mettle_types.CopyPayload.Enumeration(e) => present(GenericArgument.Named(Pointee.Enumeration(e))),
                            mettle_types.CopyPayload.Text => present(GenericArgument.Text),
                            mettle_types.CopyPayload.Store(id) => present(store_generic_arg(context, id)),
                            _ => none
                        },
                        EffectPayload.Optional(inner) => match inner {
                            mettle_types.CopyPayload.Scalar(s) => present(GenericArgument.Optional(Pointee.Scalar(s))),
                            mettle_types.CopyPayload.Product(p) => present(GenericArgument.Optional(Pointee.Product(p))),
                            mettle_types.CopyPayload.Enumeration(e) => present(GenericArgument.Optional(Pointee.Enumeration(e))),
                            mettle_types.CopyPayload.Store(id) => present(GenericArgument.Optional(Pointee.Store(id))),
                            _ => none
                        },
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
                let present(arg) = generic_arg_from_identity(app.arguments[0usize]) {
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
                let present(arg) = generic_arg_from_identity(app.arguments[0usize]) {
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
                            let success(fvt) = capture value_field_type(fields[fi].field_type, comp.span),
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
        _ => {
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
                let present(NominalType.Product(origin)) = try super.super.types.nominal_types.annotation_nominal(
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
                        let present(ga) = generic_arg_from_identity(app.arguments[ai]) {
                        hints[slot] = present(ga)
                    }
                    ai += 1usize
                }
            } else if res_node.kind.is(NodeKind.TypeOptional) {
                let inner = node(decl_parsed, child(decl_parsed, res_node, 0u32))
                if let present(slot) = try generic_parameter(decl_bytes, decl_parsed, inner, signature.names),
                    hints[slot].is_none() {
                    if let ValueType.Optional(cp) = expected,
                        let present(ga) = generic_arg_from_value(context, mut body, ValueType.from_data(cp.value_type())) {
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
                    if let ValueType.Pointer(pt) = expected {
                        hints[slot] = present(GenericArgument.Named(pt.pointee))
                    } else if let ValueType.Store(tid) = expected,
                        let present((pt_tid, _)) = context.types.store.pointee_of(tid) {
                        hints[slot] = present(store_generic_arg(context, pt_tid))
                    }
                }
            }
        }
    }
}

fn should_delegate_to_specialize<region r>(read context: Context<region r>, read signature: GenericSignature,
    expected_value: ValueType?): bool {
    if !signature.const_parameters.is_empty() { return true }
    for param in signature.parameters.as_slice() {
        match param {
            GenericType.RefCellParameter(_, _) | GenericType.DirectCallback(_, _) => { return true },
            GenericType.FormatMessage(_) | GenericType.MutDependentProduct(_, _) => { return true },
            _ => {}
        }
    }
    if let GenericType.ReadRefCell(_, _) = signature.result { return true }
    // A region product built from a leading `mut` parameter borrows from it; only
    // specialize_typed_call gives the instance and the call that region.
    if let GenericType.Product(p) = signature.result,
        context.layouts[p.module_index][p.index].region_field.is_present(),
        !signature.parameters.is_empty(),
        (if let GenericType.MutParameter(_) = signature.parameters[0usize] { true } else { false }) {
        return true
    }
    false
}

fn infer_generic_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    declaration: FunctionDeclaration, read signature: GenericSignature, arguments: SyntaxNode,
    reachable: bool, mark: usize, capturing: bool, projecting: bool, expected_value: ValueType?): ValueType? throws CheckError {
    if should_delegate_to_specialize(context, signature, expected_value) {
        return try specialize_typed_call(context, mut body, id, declaration, signature, none,
            arguments, reachable, mark, capturing, projecting, expected_value)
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
            GenericType.Parameter(slot) => {
                let hint_vt = if let present(ga) = inferred[slot] { value_from_generic_arg(context, ga) }
                    else if let present(ga) = hints[slot] { value_from_generic_arg(context, ga) }
                    else { none }
                let actual = try expression(context, mut body, argument, reachable && completes, false, false, hint_vt)
                if actual.is_present() && signature.bounds[slot].static_bound.is_present() &&
                    (try borrows_local(context, body, argument)) {
                    throw CheckError(CheckPhase.Region, span, "viewed source does not outlive the required region")
                }
                if let present(value) = actual {
                    if let ValueType.Closure(closure) = value, signature.bounds[slot].static_bound.is_present(),
                        let present(info) = checked_fact(body, closure), let present(Binding.Closure(_, true, _)) = info.binding {
                        throw CheckError(CheckPhase.Region, node(parsed, id).span, "viewed source does not outlive the required region")
                    }
                    if let ValueType.Integer(_) = value, body.integers.known(value).is_none() {
                        if let present(ga) = inferred[slot] {
                            if let GenericArgument.Named(Pointee.Scalar(sc)) = ga {
                                try require_type(mut body, actual, ValueType.Concrete(sc), span)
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
                            try require_concrete_bounds(context, signature.bounds[slot], identity, span)
                            inferred[slot] = present(identity)
                        }
                    } else {
                        throw CheckError(CheckPhase.Feature, span, "native by-value generic arguments require an explicit scalar or Copy nominal type")
                    }
                }
                completes = completes && actual.is_present()
            },
            GenericType.ReadParameter(slot) => {
                let hint_vt = if let present(ga) = inferred[slot] { value_from_generic_arg(context, ga) }
                    else if let present(ga) = hints[slot] { value_from_generic_arg(context, ga) }
                    else { none }
                let actual = try place_argument(context, mut body, argument, reachable && completes, true, true, hint_vt)
                if let present(value) = actual {
                    if let ValueType.Closure(closure) = value, signature.bounds[slot].static_bound.is_present(),
                        let present(info) = checked_fact(body, closure), let present(Binding.Closure(_, true, _)) = info.binding {
                        throw CheckError(CheckPhase.Region, node(parsed, id).span, "viewed source does not outlive the required region")
                    }
                    if let ValueType.Integer(_) = value, body.integers.known(value).is_none() {
                        if let present(GenericArgument.Named(Pointee.Scalar(sc))) = inferred[slot] {
                            try require_type(mut body, actual, ValueType.Concrete(sc), span)
                        } else {
                            deferred_ints.push((argument, value, slot))
                        }
                    } else if let present(identity) = generic_arg_from_value(context, mut body, value) {
                        if let present(previous) = inferred[slot] {
                            if previous.key() != identity.key() {
                                throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                            }
                        } else {
                            try require_concrete_bounds(context, signature.bounds[slot], identity, span)
                            inferred[slot] = present(identity)
                        }
                    } else { throw unsupported(span) }
                }
                completes = completes && actual.is_present()
            },
            GenericType.MutParameter(slot) => {
                let actual = try place_argument(context, mut body, argument, reachable && completes, false)
                if let present(value) = actual {
                    let identity = match value {
                        ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.RegionProduct(p, _) | ValueType.MutReceiverResult(p) =>
                            GenericArgument.Named(Pointee.Product(p)),
                        ValueType.Store(tid) => store_generic_arg(context, store_unwrap_view(context, tid).0),
                        _ => { throw unsupported(span) }
                    }
                    if let present(previous) = inferred[slot] {
                        if previous.key() != identity.key() {
                            throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                        }
                    } else {
                        try require_concrete_bounds(context, signature.bounds[slot], identity, span)
                        inferred[slot] = present(identity)
                    }
                }
                completes = completes && actual.is_present()
            },
            GenericType.PointerParameter(access, slot) => {
                let actual = try expression(context, mut body, argument, reachable && completes)
                if let present(value) = actual {
                    let identity = if let ValueType.Pointer(pointer) = value {
                        if pointer.access as u32 != access as u32 {
                            throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                        }
                        if !thin_pointee(pointer.pointee, context.layouts) { throw unsupported(span) }
                        GenericArgument.Named(pointer.pointee)
                    } else if let ValueType.Store(tid) = value,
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
                        try require_concrete_bounds(context, signature.bounds[slot], identity, span)
                        inferred[slot] = present(identity)
                    }
                }
                completes = completes && actual.is_present()
            },
            GenericType.DependentProduct(origin, slot) | GenericType.CopyProductParameter(origin, slot) => {
                if let present(actual_arg) = inferred[slot] {
                    let prod = if let GenericType.CopyProductParameter(_, _) = parameter {
                        try dependent_copy_product(context, mut body, origin, actual_arg, span)
                    } else {
                        let present(p) = dependent_product_instance(context.declarations, origin, actual_arg) else {
                            body.product_demand = present(ProductDemand.UnaryDefault(origin, actual_arg, span))
                            throw unsupported(span)
                        }
                        p
                    }
                    completes = (try call_argument(context, mut body, argument, reachable && completes, DataType.Product(prod))) && completes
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
                        let present(identity) = generic_arg_from_identity(app.arguments[app.arguments.len() - 1usize]) {
                        try require_concrete_bounds(context, signature.bounds[slot], identity, span)
                        inferred[slot] = present(identity)
                    }
                    completes = completes && actual.is_present()
                }
            },
            GenericType.DependentEnumeration(origin, slot) => {
                if let present(actual_arg) = inferred[slot] {
                    let present(enumeration) = dependent_enum_instance(context.declarations, origin, actual_arg) else {
                        body.product_demand = present(ProductDemand.UnaryEnumDefault(origin, actual_arg, span))
                        throw unsupported(span)
                    }
                    completes = (try call_argument(context, mut body, argument, reachable && completes,
                        DataType.Enumeration(enumeration))) && completes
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
                        let present(identity) = generic_arg_from_identity(app.arguments[0usize]) {
                        try require_concrete_bounds(context, signature.bounds[slot], identity, span)
                        inferred[slot] = present(identity)
                    }
                    completes = completes && actual.is_present()
                }
            },
            GenericType.ReadSliceParameter(slot, _) => {
                let actual = try expression(context, mut body, argument, reachable && completes, false, false, none, false, false, true)
                if let present(value) = actual {
                    let identity_opt: GenericArgument? = if let present((se, _)) = value.slice() {
                        match se {
                            SliceElement.Byte => present(GenericArgument.Named(Pointee.Scalar(Scalar.U8))),
                            SliceElement.Scalar(s) => present(GenericArgument.Named(Pointee.Scalar(s))),
                            SliceElement.Product(p) => present(GenericArgument.Named(Pointee.Product(p))),
                            SliceElement.Enumeration(e) => present(GenericArgument.Named(Pointee.Enumeration(e))),
                            SliceElement.Optional(cp) => present(GenericArgument.Named(Pointee.from_optional(cp))),
                            SliceElement.Store(elem_tid) => present(store_generic_arg(context, elem_tid)),
                            _ => { throw unsupported(span) }
                        }
                    } else if let ValueType.Store(tid) = value,
                        let present((elem_tid, _, _)) = store_index_info(context, tid) {
                        present(store_generic_arg(context, elem_tid))
                    } else { none }
                    if let present(identity) = identity_opt {
                        if let present(previous) = inferred[slot] {
                            if previous.key() != identity.key() {
                                throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                            }
                        } else {
                            try require_concrete_bounds(context, signature.bounds[slot], identity, span)
                            inferred[slot] = present(identity)
                        }
                    }
                }
                completes = completes && actual.is_present()
            },
            GenericType.OptionalParameter(slot) => {
                let hint_vt: ValueType? = if let present(GenericArgument.Named(pt)) = inferred[slot] {
                    match pt {
                        Pointee.Scalar(s) => present(ValueType.Optional(mettle_types.CopyPayload.Scalar(s))),
                        Pointee.Product(p) => present(ValueType.Optional(mettle_types.CopyPayload.Product(p))),
                        Pointee.Enumeration(e) => present(ValueType.Optional(mettle_types.CopyPayload.Enumeration(e))),
                        Pointee.Store(id) => present(ValueType.Optional(mettle_types.CopyPayload.Store(id))),
                        _ => none
                    }
                } else if let present(GenericArgument.Named(pt)) = hints[slot] {
                    match pt {
                        Pointee.Scalar(s) => present(ValueType.Optional(mettle_types.CopyPayload.Scalar(s))),
                        Pointee.Product(p) => present(ValueType.Optional(mettle_types.CopyPayload.Product(p))),
                        Pointee.Enumeration(e) => present(ValueType.Optional(mettle_types.CopyPayload.Enumeration(e))),
                        Pointee.Store(id) => present(ValueType.Optional(mettle_types.CopyPayload.Store(id))),
                        _ => none
                    }
                } else { none }
                let actual = try expression(context, mut body, argument, reachable && completes, false, false, hint_vt)
                let identity_opt: GenericArgument? = match actual {
                    present(ValueType.Optional(cp)) => match cp {
                        mettle_types.CopyPayload.Scalar(s) => present(GenericArgument.Named(Pointee.Scalar(s))),
                        mettle_types.CopyPayload.Product(p) => present(GenericArgument.Named(Pointee.Product(p))),
                        mettle_types.CopyPayload.Enumeration(e) => present(GenericArgument.Named(Pointee.Enumeration(e))),
                        mettle_types.CopyPayload.Text => present(GenericArgument.Text),
                        mettle_types.CopyPayload.Store(id) => present(store_generic_arg(context, id)),
                        _ => none
                    },
                    present(ValueType.Store(tid)) => if let present(pay_tid) = context.types.store.optional_payload(tid) {
                        present(store_generic_arg(context, pay_tid))
                    } else { none },
                    _ => none
                }
                if let present(identity) = identity_opt {
                    if let present(previous) = inferred[slot] {
                        if previous.key() != identity.key() {
                            throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                        }
                    } else {
                        try require_concrete_bounds(context, signature.bounds[slot], identity, span)
                        inferred[slot] = present(identity)
                    }
                }
                completes = completes && actual.is_present()
            },
            GenericType.Outcome(slot, err) => {
                let actual = try expression(context, mut body, argument, reachable && completes)
                if let present(ValueType.Outcome(outcome)) = actual {
                    if !outcome.err.value_type().is(err.value_type()) {
                        throw CheckError(CheckPhase.Type, span, "Outcome failure does not match the parameter type")
                    }
                    let ok_arg = match outcome.ok {
                        EffectPayload.Value(inner) => match inner {
                            mettle_types.CopyPayload.Scalar(s) => present(GenericArgument.Named(Pointee.Scalar(s))),
                            mettle_types.CopyPayload.Product(p) => present(GenericArgument.Named(Pointee.Product(p))),
                            mettle_types.CopyPayload.Enumeration(e) => present(GenericArgument.Named(Pointee.Enumeration(e))),
                            mettle_types.CopyPayload.Text => present(GenericArgument.Text),
                            mettle_types.CopyPayload.Store(id) => present(store_generic_arg(context, id)),
                            _ => none
                        },
                        EffectPayload.Optional(inner) => match inner {
                            mettle_types.CopyPayload.Scalar(s) => present(GenericArgument.Optional(Pointee.Scalar(s))),
                            mettle_types.CopyPayload.Product(p) => present(GenericArgument.Optional(Pointee.Product(p))),
                            mettle_types.CopyPayload.Enumeration(e) => present(GenericArgument.Optional(Pointee.Enumeration(e))),
                            mettle_types.CopyPayload.Store(id) => present(GenericArgument.Optional(Pointee.Store(id))),
                            _ => none
                        },
                        _ => none
                    }
                    if let present(identity) = ok_arg {
                        if let present(previous) = inferred[slot] {
                            if previous.key() != identity.key() {
                                throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                            }
                        } else {
                            try require_concrete_bounds(context, signature.bounds[slot], identity, span)
                            inferred[slot] = present(identity)
                        }
                    }
                } else if let present(ValueType.Store(tid)) = actual,
                    let present((ok_tid, err_tid)) = context.types.store.outcome_parts(tid) {
                    if !store_unify(context, mut body, store_value_type(context, err_tid), ValueType.from_data(err.value_type())) {
                        throw CheckError(CheckPhase.Type, span, "Outcome failure does not match the parameter type")
                    }
                    let identity = store_generic_arg(context, ok_tid)
                    if let present(previous) = inferred[slot] {
                        if previous.key() != identity.key() {
                            throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                        }
                    } else {
                        try require_concrete_bounds(context, signature.bounds[slot], identity, span)
                        inferred[slot] = present(identity)
                    }
                }
                completes = completes && actual.is_present()
            },
            _ => {
                let concrete_opt = match parameter {
                    GenericType.Scalar(s) => present(DataType.Scalar(s)),
                    GenericType.Product(p) => present(DataType.Product(p)),
                    GenericType.ReadProduct(p) => present(DataType.Place(Pointee.Product(p), PointerAccess.Read)),
                    GenericType.MutProduct(p) => present(DataType.Place(Pointee.Product(p), PointerAccess.Mut)),
                    GenericType.ReadByteProduct(p) => present(DataType.ReadByteProduct(p)),
                    GenericType.Enumeration(e) => present(DataType.Enumeration(e)),
                    GenericType.Optional(cp) => present(DataType.Optional(cp)),
                    GenericType.Pointer(pt) => present(DataType.Pointer(pt)),
                    GenericType.ByteSlicePointer(acc) => present(DataType.ByteSlicePointer(acc)),
                    GenericType.StaticText => present(DataType.Text(SliceBacking.Anonymous)),
                    GenericType.Bytes => present(DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)),
                    GenericType.ReadSlice(se) => present(SliceBacking.Anonymous.view(se)),
                    _ => none
                }
                let present(concrete) = concrete_opt else {
                    body.exclusive_loans.release_to(mark)
                    return try specialize_typed_call(context, mut body, id, declaration, signature, none,
                        arguments, reachable, mark, capturing, projecting, expected_value)
                }
                completes = (try call_argument(context, mut body, argument, reachable && completes, concrete)) && completes
            }
        }
    }
    for i in 0usize..inferred.len() {
        if inferred[i].is_none(), let present(hint_arg) = hints[i] {
            try require_concrete_bounds(context, signature.bounds[i], hint_arg, arguments.span)
            inferred[i] = present(hint_arg)
        }
    }
    for (arg_id, val, slot) in deferred_ints.as_slice() {
        let arg_span = node(parsed, arg_id).span
        let target_scalar = if let present(GenericArgument.Named(Pointee.Scalar(sc))) = inferred[slot] { sc }
            else { Scalar.I32 }
        try require_type(mut body, present(val), ValueType.Concrete(target_scalar), arg_span)
        if inferred[slot].is_none() {
            let identity = GenericArgument.Named(Pointee.Scalar(target_scalar))
            try require_concrete_bounds(context, signature.bounds[slot], identity, arg_span)
            inferred[slot] = present(identity)
        }
    }
    var actual_types = with_capacity<GenericArgument>(inferred.len())
    for i in 0usize..inferred.len() {
        let present(actual) = inferred[i] else {
            throw CheckError(CheckPhase.Type, arguments.span, "cannot infer generic type argument")
        }
        actual_types.push(actual)
    }
    try super.super.generics.obligations.check_thread_bounds(context, signature, actual_types, node(parsed, id).span)
    let result = if let GenericType.DependentProduct(origin, slot) = signature.result {
        let present(product) = dependent_product_instance(context.declarations, origin, actual_types[slot]) else {
            body.product_demand = present(ProductDemand.UnaryDefault(origin, actual_types[slot], arguments.span))
            throw unsupported(arguments.span)
        }
        DataType.Product(product)
    } else if let GenericType.CopyProductParameter(origin, slot) = signature.result {
        DataType.Product(try dependent_copy_product(context, mut body, origin, actual_types[slot], arguments.span))
    } else if let GenericType.DependentEnumeration(origin, slot) = signature.result {
        let present(enumeration) = dependent_enum_instance(context.declarations, origin, actual_types[slot]) else {
            body.product_demand = present(ProductDemand.UnaryEnumDefault(origin, actual_types[slot], arguments.span))
            throw unsupported(arguments.span)
        }
        DataType.Enumeration(enumeration)
    } else if let GenericType.TupleResult(_) = signature.result {
        body.exclusive_loans.release_to(mark)
        return try specialize_typed_call(context, mut body, id, declaration, signature, none,
            arguments, reachable, mark, capturing, projecting, expected_value)
    } else if let present(sub) = substitute(signature.result, actual_types.as_slice(), context.layouts) {
        sub
    } else if let GenericType.DeferredResult(res_id) = signature.result {
        let decl_src = source_file(context.sources, declaration.module_index)
        let decl_parsed = read decl_src.syntax
        let decl_bytes = decl_src.bytes.as_slice()
        let res_node = node(decl_parsed, res_id)
        if res_node.kind.is(NodeKind.TypeOptional) {
            let inner = node(decl_parsed, child(decl_parsed, res_node, 0u32))
            if let present(slot) = try generic_parameter(decl_bytes, decl_parsed, inner, signature.names),
                let present(dt) = data_from_generic_arg(context, actual_types[slot]) {
                match dt {
                    DataType.Scalar(s) => DataType.Optional(mettle_types.CopyPayload.Scalar(s)),
                    DataType.Product(p) => DataType.Optional(mettle_types.CopyPayload.Product(p)),
                    DataType.Enumeration(e) => DataType.Optional(mettle_types.CopyPayload.Enumeration(e)),
                    DataType.Store(tid) => DataType.Optional(mettle_types.CopyPayload.Store(tid)),
                    _ => throw CheckError(CheckPhase.Feature, arguments.span, "native generic parameter results require scalar types")
                }
            } else {
                throw CheckError(CheckPhase.Feature, arguments.span, "native generic parameter results require scalar types")
            }
        } else {
            throw CheckError(CheckPhase.Feature, arguments.span, "native generic parameter results require scalar types")
        }
    } else if let GenericType.Scalar(Scalar.Unit) = signature.result,
        let present(ValueType.Product(exp)) = expected_value,
        context.declarations[exp.module_index].products[exp.index].application.is_present() {
        DataType.Product(exp)
    } else {
        throw CheckError(CheckPhase.Feature, arguments.span, "native generic parameter results require scalar types")
    }
    if reachable && completes { try body.exclusive_loans.check_activation(mark, arguments.span) }
    body.exclusive_loans.release_to(mark)
    let span = node(parsed, id).span
    let (error, effect, value) = if let present(abstract) = signature.error {
        let resolved = if let GenericType.DependentProduct(origin, slot) = abstract {
            let present(product) = dependent_product_instance(context.declarations, origin, actual_types[slot]) else {
                body.product_demand = present(ProductDemand.UnaryDefault(origin, actual_types[slot], span))
                throw unsupported(span)
            }
            DataType.Product(product)
        } else if let GenericType.CopyProductParameter(origin, slot) = abstract {
            DataType.Product(try dependent_copy_product(context, mut body, origin, actual_types[slot], span))
        } else if let present(sub) = substitute(abstract, actual_types.as_slice(), context.layouts) {
            sub
        } else {
            throw unsupported(span)
        }
        if capturing {
            let ok = if let present(p) = result.effect_payload() { p }
                else if result.is_scalar(Scalar.Never) { EffectPayload.Value(mettle_types.CopyPayload.Scalar(Scalar.Never)) }
                else { throw unsupported(span) }
            let err = if let present(p) = resolved.effect_payload() { p }
                else { throw unsupported(span) }
            let outcome = OutcomeType(ok, err)
            (present(resolved), SpecializedEffect.Capture(outcome), ValueType.Outcome(outcome))
        } else {
            if !body.propagating { throw CheckError(CheckPhase.Effects, span, "throwing call requires try or capture") }
            try body.add_effect(resolved, span)
            (present(resolved), SpecializedEffect.Propagate(resolved), ValueType.from_result(result))
        }
    } else {
        (none, SpecializedEffect.Plain, ValueType.from_result(result))
    }
    body.specializations.push(Specialization(id, declaration,
        SpecializationArguments.Explicit(take actual_types, result, error, none), effect))
    if completes && (!result.is_scalar(Scalar.Never) || capturing) { present(value) } else { none }
}

fn layout_operand_type<region r>(read context: Context<region r>, annotation: SyntaxNode): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    var ann = annotation
    while ann.kind.is(NodeKind.TypeGroup) { ann = node(parsed, child(parsed, ann, 0u32)) }
    if ann.kind.is(NodeKind.TypeName) && ann.children.end - ann.children.begin == 1u32 {
        let sp = try name(bytes, parsed, node(parsed, child(parsed, ann, 0u32)))
        if !context.type_arguments.is_empty() {
            let scope = read context.declarations[context.owner.module_index]
            let origin = scope.parameter_owners[context.owner.index]
            if origin < scope.function_headers.len(),
                let present(signature) = scope.function_headers[origin].generics.as_view(),
                let present(ti) = try generic_parameter(bytes, parsed, ann, signature.names) {
                return match context.type_arguments[ti] {
                    GenericArgument.Named(Pointee.Scalar(s)) => present(ValueType.Concrete(s)),
                    GenericArgument.Named(Pointee.Product(p)) => present(ValueType.Product(p)),
                    GenericArgument.Named(Pointee.Enumeration(e)) => present(ValueType.Enumeration(e)),
                    GenericArgument.Named(Pointee.Store(id)) => present(store_value_type(context, id)),
                    GenericArgument.Optional(pt) => present(ValueType.Optional(try copy_payload_from_pointee(pt, ann.span))),
                    GenericArgument.Pointer(acc, pt) => present(ValueType.Pointer(mettle_types.ThinPointer(acc, pt))),
                    GenericArgument.Erased(shape) => present(ValueType.Erased(shape)),
                    GenericArgument.Store(id) => present(store_value_type(context, id)),
                    GenericArgument.Text => present(ValueType.Text(SliceBacking.Anonymous)),
                    GenericArgument.Slice(Pointee.Scalar(Scalar.U8)) => present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)),
                    GenericArgument.Slice(pt) => if let present(se) = SliceElement.from_pointee(pt) {
                        present(ValueType.TrackedSlice(se, SliceBacking.Anonymous))
                    } else { none },
                    _ => none
                }
            }
        }
        if let present(subs) = context.declarations[context.owner.module_index].member_substitutions.get(context.owner.index),
            let present(ident) = subs.get(sp) {
            return match *ident {
                TypeIdentity.Named(Pointee.Scalar(s)) => present(ValueType.Concrete(s)),
                TypeIdentity.Named(Pointee.Product(p)) => present(ValueType.Product(p)),
                TypeIdentity.Named(Pointee.Enumeration(e)) => present(ValueType.Enumeration(e)),
                TypeIdentity.Optional(pt) => present(ValueType.Optional(try copy_payload_from_pointee(pt, ann.span))),
                TypeIdentity.Pointer(acc, pt) => present(ValueType.Pointer(mettle_types.ThinPointer(acc, pt))),
                TypeIdentity.ErasedView(shape) => present(ValueType.Erased(shape)),
                TypeIdentity.Store(id) => present(ValueType.Store(id)),
                TypeIdentity.Text => present(ValueType.Text(SliceBacking.Anonymous)),
                TypeIdentity.Slice(Pointee.Scalar(Scalar.U8)) => present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)),
                TypeIdentity.Slice(pt) => if let present(se) = SliceElement.from_pointee(pt) {
                    present(ValueType.TrackedSlice(se, SliceBacking.Anonymous))
                } else { none },
                _ => none
            }
        }
    }
    if ann.kind.is(NodeKind.TypeSlice) && ann.children.end - ann.children.begin == 1u32 {
        if byte_slice_annotation(bytes, parsed, ann) { return present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) }
        if let success(pt) = capture product_pointee(context.sources, context.declarations, context.mounts,
            context.libraries, context.owner.module_index, none, node(parsed, child(parsed, ann, 0u32))),
            let present(se) = SliceElement.from_pointee(pt) {
            return present(ValueType.TrackedSlice(se, SliceBacking.Anonymous))
        }
        return none
    }
    if let success(ft) = capture product_field_type(context.sources, context.declarations, context.mounts,
        context.libraries, context.owner.module_index, none, ann) {
        return match ft {
            FieldType.Scalar(s) => present(ValueType.Concrete(s)),
            FieldType.Product(p) => present(ValueType.Product(p)),
            FieldType.Enumeration(e) => present(ValueType.Enumeration(e)),
            FieldType.Array(a) => present(ValueType.Array(a)),
            FieldType.ThinPointer(acc, pt) => present(ValueType.Pointer(mettle_types.ThinPointer(acc, pt))),
            FieldType.Optional(cp) => present(ValueType.Optional(cp)),
            FieldType.Text(_) => present(ValueType.Text(SliceBacking.Anonymous)),
            FieldType.Slice(Pointee.Scalar(Scalar.U8), SliceBacking.Static) | FieldType.Slice(Pointee.Scalar(Scalar.U8), SliceBacking.Parameter(_)) => present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)),
            FieldType.Slice(pt, SliceBacking.Parameter(_)) => if let present(se) = SliceElement.from_pointee(pt) {
                present(ValueType.TrackedSlice(se, SliceBacking.Anonymous))
            } else { none },
            FieldType.ByteSlicePointer(acc) => present(ValueType.ByteSlicePointer(acc)),
            FieldType.Store(id) => present(store_value_type(context, id)),
            _ => none
        }
    }
    none
}

fn resolve_scope_module<region r>(read context: Context<region r>, read body: Body, base: SyntaxNode, span: Span,
    start_scope: usize): usize throws CheckError {
    if start_scope == context.owner.module_index {
        return try module_target(context, body, base, span)
    }
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    var components = List<SyntaxNode>()
    var head = base
    while head.kind.is(NodeKind.Field) {
        components.push(node(parsed, child(parsed, head, 1u32)))
        head = node(parsed, child(parsed, head, 0u32))
    }
    if !head.kind.is(NodeKind.Name) { throw unsupported(span) }
    components.push(head)
    components.reverse()
    var scope = start_scope
    var first = 0usize
    let first_name = try name(bytes, parsed, components[0usize])
    let raw = read bytes[components[0usize].span.begin as usize..components[0usize].span.end as usize]
    var relative = raw == b"self" || raw == b"super"
    if let present(lib) = context.libraries.get(first_name) {
        scope = *lib
        first = 1usize
        relative = false
    } else if raw == b"self" {
        first = 1usize
    }
    for i in first..components.len() {
        let comp = components[i]
        let craw = read bytes[comp.span.begin as usize..comp.span.end as usize]
        if relative && craw == b"super" {
            let present(parent) = context.sources[scope].parent else {
                throw CheckError(CheckPhase.Name, span, "'super' escapes the package root")
            }
            scope = parent
            continue
        }
        relative = false
        let cname = try name(bytes, parsed, comp)
        if let present(link) = declared_module(context.sources, scope, cname) {
            scope = link.index
        } else if let present(imp) = context.declarations[scope].imports.get(cname), let present(idx) = imp.namespace {
            scope = idx
        } else {
            throw CheckError(CheckPhase.Name, span, "unresolved module")
        }
    }
    scope
}

fn generic_application_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId, item: SyntaxNode,
    callee: SyntaxNode, path: SyntaxNode, arguments: SyntaxNode, reachable: bool, mark: usize,
    capturing: bool, projecting: bool, expected_value: ValueType?): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let definition_scope = macro_reference_scope(context.source, path.span.begin)
    if !body.required_constant && try intrinsic_path(context, body, path, b"caller_location", definition_scope) {
        if body.default_argument { throw unsupported(callee.span) }
        let scope = if let present(definition) = definition_scope { definition } else { context.owner.module_index }
        let target = try caller_location(context, callee, arguments, scope)
        let result = present(ValueType.Product(target))
        body.record(id, Fact(result, present(Binding.CallerLocation(target)), none))
        return result
    }
    if let present((root, identity)) = take try type_query(context, path), unshadowed_core(context, body, root, definition_scope) {
        let ty = try type_query_annotation(parsed, callee, arguments)
        let (value, binding) = if identity {
            (ValueType.Concrete(Scalar.U64), Binding.TypeIdentity(try checked_type_identity(context, ty)))
        } else {
            if body.required_constant { throw unsupported(callee.span) }
            let target = try named_type_identity(context, ty)
            if let TypeIdentity.Named(Pointee.Product(product)) | TypeIdentity.Slice(Pointee.Product(product)) = target {
                let header = read context.declarations[product.module_index].products[product.index]
                if header.application.is_present() || (header.members.kind.is(NodeKind.TypeTuple) &&
                    !context.layouts[product.module_index][product.index].value_eligible) { throw unsupported(ty.span) }
            }
            (ValueType.Text(SliceBacking.Static), Binding.TypeName(target))
        }
        let result = present(value)
        body.record(id, Fact(result, present(binding), none))
        return result
    }
    if let present(bits) = try object_layout(context, body, callee, arguments) {
        if arguments.children.end - arguments.children.begin == 1u32 {
            let op_name = try name(bytes, parsed, node(parsed, child(parsed, path, 1u32)))
            let is_align = op_name.as_slice() == b"align_of_val"
            let operand_id = child(parsed, arguments, 0u32)
            let generics = node(parsed, child(parsed, callee, 1u32))
            let arg_node = node(parsed, child(parsed, generics, 0u32))
            let ann = node(parsed, child(parsed, arg_node, 0u32))
            let expected_op = try layout_operand_type(context, ann)
            let operand_val = try expression(context, mut body, operand_id, reachable, false, false, expected_op, false, false, true)
            if let present(exp_vt) = expected_op, operand_val.is_present() {
                try require_value_type(context, mut body, operand_val, exp_vt, node(parsed, operand_id).span)
            }
            let value = if operand_val.is_present() { present(ValueType.Concrete(Scalar.Usize)) } else { none }
            let is_erased = match operand_val {
                present(ValueType.Erased(_)) => true,
                present(ValueType.Store(tid)) => context.types.store.is_erased(store_unwrap_view(context, tid).0),
                _ => false
            }
            let constant = if is_erased { none } else { present(bits as u128) }
            body.record(id, Fact(value, present(Binding.SizeOfVal(if is_align { 1u8 } else { 0u8 }, operand_id)), constant))
            return value
        }
        if bits == 0xfffffffffffffffe_u64 || bits == 0xfffffffffffffffd_u64 {
            let owned = bits == 0xfffffffffffffffe_u64
            let value = present(ValueType.Concrete(Scalar.Bool))
            body.record(id, Fact(value, present(Binding.Ext(21u8, owned as u8, NodeId(0u32), NodeId(0u32), NodeId(0u32))), none))
            return value
        }
        let value = present(ValueType.Concrete(Scalar.Usize))
        body.record(id, Fact(value, none, present(bits as u128)))
        return value
    }
    let types = node(parsed, child(parsed, callee, 1u32))
    let ref_scope = if let present(scope) = definition_scope { scope } else { context.owner.module_index }
    let generic_product_origin = {
        var m_idx = ref_scope
        var id_node = path
        var ok = true
        if path.kind.is(NodeKind.Field) {
            match capture resolve_scope_module(context, body, node(parsed, child(parsed, path, 0u32)), path.span, ref_scope) {
                success(m) => { m_idx = m; id_node = node(parsed, child(parsed, path, 1u32)) },
                failure(_) => { ok = false }
            }
        } else if !path.kind.is(NodeKind.Name) { ok = false }
        if ok, let success(sp) = take capture name(bytes, parsed, id_node),
            let success(present(NominalType.Product(origin))) = capture visible_nominal(context, m_idx, sp, path.span),
            !context.declarations[origin.module_index].products[origin.index].parameters.is_empty() {
            present(origin)
        } else { none }
    }
    if let present(origin) = generic_product_origin {
        let scope = ref_scope
        let exp_prod = match expected_value {
            present(ValueType.Product(ep)) => present(ep),
            present(ValueType.Store(tid)) => store_product_id(context, tid),
            _ => none
        }
        let expected_matching = if let present(ep) = exp_prod,
            let present(app) = context.declarations[ep.module_index].products[ep.index].application.as_view(),
            app.origin.is(origin) { present(ep) } else { none }
        let product = if let present(ep) = expected_matching { ep } else {
            let present(product_ref) = context.declarations[context.owner.module_index].product_applications.get(callee.span.begin) else {
                body.product_demand = present(ProductDemand.GenericApplyProduct(scope, child(parsed, item, 0u32), callee.span))
                throw unsupported(callee.span)
            }
            *product_ref
        }
        if let present(ctor_decl) = context.declarations[product.module_index].constructors.get(product.index) {
            let present(fn_idx) = context.declarations[ctor_decl.module_index].definition_ids[ctor_decl.index] else {
                throw unsupported(callee.span)
            }
            let target = FunctionId(ctor_decl.module_index, fn_idx)
            let signature = read context.declarations[target.module_index].functions[target.index]
            let supplied = (arguments.children.end - arguments.children.begin) as usize
            if supplied != signature.parameters.len() {
                throw CheckError(CheckPhase.Type, item.span, "function argument count does not match its parameters")
            }
            var completes = true
            for pos in 0usize..supplied {
                let arg = child(parsed, arguments, pos as u32)
                completes = (try call_argument(context, mut body, arg, reachable && completes, signature.parameters[pos])) && completes
            }
            let result = if completes { present(ValueType.Product(product)) } else { none }
            body.record(id, Fact(result, present(Binding.Function(target)), none))
            return result
        }
        if has_generic_extension_member(context.sources, context.declarations, context.package_mounts,
            context.libraries, product, b"".to_vec(), true) {
            body.product_demand = present(ProductDemand.GenericConstructor(product, callee.span))
            throw unsupported(callee.span)
        }
        let state = read context.layouts[product.module_index][product.index]
        let supplied = (arguments.children.end - arguments.children.begin) as usize
        if supplied != state.fields.len() {
            throw CheckError(CheckPhase.Type, item.span, "product constructor argument count does not match its fields")
        }
        var completes = true
        for pos in 0usize..supplied {
            let arg = child(parsed, arguments, pos as u32)
            let expected = try value_field_type(state.fields[pos].field_type, node(parsed, arg).span)
            let actual = try expression(context, mut body, arg, reachable && completes, expected.is_byte_view(), false, present(expected))
            if !coerce_placeholder_value(context, mut body, arg, actual, expected) {
                try require_value_type(context, mut body, actual, expected, node(parsed, arg).span)
            }
            completes = completes && actual.is_present()
        }
        let result = if completes { present(ValueType.Product(product)) } else { none }
        body.record(id, Fact(result, present(Binding.Construct(product)), none))
        return result
    }
    if body.required_constant || (definition_scope.is_present() && ref_scope != context.owner.module_index) {
        let declaration = if let present(method) = try static_method_path(context, mut body, path) { method } else {
            var module_index = ref_scope
            var identifier = path
            if path.kind.is(NodeKind.Field) {
                module_index = try resolve_scope_module(context, body, node(parsed, child(parsed, path, 0u32)), path.span, ref_scope)
                identifier = node(parsed, child(parsed, path, 1u32))
            } else if !path.kind.is(NodeKind.Name) { throw unsupported(path.span) }
            let spelling = try name(bytes, parsed, identifier)
            if path.kind.is(NodeKind.Name) && context.resolve(body, spelling).is_present() {
                throw CheckError(CheckPhase.Type, path.span, "expression is not callable")
            }
            try function_target(context, module_index, spelling, path.span)
        }
        if body.required_constant && !is_const_function(context, declaration) {
            throw CheckError(CheckPhase.Feature, callee.span, "unsupported expression in native required constant")
        }
        let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
        let present(generic) = header.generics.as_view() else {
            throw CheckError(CheckPhase.Type, path.span, "function does not take type arguments")
        }
        if generic.implicit_read { throw unsupported(types.span) }
        let value = try specialize_typed_call(context, mut body, NodeId(id.index), declaration, generic, present(types),
            arguments, reachable, mark, capturing, projecting, expected_value)
        body.record(id, Fact(value, none, none))
        return value
    }
    let value = try specialize_call(context, mut body, NodeId(id.index), path, types, arguments, reachable, mark, capturing, projecting, expected_value)
    body.record(id, Fact(value, none, none))
    return value
}

fn stable_read_result<region r>(read context: Context<region r>, read body: Body, id: NodeId): SliceBacking? {
    let parsed = read context.source.syntax
    let id = ungroup(parsed, id)
    let item = node(parsed, id)
    if !item.kind.is(NodeKind.Call) { return none }
    let present(fact) = checked_fact(body, id) else { return none }
    let present(Binding.Function(target)) = fact.binding else { return none }
    let signature = read context.declarations[target.module_index].functions[target.index]
    if !signature.result.is_receiver_borrow() { return none }
    let callee = node(parsed, child(parsed, item, 0u32))
    let arguments = node(parsed, child(parsed, item, 1u32))
    let count = (arguments.children.end - arguments.children.begin) as usize
    let method = callee.kind.is(NodeKind.Field) && signature.parameters.len() == count + 1usize
    let result_source = if signature.result_source.is_present() { signature.result_source }
        else { signature.result.region_parameter() }
    let source = if let present(slot) = result_source, let present(actual) = body.view_arguments.get((id.index, slot)) {
        *actual
    } else if method && (result_source.is_none() || result_source == present(0usize)) {
        child(parsed, callee, 0u32)
    } else if let present(slot) = result_source, slot >= (method as usize), slot - (method as usize) < count {
        child(parsed, arguments, (slot - (method as usize)) as u32)
    } else { return none }
    if let present(root) = body.mutable_arguments.get(source.index) {
        match *root {
            super.super.MutArgument.Parameter(index) => {
                let parameter = context.declarations[context.owner.module_index].functions[context.owner.index].parameters[index]
                present(if parameter.is_receiver_borrow() { SliceBacking.Parameter(index) } else { SliceBacking.Anonymous })
            },
            super.super.MutArgument.Temporary(_) => none,
            _ => present(SliceBacking.Anonymous)
        }
    } else { none }
}

fn read_argument_backing<region r>(read context: Context<region r>, read body: Body, id: NodeId, span: Span): SliceBacking throws CheckError {
    if let present(source) = body.mutable_arguments.get(id.index) {
        match *source {
            super.super.MutArgument.Parameter(index) => {
                if context.declarations[context.owner.module_index].functions[context.owner.index].parameters[index].is_receiver_borrow() {
                    return SliceBacking.Parameter(index)
                }
            },
            super.super.MutArgument.Temporary(operand) => {
                let present(backing) = stable_read_result(context, body, operand) else {
                    throw CheckError(CheckPhase.Region, span, "borrowed result requires a stable backing place")
                }
                return backing
            },
            _ => {}
        }
    }
    SliceBacking.Anonymous
}

// Summarize a writeback in terms of formal slots, independently of
// declaration order. Only a write on every returning path kills the old loan.
// Effects form a transfer function: keep the caller's old source on
// bypass paths and add the input only on paths where it reaches the exit.
copy type WriteEffect { keeps: bool; adds: bool }
extend WriteEffect {
    fn sequence(next: WriteEffect): WriteEffect {
        WriteEffect(self.keeps && next.keeps, next.adds || (next.keeps && self.adds))
    }
    fn either(other: WriteEffect): WriteEffect {
        WriteEffect(self.keeps || other.keeps, self.adds || other.adds)
    }
}

fn input_slot<region r>(read context: Context<region r>, target: FunctionId, id: NodeId): usize? throws CheckError {
    let source = source_file(context.sources, target.module_index)
    let parsed = read source.syntax
    let scope = read context.declarations[target.module_index]
    let params = read scope.parameters[scope.parameter_owners[target.index]]
    var cursor = id
    loop {
        let arg = node(parsed, ungroup(parsed, cursor))
        if arg.kind.is(NodeKind.Unary) {
            let op = try operator_span(parsed, arg)
            let word = read source.bytes.as_slice()[op.begin as usize..op.end as usize]
            if word != b"read" && word != b"mut" && word != b"*" { return none }
            cursor = child(parsed, arg, 0u32)
            continue
        }
        if !arg.kind.is(NodeKind.Name) { return none }
        let spelling = try name(source.bytes.as_slice(), parsed, arg)
        // Resolve the innermost preceding binding. Following its initializer
        // strictly decreases the source position, including for shadowing.
        var enclosing = scope.functions[target.index].body
        var prior_binding: NodeId? = none
        loop {
            let part = node(parsed, enclosing)
            var inner: NodeId? = none
            for pos in part.children.begin..part.children.end {
                let candidate = parsed.children[pos as usize]
                let statement = node(parsed, candidate)
                if statement.span.begin <= arg.span.begin && statement.span.end >= arg.span.end {
                    inner = present(candidate)
                    break
                }
                if !part.kind.is(NodeKind.Block) || statement.span.end > arg.span.begin ||
                    !statement.kind.is(NodeKind.Binding) || statement.children.end - statement.children.begin < 2u32 { continue }
                let pattern = node(parsed, child(parsed, statement, 0u32))
                if pattern.kind.is(NodeKind.Name), (try name(source.bytes.as_slice(), parsed, pattern)) == spelling {
                    prior_binding = present(parsed.children[(statement.children.end - 1u32) as usize])
                }
            }
            let present(nested) = inner else { break }
            enclosing = nested
        }
        if let present(previous) = prior_binding, node(parsed, previous).span.begin < arg.span.begin {
            cursor = previous
            continue
        }
        if spelling.as_slice() == b"self", scope.functions[target.index].parameters.len() > 0usize { return present(0usize) }
        let present(slot) = params.get(spelling) else { return none }
        return present(*slot)
    }
}

fn forwarded_projection<region r>(read context: Context<region r>, target: FunctionId, id: NodeId,
    dest: usize, read field: [List<u8>]): usize? throws CheckError {
    let source = source_file(context.sources, target.module_index)
    let parsed = read source.syntax
    var base = ungroup(parsed, id)
    if node(parsed, base).kind.is(NodeKind.Unary) {
        base = ungroup(parsed, child(parsed, node(parsed, base), 0u32))
    }
    var depth = 0usize
    var cursor = base
    while node(parsed, cursor).kind.is(NodeKind.Field) {
        cursor = ungroup(parsed, child(parsed, node(parsed, cursor), 0u32))
        depth += 1usize
    }
    if depth > field.len() || (try input_slot(context, target, cursor)) != present(dest) { return none }
    var pos = depth
    while pos > 0usize {
        pos -= 1usize
        let projection = node(parsed, base)
        let member = node(parsed, child(parsed, projection, 1u32))
        if (try name(source.bytes.as_slice(), parsed, member)).as_slice() != field[pos].as_slice() { return none }
        base = ungroup(parsed, child(parsed, projection, 0u32))
    }
    present(depth)
}

fn forwarded_target<region r>(read context: Context<region r>, target: FunctionId,
    callee: SyntaxNode): (FunctionId, NodeId?)? throws CheckError {
    let source = source_file(context.sources, target.module_index)
    let parsed = read source.syntax
    var owner = target.module_index
    var member = callee
    if callee.kind.is(NodeKind.Field) {
        let base = child(parsed, callee, 0u32)
        member = node(parsed, child(parsed, callee, 1u32))
        if let present(slot) = try input_slot(context, target, base) {
            let params = read context.declarations[owner].functions[target.index].parameters
            if slot >= params.len() { return none }
            let DataType.Place(Pointee.Product(product), _) = params[slot] else { return none }
            let present(method) = try super.super.resolution.name_lookup.visible_inherent_method(
                context.sources, context.declarations, owner, InherentOwner.Product(product), member, true) else { return none }
            let present(index) = context.declarations[method.module_index].definition_ids[method.index] else { return none }
            return present((FunctionId(method.module_index, index), present(base)))
        }
        let prefix = node(parsed, base)
        if !prefix.kind.is(NodeKind.Name) { return none }
        let spelling = try name(source.bytes.as_slice(), parsed, prefix)
        if let present(link) = declared_module(context.sources, owner, spelling) { owner = link.index }
        else if let present(entry) = context.declarations[owner].imports.get(spelling),
            let present(module_index) = entry.namespace { owner = module_index }
        else { return none }
    }
    if !member.kind.is(NodeKind.Name) { return none }
    let spelling = try name(source.bytes.as_slice(), parsed, member)
    let scope = read context.declarations[owner]
    let decl = if let present(found_decl) = scope.names.get(spelling) { FunctionDeclaration(owner, *found_decl) }
        else if let present(entry) = scope.imports.get(spelling), let present(imported) = entry.function { imported }
        else { return none }
    let definitions = read context.declarations[decl.module_index].definition_ids
    if decl.index >= definitions.len() { return none }
    let present(index) = definitions[decl.index] else { return none }
    present((FunctionId(decl.module_index, index), none))
}

fn derives_from<region r>(read context: Context<region r>, target: FunctionId, id: NodeId,
    input: usize): bool throws CheckError {
    let source = source_file(context.sources, target.module_index)
    let parsed = read source.syntax
    let item = node(parsed, id)
    if item.kind.is(NodeKind.Name) { return (try input_slot(context, target, id)) == present(input) }
    if item.kind.is(NodeKind.Field) || item.kind.is(NodeKind.Index) {
        return try derives_from(context, target, child(parsed, item, 0u32), input)
    }
    if item.kind.is(NodeKind.Block) || item.kind.is(NodeKind.NamedArgument) {
        if item.children.begin == item.children.end { return false }
        return try derives_from(context, target, parsed.children[(item.children.end - 1u32) as usize], input)
    }
    if item.kind.is(NodeKind.Call) && item.children.end - item.children.begin == 2u32 {
        let callee = node(parsed, child(parsed, item, 0u32))
        let args = node(parsed, child(parsed, item, 1u32))
        if let present((next, recv)) = try forwarded_target(context, target, callee) {
            let signature = read context.declarations[next.module_index].functions[next.index]
            let origin = if signature.result_source.is_present() { signature.result_source } else { signature.result.region_parameter() }
            if let present(slot) = origin {
                if slot == 0usize, let present(base) = recv { return try derives_from(context, target, base, input) }
                let pos = slot - (recv.is_present() as usize)
                if pos < (args.children.end - args.children.begin) as usize {
                    return try derives_from(context, target, child(parsed, args, pos as u32), input)
                }
            }
        }
    }
    let first = if item.kind.is(NodeKind.If) || item.kind.is(NodeKind.Match) { 1u32 } else { 0u32 }
    for pos in (item.children.begin + first)..item.children.end {
        if try derives_from(context, target, parsed.children[pos as usize], input) { return true }
    }
    false
}

// No returning path is distinct from a returning path that overwrites
// the field with a different argument. This is the bottom of the solver.
fn alternatives(left: WriteEffect?, right: WriteEffect?): WriteEffect? {
    let present(a) = left else { return right }
    let present(b) = right else { return left }
    present(a.either(b))
}

fn followed_by(first: WriteEffect?, second: WriteEffect?): WriteEffect? {
    let present(a) = first else { return none }
    let present(b) = second else { return none }
    present(a.sequence(b))
}

copy type WriteFlow { normal: WriteEffect?; returned: WriteEffect? }
extend WriteFlow {
    fn sequence(next: WriteFlow): WriteFlow {
        WriteFlow(followed_by(self.normal, next.normal),
            alternatives(self.returned, followed_by(self.normal, next.returned)))
    }

    fn either(other: WriteFlow): WriteFlow {
        WriteFlow(alternatives(self.normal, other.normal), alternatives(self.returned, other.returned))
    }
}

fn unchanged_flow(): WriteFlow { WriteFlow(present(WriteEffect(true, false)), none) }

// A query is relative to the original destination path. A forwarded
// projection consumes a prefix, so the set of keys stays finite even for
// mutually recursive calls that reorder their formal arguments.
copy type WriteQuery {
    target: FunctionId
    dest: usize
    input: usize
    offset: usize
    answer: WriteEffect?
}

fn query_slot(mut queries: List<WriteQuery>, target: FunctionId, dest: usize, input: usize, offset: usize): usize {
    for pos in 0usize..queries.len() {
        let query = queries[pos]
        if query.target.module_index == target.module_index && query.target.index == target.index &&
            query.dest == dest && query.input == input && query.offset == offset { return pos }
    }
    let slot = queries.len()
    queries.push(WriteQuery(target, dest, input, offset, none))
    slot
}

fn solve_writes<region r>(read context: Context<region r>, target: FunctionId, dest: usize,
    input: usize, read field: [List<u8>]): WriteEffect throws CheckError {
    var queries = List<WriteQuery>()
    let _ = query_slot(mut queries, target, dest, input, 0usize)
    var changed = true
    while changed {
        changed = false
        let count = queries.len()
        for pos in 0usize..count {
            let q = queries[count - pos - 1usize]
            let signature = read context.declarations[q.target.module_index].functions[q.target.index]
            let flow = try view_effect(context, q.target, signature.body, q.dest, q.input,
                read field[q.offset..field.len()], q.offset, mut queries)
            let next = alternatives(q.answer, alternatives(flow.normal, flow.returned))
            let present(value) = next else { continue }
            if let present(old) = q.answer, old.keeps == value.keeps && old.adds == value.adds { continue }
            queries[count - pos - 1usize].answer = present(value)
            changed = true
        }
        changed = changed || count != queries.len()
    }
    if let present(answer) = queries[0usize].answer { answer } else { WriteEffect(true, false) }
}

fn view_effect<region r>(read context: Context<region r>, target: FunctionId, id: NodeId, dest: usize,
    input: usize, read field: [List<u8>], offset: usize, mut queries: List<WriteQuery>): WriteFlow throws CheckError {
    let source = source_file(context.sources, target.module_index)
    let parsed = read source.syntax
    let item = node(parsed, id)
    let count = item.children.end - item.children.begin
    if item.kind.is(NodeKind.Block) {
        var flow = unchanged_flow()
        for pos in item.children.begin..item.children.end {
            if flow.normal.is_none() { break }
            let part = parsed.children[pos as usize]
            let statement = node(parsed, part)
            if statement.kind.is(NodeKind.Break) || statement.kind.is(NodeKind.Continue) { break }
            let written = try view_effect(context, target, part, dest, input, field, offset, mut queries)
            flow = flow.sequence(written)
        }
        return flow
    }
    if item.kind.is(NodeKind.Throw) { return WriteFlow(none, none) }
    if item.kind.is(NodeKind.Return) {
        let value = if count == 0u32 { unchanged_flow() } else {
            try view_effect(context, target, child(parsed, item, 0u32), dest, input, field, offset, mut queries)
        }
        return WriteFlow(none, alternatives(value.normal, value.returned))
    }
    if item.kind.is(NodeKind.If) && count >= 2u32 {
        let left = try view_effect(context, target, child(parsed, item, 1u32), dest, input, field, offset, mut queries)
        let right = if count == 3u32 {
            try view_effect(context, target, child(parsed, item, 2u32), dest, input, field, offset, mut queries)
        } else { unchanged_flow() }
        return left.either(right)
    }
    if item.kind.is(NodeKind.Match) && count > 1u32 {
        var joined = WriteFlow(none, none)
        for pos in (item.children.begin + 1u32)..item.children.end {
            let arm = node(parsed, parsed.children[pos as usize])
            if arm.children.begin == arm.children.end { continue }
            let branch = parsed.children[(arm.children.end - 1u32) as usize]
            let alternative = try view_effect(context, target, branch, dest, input, field, offset, mut queries)
            joined = joined.either(alternative)
        }
        return joined
    }
    if count > 0u32 && (item.kind.is(NodeKind.While) || item.kind.is(NodeKind.For) || item.kind.is(NodeKind.Binding) ||
        item.kind.is(NodeKind.Loop) || item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.Unsafe) || item.kind.is(NodeKind.Unary)) {
        let nested = try view_effect(context, target, parsed.children[(item.children.end - 1u32) as usize],
            dest, input, field, offset, mut queries)
        if item.kind.is(NodeKind.While) || item.kind.is(NodeKind.For) { return unchanged_flow().either(nested) }
        return nested
    }
    if item.kind.is(NodeKind.Assign) && count == 2u32 {
        let lhs = child(parsed, item, 0u32)
        if (try forwarded_projection(context, target, lhs, dest, field)).is_present() {
            let adds = try derives_from(context, target, child(parsed, item, 1u32), input)
            return WriteFlow(present(WriteEffect(false, adds)), none)
        }
    }
    if !item.kind.is(NodeKind.Call) || count != 2u32 { return unchanged_flow() }
    let callee = node(parsed, child(parsed, item, 0u32))
    let present((next, recv)) = try forwarded_target(context, target, callee) else {
        var passes_dest = false
        var passes_input = false
        if callee.kind.is(NodeKind.Field) {
            let base = child(parsed, callee, 0u32)
            passes_dest = (try forwarded_projection(context, target, base, dest, field)).is_present()
            passes_input = try derives_from(context, target, base, input)
        }
        let args = node(parsed, child(parsed, item, 1u32))
        for pos in args.children.begin..args.children.end {
            let actual = parsed.children[pos as usize]
            let arg = if node(parsed, actual).kind.is(NodeKind.NamedArgument) {
                child(parsed, node(parsed, actual), 1u32)
            } else { actual }
            if (try forwarded_projection(context, target, arg, dest, field)).is_present() { passes_dest = true }
            if try derives_from(context, target, arg, input) { passes_input = true }
        }
        return WriteFlow(present(WriteEffect(true, passes_dest && passes_input)), none)
    }
    let scope = read context.declarations[next.module_index]
    let params = read scope.parameters[scope.parameter_owners[next.index]]
    let args = node(parsed, child(parsed, item, 1u32))
    var projection_depth = 0usize
    var forwarded_dest: usize? = none
    var sources = List<usize>()
    if let present(base) = recv {
        let slot = try input_slot(context, target, base)
        if slot == present(dest) { forwarded_dest = present(0usize) }
        if slot == present(input) { sources.push(0usize) }
    }
    for pos in args.children.begin..args.children.end {
        var arg = parsed.children[pos as usize]
        var index = (pos - args.children.begin) as usize + (recv.is_present() as usize)
        let actual = node(parsed, arg)
        if actual.kind.is(NodeKind.NamedArgument) {
            let arg_name = node(parsed, child(parsed, actual, 0u32))
            let present(named) = params.get(try name(source.bytes.as_slice(), parsed, arg_name)) else { continue }
            index = *named
            arg = child(parsed, actual, 1u32)
        }
        if let present(depth) = try forwarded_projection(context, target, arg, dest, field) {
            forwarded_dest = present(index)
            projection_depth = depth
        }
        if try derives_from(context, target, arg, input) { sources.push(index + 0usize) }
    }
    let present(d) = forwarded_dest else { return unchanged_flow() }
    // A callee can kill a previous write even when that source is not
    // forwarded. The one-past-last slot denotes an absent input.
    if sources.is_empty() { sources.push(scope.functions[next.index].parameters.len()) }
    var result: WriteEffect? = none
    for slot in sources.as_slice() {
        let pos = query_slot(mut queries, next, d, slot, offset + projection_depth)
        result = alternatives(result, queries[pos].answer)
    }
    WriteFlow(result, none)
}

fn argument_path<region r>(read context: Context<region r>, mut body: Body, id: NodeId): PlacePath? throws CheckError {
    let parsed = read context.source.syntax
    var operand = id
    if let present(arg) = body.mutable_arguments.get(id.index) {
        match *arg {
            super.super.MutArgument.Local(slot, _) => { return present(PlacePath(PlaceRoot(false, slot), List<usize>())) },
            super.super.MutArgument.Parameter(slot) => { return present(PlacePath(PlaceRoot(true, slot), List<usize>())) },
            super.super.MutArgument.Projected(base) => { operand = base },
            _ => { return none }
        }
    }
    let item = node(parsed, operand)
    if item.kind.is(NodeKind.Unary) { operand = child(parsed, item, 0u32) }
    let present(place) = try checked_place(context, mut body, operand) else { return none }
    present(PlacePath(place.path.root, place.path.fields.as_slice().to_vec()))
}

// Propagate the origins of a returned aggregate even when the call is
// wrapped in another constructor or used as an assignment RHS.
fn result_loans<region r>(read context: Context<region r>, mut body: Body, result: DataType,
    read inputs: List<(usize, NodeId, DataType)>, origin: usize?, span: Span): Unit throws CheckError {
    let product = match result {
        DataType.Product(p) | DataType.RegionProduct(p, _) | DataType.Optional(mettle_types.CopyPayload.Product(p)) => p,
        DataType.Store(tid) => {
            let present(p) = store_product_id(context, store_unwrap_view(context, tid).0) else { return }
            p
        },
        _ => { return }
    }
    var fields = List<usize>()
    try result_fields(context, mut body, product, inputs, origin, span, mut fields)
}

fn result_fields<region r>(read context: Context<region r>, mut body: Body, product: ProductId,
    read inputs: List<(usize, NodeId, DataType)>, origin: usize?, span: Span, mut prefix: List<usize>): Unit throws CheckError {
    let fields = read context.layouts[product.module_index][product.index].fields
    for index in 0usize..fields.len() {
        if let FieldType.Product(nested) = fields[index].field_type {
            prefix.push(index + 0usize)
            try result_fields(context, mut body, nested, inputs, origin, span, mut prefix)
            let _ = prefix.pop()
            continue
        }
        let present(DataType.Place(Pointee.Scalar(scalar), access)) =
            super.places.stored_scalar_view(context, product, index) else { continue }
        prefix.push(index + 0usize)
        let key = body.exclusive_loans.field_path(prefix.as_slice())
        for entry in inputs.as_slice() {
            if let present(selected) = origin, selected != entry.0 { continue }
            if let DataType.Place(Pointee.Scalar(other), mode) = entry.2 {
                if !scalar.is(other) { continue }
                if let PointerAccess.Mut = access, let PointerAccess.Read = mode { continue }
                let present(path) = try argument_path(context, mut body, entry.1) else {
                    if let present(arg) = body.mutable_arguments.get(entry.1.index),
                        let super.super.MutArgument.StaticScalar(_, _) = *arg { continue }
                    throw CheckError(CheckPhase.Ownership, span, "returned view escapes a temporary argument")
                }
                let slot = body.exclusive_loans.mark()
                body.exclusive_loans.acquire(path, if let PointerAccess.Mut = access { LoanMode.Exclusive } else { LoanMode.Shared })
                body.exclusive_loans.set_path(slot, key)
            } else if let DataType.Product(_) | DataType.RegionProduct(_, _) | DataType.Place(Pointee.Product(_), _) | DataType.Erased(_) = entry.2,
                let present(path) = try argument_path(context, mut body, entry.1) {
                if path.root.parameter {
                    let slot = body.exclusive_loans.mark()
                    body.exclusive_loans.acquire(path, LoanMode.Shared)
                    body.exclusive_loans.set_path(slot, key)
                } else {
                    let saved = body.exclusive_loans.projected(path.root.index, path.fields.as_slice())
                    for loan in saved.as_slice() {
                        let source = body.exclusive_loans.source_path(loan)
                        let slot = body.exclusive_loans.mark()
                        body.exclusive_loans.acquire(source, loan.mode)
                        body.exclusive_loans.set_path(slot, key)
                    }
                }
            }
        }
        let _ = prefix.pop()
    }
}

fn indirect_target(read body: Body, callee: NodeId): FunctionId? {
    let present(fact) = checked_fact(body, callee) else { return none }
    if let present(Binding.FunctionAddress(target)) = fact.binding { return present(target) }
    if let present(Binding.Local(slot)) = fact.binding,
        let present(target) = body.exclusive_loans.call_targets.get(slot) { return present(*target) }
    none
}

fn dispatched_target(read table: mettle_types.ErasedTable, owner: usize, slot: usize): FunctionId? {
    if table.shape == owner && slot < table.functions.len() {
        let function = table.functions[slot]
        return present(FunctionId(function.module_index, function.index))
    }
    for parent in table.parents.as_slice() {
        if let present(target) = dispatched_target(parent, owner, slot) { return present(target) }
    }
    none
}

internal fn erased_effects<region r>(read context: Context<region r>, mut body: Body, id: NodeId, base: NodeId,
    args: SyntaxNode, offset: usize, owner: usize, slot: usize): Unit throws CheckError {
    let method = read context.declarations[0usize].erased_shapes[owner].methods[slot]
    if let present(fact) = checked_fact(body, ungroup(context.source.syntax, base)),
        let present(Binding.Local(binding)) = fact.binding,
        let present(source) = body.exclusive_loans.erased_sources.get(binding),
        let present(info) = body.erasures.get(source.index), let present(table) = info.table.as_view(),
        let present(target) = dispatched_target(table, owner, slot) {
        let signature = read context.declarations[target.module_index].functions[target.index]
        if signature.parameters.len() == method.parameters.len() + 1usize {
            var inputs = List<(usize, NodeId, DataType)>()
            inputs.push((0usize, *source, signature.parameters[0usize]))
            for pos in 0usize..method.parameters.len() {
                let actual = child(context.source.syntax, args, (pos + offset) as u32)
                inputs.push((pos + 1usize, actual, signature.parameters[pos + 1usize]))
            }
            var sources = List<NodeId>()
            let group = context.declarations[target.module_index].view_sources.get(signature.declaration.index)
            for entry in inputs.as_slice() {
                let selected = if let present(set) = group { set.contains(entry.0) }
                    else if let present(origin) = signature.result_source { origin == entry.0 }
                    else { entry.0 == 0usize }
                if selected {
                    let actual = entry.1
                    sources.push(actual)
                }
            }
            let _ = body.exclusive_loans.call_sources.insert(id.index + 0u32, take sources)
            try apply_view_effects(context, mut body, present(target), inputs, args.span)
            try result_loans(context, mut body, signature.result, inputs, signature.result_source, args.span)
            return
        }
    }
    // Use the declaration of the interface method, not a witness chosen
    // for its layout. The receiver occupies slot zero in the contract.
    let (module_index, interface_index) = context.declarations[0usize].erased_interfaces[owner]
    let table = read context.declarations[module_index].interfaces
    let source = source_file(context.sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    for declaration in table.method_declarations(interface_index) {
        let success(shape) = capture interfaces.method_shape(bytes, parsed, node(parsed, declaration)) else { continue }
        if shape.name.as_slice() != method.name.as_slice() || shape.parameters.len() != method.parameters.len() { continue }
        var inputs = List<(usize, NodeId, DataType)>()
        var outputs = List<(usize, NodeId, DataType)>()
        var sources = List<NodeId>()
        let result = node(parsed, shape.result)
        let explicit = result.kind.is(NodeKind.TypeSources)
        for pos in 0usize..(method.parameters.len() + 1usize) {
            let actual = if pos == 0usize { base } else {
                child(context.source.syntax, args, (pos - 1usize + offset) as u32)
            }
            let descriptor = if pos == 0usize { DataType.Erased(owner) } else { method.parameters[pos - 1usize] }
            var selected = !explicit && pos == 0usize
            if explicit {
                for index in (result.children.begin + 1u32)..result.children.end {
                    let origin = node(parsed, parsed.children[index as usize])
                    if !origin.kind.is(NodeKind.Name) { continue }
                    if let present(slot_index) = shape.locals.get(try name(bytes, parsed, origin)),
                        *slot_index == pos { selected = true }
                }
            }
            if selected {
                outputs.push((pos, actual, descriptor))
                let copied = actual
                sources.push(copied)
            }
            if pos > 0usize, let DataType.Place(Pointee.Scalar(_), _) = descriptor {
                let param = node(parsed, shape.parameters[pos - 1usize])
                let at = super.super.declaration.declaration_syntax.parameter_annotation(parsed, param)
                let annotation = node(parsed, child(parsed, param, at))
                if !annotation.kind.is(NodeKind.TypeSources) { continue }
                if annotation.children.end - annotation.children.begin == 2u32 {
                    let origin = node(parsed, child(parsed, annotation, 1u32))
                    let binder = node(parsed, child(parsed, param, 0u32))
                    if origin.kind.is(NodeKind.Name), (try name(bytes, parsed, origin)) == (try name(bytes, parsed, binder)) { continue }
                }
            }
            inputs.push((pos, actual, descriptor))
        }
        let _ = body.exclusive_loans.call_sources.insert(id.index + 0u32, take sources)
        try apply_view_effects(context, mut body, none, inputs, args.span)
        try result_loans(context, mut body, method.result, outputs, none, args.span)
        for entry in outputs.as_slice() {
            if let DataType.Erased(_) | DataType.Place(_, _) = method.result,
                let present(fact) = checked_fact(body, entry.1), let present(Binding.Local(binding)) = fact.binding {
                body.exclusive_loans.inherit_loans(binding)
            }
        }
        if method.mutable { try retained_by_erased(context, mut body, base, inputs, args.span) }
        return
    }
    throw unsupported(args.span)
}

// An unresolved mutable receiver can keep contained views even when
// its own access is call-local. Carry them for the lifetime of the
// receiver, and reject a local origin escaping through a parameter.
fn retained_by_erased<region r>(read context: Context<region r>, mut body: Body, base: NodeId,
    read inputs: List<(usize, NodeId, DataType)>, span: Span): Unit throws CheckError {
    let present(dest) = try argument_path(context, mut body, base) else { return }
    for entry in inputs.as_slice() {
        if entry.0 == 0usize { continue }
        let present(path) = try argument_path(context, mut body, entry.1) else { continue }
        if dest.root.parameter == path.root.parameter && dest.root.index == path.root.index { continue }
        if let DataType.Place(Pointee.Scalar(_), access) = entry.2 {
            let mode = if let PointerAccess.Mut = access { LoanMode.Exclusive } else { LoanMode.Shared }
            try super.places.write_view(mut body, dest.root, 0usize, path, mode, false, span)
        } else if !path.root.parameter {
            let saved = body.exclusive_loans.projected(path.root.index, path.fields.as_slice())
            for loan in saved.as_slice() {
                let origin = body.exclusive_loans.source_path(loan)
                try super.places.write_view(mut body, dest.root, 0usize, origin, loan.mode, false, span, false)
            }
        }
    }
}

fn apply_view_effects<region r>(read context: Context<region r>, mut body: Body, target: FunctionId?,
    read inputs: List<(usize, NodeId, DataType)>, span: Span, conditional: bool = false): Unit throws CheckError {
    for entry in inputs.as_slice() {
        let DataType.Place(Pointee.Product(product), PointerAccess.Mut) = entry.2 else { continue }
        if inputs.len() < 2usize { continue }
        let present(dest) = try argument_path(context, mut body, entry.1) else { continue }
        if !dest.root.parameter && body.exclusive_loans.holder_end(dest.root.index).is_none() { continue }
        var indices = dest.fields.as_slice().to_vec()
        var names = List<List<u8>>()
        try apply_product_effects(context, mut body, target, inputs, span, dest.root, entry.0, product, mut indices, mut names, conditional)
    }
}

fn apply_product_effects<region r>(read context: Context<region r>, mut body: Body, target: FunctionId?,
    read inputs: List<(usize, NodeId, DataType)>, span: Span, holder: PlaceRoot, d: usize, product: ProductId,
    mut indices: List<usize>, mut names: List<List<u8>>, conditional: bool): Unit throws CheckError {
    let fields = read context.layouts[product.module_index][product.index].fields
    for field_index in 0usize..fields.len() {
        if let FieldType.Product(nested) = fields[field_index].field_type {
            indices.push(field_index + 0usize)
            names.push(fields[field_index].name.as_slice().to_vec())
            try apply_product_effects(context, mut body, target, inputs, span, holder, d, nested, mut indices, mut names, conditional)
            let _ = indices.pop()
            let _ = names.pop()
            continue
        }
        let present(DataType.Place(Pointee.Scalar(scalar), access)) =
            super.places.stored_scalar_view(context, product, field_index) else { continue }
        indices.push(field_index + 0usize)
        names.push(fields[field_index].name.as_slice().to_vec())
        var replaced = false
        for entry in inputs.as_slice() {
            if entry.0 == d { continue }
            let aggregate = if let DataType.Place(Pointee.Scalar(other), input_access) = entry.2 {
                if !scalar.is(other) { continue }
                if let PointerAccess.Mut = access, let PointerAccess.Read = input_access { continue }
                false
            } else {
                match entry.2 {
                    DataType.Product(_) | DataType.RegionProduct(_, _) | DataType.Place(Pointee.Product(_), _) | DataType.Erased(_) => true,
                    _ => { continue }
                }
            }
            let effect = if let present(fn_id) = target {
                try solve_writes(context, fn_id, d, entry.0, names.as_slice())
            } else { WriteEffect(true, true) }
            if !effect.adds { continue }
            let definite = !conditional && !effect.keeps && !replaced
            let mode = if let PointerAccess.Mut = access { LoanMode.Exclusive } else { LoanMode.Shared }
            let present(path) = try argument_path(context, mut body, entry.1) else {
                if let present(arg) = body.mutable_arguments.get(entry.1.index),
                    let super.super.MutArgument.StaticScalar(_, _) = *arg { continue }
                throw CheckError(CheckPhase.Ownership, span, "stored view escapes temporary storage")
            }
            let key = body.exclusive_loans.field_path(indices.as_slice())
            if aggregate && !path.root.parameter {
                let loans = body.exclusive_loans.projected(path.root.index, path.fields.as_slice())
                for loan in loans.as_slice() {
                    let source = body.exclusive_loans.source_path(loan)
                    try super.places.write_view(mut body, holder, key, source, mode, definite && !replaced, span, false)
                    replaced = replaced || definite
                }
            } else {
                try super.places.write_view(mut body, holder, key, path, mode, definite, span)
                replaced = replaced || definite
            }
        }
        let _ = indices.pop()
        let _ = names.pop()
    }
}

// `Within<region s>` lets a callee keep the views of a generic argument in
// storage reachable from any other parameter that carries `s`.
fn region_word(value: u8): bool {
    (value >= b'a' && value <= b'z') || (value >= b'A' && value <= b'Z') ||
        (value >= b'0' && value <= b'9') || value == b'_'
}

fn next_word(read text: [u8], from: usize): (usize, usize)? {
    var begin = from
    while begin < text.len() && !region_word(text[begin]) { begin += 1usize }
    if begin == text.len() { return none }
    var end = begin
    while end < text.len() && region_word(text[end]) { end += 1usize }
    present((begin, end))
}

fn carries_region(read text: [u8], read wanted: [u8]): bool {
    var cursor = 0usize
    var named = false
    var sources = false
    while let present((begin, end)) = next_word(text, cursor) {
        let word = read text[begin..end]
        if word == wanted && (named || sources) { return true }
        named = word == b"region"
        sources = sources || word == b"from"
        cursor = end
    }
    false
}

fn within_bounds(read bytes: [u8], read parsed: Parsed, list: SyntaxNode, read subject: [u8],
    mut found: List<(List<u8>, List<u8>)>): Unit {
    for pos in list.children.begin..list.children.end {
        let bound = node(parsed, parsed.children[pos as usize])
        let text = read bytes[bound.span.begin as usize..bound.span.end as usize]
        var cursor = 0usize
        var within = false
        while let present((begin, end)) = next_word(text, cursor) {
            let word = read text[begin..end]
            cursor = end
            if within {
                if word == b"region", let present((first, last)) = next_word(text, cursor) {
                    found.push((subject.to_vec(), text[first..last].to_vec()))
                }
                break
            }
            within = word == b"Within"
        }
    }
}

fn within_declared(read bytes: [u8], read parsed: Parsed, item: SyntaxNode,
    mut found: List<(List<u8>, List<u8>)>): Unit {
    for pos in item.children.begin..item.children.end {
        let part = node(parsed, parsed.children[pos as usize])
        if !part.kind.is(NodeKind.GenericParameters) && !part.kind.is(NodeKind.Constraints) { continue }
        for at in part.children.begin..part.children.end {
            let entry = node(parsed, parsed.children[at as usize])
            if entry.children.end - entry.children.begin < 2u32 { continue }
            let subject = node(parsed, child(parsed, entry, 0u32))
            let list = node(parsed, child(parsed, entry, 1u32))
            if !list.kind.is(NodeKind.Bounds) { continue }
            within_bounds(bytes, parsed, list, read bytes[subject.span.begin as usize..subject.span.end as usize], mut found)
        }
    }
}

// (source, destination) parameter slots of a direct callee.
fn within_flows<region r>(read context: Context<region r>, target: FunctionId): List<(usize, usize)> {
    let source = source_file(context.sources, target.module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let signature = read context.declarations[target.module_index].functions[target.index]
    let item = node(parsed, signature.declaration)
    var bounds = List<(List<u8>, List<u8>)>()
    within_declared(bytes, parsed, item, mut bounds)
    var extension: SyntaxNode? = none
    if let present(root_id) = parsed.root {
        let root = node(parsed, root_id)
        for pos in root.children.begin..root.children.end {
            let outer = node(parsed, parsed.children[pos as usize])
            if outer.kind.is(NodeKind.Extension) && outer.span.begin <= item.span.begin && outer.span.end >= item.span.end {
                within_declared(bytes, parsed, outer, mut bounds)
                extension = present(outer)
            }
        }
    }
    var flows = List<(usize, usize)>()
    if bounds.is_empty() { return take flows }
    var annotations = List<SyntaxNode>()
    for pos in item.children.begin..item.children.end {
        let list = node(parsed, parsed.children[pos as usize])
        if !list.kind.is(NodeKind.Parameters) { continue }
        for at in list.children.begin..list.children.end {
            let parameter = node(parsed, parsed.children[at as usize])
            let slot = super.super.declaration.declaration_syntax.parameter_annotation(parsed, parameter)
            if slot >= parameter.children.end - parameter.children.begin { continue }
            annotations.push(node(parsed, child(parsed, parameter, slot)))
        }
    }
    if signature.parameters.len() < annotations.len() { return take flows }
    let offset = signature.parameters.len() - annotations.len()
    for bound in bounds.as_slice() {
        for from_pos in 0usize..annotations.len() {
            let annotation = annotations[from_pos]
            if read bytes[annotation.span.begin as usize..annotation.span.end as usize] != bound.0.as_slice() { continue }
            for to_pos in 0usize..annotations.len() {
                let other = annotations[to_pos]
                if to_pos != from_pos && carries_region(read bytes[other.span.begin as usize..other.span.end as usize], bound.1.as_slice()) {
                    flows.push((from_pos + offset, to_pos + offset))
                }
            }
            // An implicit receiver carries the regions of its extended type.
            if offset == 1usize, let present(outer) = extension {
                for pos in outer.children.begin..outer.children.end {
                    let part = node(parsed, parsed.children[pos as usize])
                    if part.kind.is(NodeKind.TypeApply) || part.kind.is(NodeKind.TypeName),
                        carries_region(read bytes[part.span.begin as usize..part.span.end as usize], bound.1.as_slice()) {
                        flows.push((from_pos + offset, 0usize))
                        break
                    }
                }
            }
        }
    }
    take flows
}

fn names_place(read parsed: Parsed, id: NodeId): bool {
    var cursor = ungroup(parsed, id)
    if node(parsed, cursor).kind.is(NodeKind.Unary) {
        cursor = ungroup(parsed, child(parsed, node(parsed, cursor), 0u32))
    }
    node(parsed, cursor).kind.is(NodeKind.Name) || node(parsed, cursor).kind.is(NodeKind.Field)
}

// Views reachable from a retained argument stay borrowed for as long as the
// destination can be used.
fn retain_within<region r>(read context: Context<region r>, mut body: Body, read flows: List<(usize, usize)>,
    read inputs: List<(usize, NodeId, DataType)>, read temporaries: List<(usize, PlacePath, LoanMode)>,
    span: Span): Unit throws CheckError {
    let parsed = read context.source.syntax
    for flow in flows.as_slice() {
        var actual: NodeId? = none
        var destination: NodeId? = none
        for entry in inputs.as_slice() {
            if entry.0 == flow.0 { actual = present(entry.1) }
            if entry.0 == flow.1 { destination = present(entry.1) }
        }
        let present(from_id) = actual else { continue }
        let present(to_id) = destination else { continue }
        var views = List<(PlacePath, LoanMode)>()
        var closure: u32? = none
        if let present(fact) = checked_fact(body, ungroup(context.source.syntax, from_id)),
            let present(ValueType.Closure(id)) = fact.scalar { closure = present(id.index) }
        if let present(id) = closure {
            if let present(paths) = body.closure_loans.get(id) {
                for path in paths.as_slice() {
                    views.push((PlacePath(path.0.root, path.0.fields.as_slice().to_vec()), path.1))
                }
            }
        } else if names_place(parsed, from_id),
            let present(path) = try argument_path(context, mut body, from_id), !path.root.parameter {
            let saved = body.exclusive_loans.projected(path.root.index, path.fields.as_slice())
            for loan in saved.as_slice() {
                views.push((body.exclusive_loans.source_path(loan), loan.mode))
            }
        }
        for borrowed in temporaries.as_slice() {
            if borrowed.0 != flow.0 { continue }
            views.push((PlacePath(borrowed.1.root, borrowed.1.fields.as_slice().to_vec()), borrowed.2))
        }
        if views.is_empty() { continue }
        let present(dest) = try argument_path(context, mut body, to_id) else { continue }
        for view in views.as_slice() {
            var origins = List<(PlacePath, LoanMode)>()
            if !view.0.root.parameter {
                let saved = body.exclusive_loans.projected(view.0.root.index, view.0.fields.as_slice())
                for loan in saved.as_slice() {
                    origins.push((body.exclusive_loans.source_path(loan), loan.mode))
                }
            }
            if origins.is_empty() {
                origins.push((PlacePath(view.0.root, view.0.fields.as_slice().to_vec()), view.1))
            }
            for origin in origins.as_slice() {
                let path = PlacePath(origin.0.root, origin.0.fields.as_slice().to_vec())
                // A parameter outlives every local, and a closure parameter
                // outlives the locals of its closure.
                if !path.root.parameter {
                    var outlived = dest.root.parameter
                    if let present(boundary) = body.exclusive_loans.closure_params.get(dest.root.index),
                        !dest.root.parameter && path.root.index >= *boundary { outlived = true }
                    if outlived { throw CheckError(CheckPhase.Ownership, span, "stored view escapes its local source") }
                }
                if !dest.root.parameter && body.exclusive_loans.holder_end(dest.root.index).is_present() {
                    try super.places.write_view(mut body, dest.root, 0usize, path, origin.1, false, span, false)
                } else {
                    body.exclusive_loans.pin(dest.root, path, origin.1, span)
                }
            }
        }
    }
}

// Whether a parameter of a function in this module is declared with a mode.
fn declared_mode<region r>(read context: Context<region r>, target: FunctionId, slot: usize,
    read wanted: [u8]): bool? throws CheckError {
    if target.module_index != context.owner.module_index { return none }
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let signature = read context.declarations[target.module_index].functions[target.index]
    let function = node(parsed, signature.declaration)
    for pos in function.children.begin..function.children.end {
        let list = node(parsed, parsed.children[pos as usize])
        if !list.kind.is(NodeKind.Parameters) { continue }
        let at = list.children.begin + (slot as u32)
        if at >= list.children.end { return none }
        let parameter = node(parsed, parsed.children[at as usize])
        let present(operation) = parameter.operation else { return present(false) }
        let word = parsed.tokens[operation as usize].span
        return present(read bytes[word.begin as usize..word.end as usize] == wanted)
    }
    none
}

// Whether an expression is an explicit `read` or `mut` borrow of a local.
internal fn borrows_local<region r>(read context: Context<region r>, read body: Body, id: NodeId): bool throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let item = node(parsed, ungroup(parsed, id))
    if !item.kind.is(NodeKind.Unary) { return false }
    let op = try operator_span(parsed, item)
    let word = read bytes[op.begin as usize..op.end as usize]
    if word != b"mut" && word != b"read" { return false }
    let operand = node(parsed, ungroup(parsed, child(parsed, item, 0u32)))
    if !operand.kind.is(NodeKind.Name) { return false }
    let present(entry) = context.resolve(body, try name(bytes, parsed, operand)) else { return false }
    let present(Binding.Local(_)) = present(entry.binding) else { return false }
    true
}

// A `take` parameter consumes a named scalar as well as an owned value.
fn move_taken_copies<region r>(read context: Context<region r>, mut body: Body, target: FunctionId,
    read inputs: List<(usize, NodeId, DataType)>): Unit throws CheckError {
    let parsed = read context.source.syntax
    for input in inputs.as_slice() {
        if (try declared_mode(context, target, input.0 + 0usize, b"take")) != present(true) { continue }
        let actual = ungroup(parsed, input.1)
        if !node(parsed, actual).kind.is(NodeKind.Name) { continue }
        let present(fact) = checked_fact(body, actual) else { continue }
        let present(Binding.Local(slot)) = fact.binding else { continue }
        let present(ValueType.Concrete(_)) = fact.scalar else { continue }
        body.record(actual, Fact(fact.scalar, present(Binding.TakeLocal(slot)), none))
        let _ = body.taken_places.insert((false, slot))
    }
}

fn check_direct_arguments<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    target: FunctionId, arguments: SyntaxNode, first: usize, value_receiver: bool, reachable: bool,
    mark: usize, capturing: bool, scoped_argument: bool, span: Span, callee_span: Span): (ValueType?, Binding) throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let signature = read context.declarations[target.module_index].functions[target.index]
    let mutable_result = if signature.result_source.is_present(), let DataType.Place(Pointee.Product(_), PointerAccess.Mut) = signature.result {
        if let present(initializer) = body.receiver_loan_initializer, initializer.index == id.index {
            true
        } else {
            throw unsupported(span)
        }
    } else { false }
    var result_type = signature.result
    if first == 1usize, result_type.region_parameter() == present(0usize) {
        let callee = node(parsed, child(parsed, node(parsed, id), 0u32))
        let base = child(parsed, callee, 0u32)
        let parameter = signature.parameters[0usize]
        let backing = if parameter.is_receiver_borrow() {
            try read_argument_backing(context, body, base, span)
        } else {
            let present(fact) = checked_fact(body, base) else { throw unsupported(span) }
            let present(actual) = fact.scalar else { throw unsupported(span) }
            let present(operand) = actual.region_operand() else { throw unsupported(span) }
            let present(backing) = parameter.call_backing(operand) else {
                throw CheckError(CheckPhase.Type, span, "receiver does not match the region parameter type")
            }
            backing
        }
        let present(resolved) = result_type.with_backing(backing) else { throw unsupported(span) }
        result_type = resolved
    }
    if body.default_argument && (signature.error.is_present() || signature.track_caller) {
        throw unsupported(callee_span)
    }
    let variadic = if let present(symbol) = signature.c_symbol.as_view() { symbol.variadic } else { false }
    try require_call_safety(signature.unsafe_call || variadic, body.unsafe_context, span)
    let callee_source = source_file(context.sources, target.module_index)
    let callee_features = super.super.declaration.source_items.function_target_features(
        callee_source.bytes.as_slice(), callee_source.syntax, node(callee_source.syntax, signature.declaration))
    if !callee_features.is_empty() {
        let caller_decl = context.declarations[context.owner.module_index].functions[context.owner.index].declaration
        let caller_features = super.super.declaration.source_items.function_target_features(
            context.source.bytes.as_slice(), context.source.syntax, node(context.source.syntax, caller_decl))
        for required in callee_features.as_slice() {
            let req = required.as_slice()
            if super.super.declaration.source_items.baseline_target_feature(req) { continue }
            var established = false
            for avail in caller_features.as_slice() {
                if avail.as_slice() == req { established = true; break }
                if avail.as_slice() == b"avx2" && (req == b"avx" || req == b"sse4.2" || req == b"sse4.1" || req == b"ssse3" || req == b"sse3") {
                    established = true; break
                }
                if avail.as_slice() == b"avx" && (req == b"sse4.2" || req == b"sse4.1" || req == b"ssse3" || req == b"sse3") {
                    established = true; break
                }
            }
            if !established {
                throw CheckError(CheckPhase.Feature, span, "target operation/call requires established target feature availability")
            }
        }
    }
    let target_scope = read context.declarations[target.module_index]
    let hdr_idx = target_scope.parameter_owners[target.index]
    let ctor_product = if hdr_idx < target_scope.function_headers.len() {
        target_scope.function_headers[hdr_idx].constructor
    } else { none }
    let target_params = read target_scope.parameters[hdr_idx]
    let supplied = (arguments.children.end - arguments.children.begin) as usize + first
    let required = if let present(defaults) = signature.defaults { defaults.first_parameter } else { signature.parameters.len() }
    let arg_count = (arguments.children.end - arguments.children.begin) as usize
    var seen_named = false
    var assigned = List<bool>()
    for _ in 0usize..signature.parameters.len() { assigned.push(false) }
    for ai in 0usize..first {
        if ai < assigned.len() { assigned[ai] = true }
    }
    var resolved_slots = List<usize>()
    for ai in 0usize..arg_count {
        let argument = child(parsed, arguments, ai as u32)
        let arg_span = node(parsed, argument).span
        if node(parsed, argument).kind.is(NodeKind.NamedArgument) {
            seen_named = true
            let nnode = node(parsed, child(parsed, node(parsed, argument), 0u32))
            let present(slot) = target_params.get(try name(bytes, parsed, nnode)) else {
                if let present(product) = ctor_product {
                    let base_id = if let present(app) = context.declarations[product.module_index].products[product.index].application.as_view() {
                        app.origin
                    } else { product }
                    let bname = context.declarations[base_id.module_index].products[base_id.index].name.as_slice()
                    body.detail = alloc.string.from_text("no constructor of '")
                    body.detail.push_str(alloc.string.String.from_utf8_lossy(bname).as_text())
                    body.detail.push_str("' accepts this argument shape")
                    throw CheckError(CheckPhase.Type, span, "no constructor accepts this argument shape")
                }
                throw CheckError(CheckPhase.Type, arg_span, "unknown or excess argument")
            }
            if *slot >= signature.parameters.len() || *slot < first {
                if let present(product) = ctor_product {
                    let base_id = if let present(app) = context.declarations[product.module_index].products[product.index].application.as_view() {
                        app.origin
                    } else { product }
                    let bname = context.declarations[base_id.module_index].products[base_id.index].name.as_slice()
                    body.detail = alloc.string.from_text("no constructor of '")
                    body.detail.push_str(alloc.string.String.from_utf8_lossy(bname).as_text())
                    body.detail.push_str("' accepts this argument shape")
                    throw CheckError(CheckPhase.Type, span, "no constructor accepts this argument shape")
                }
                throw CheckError(CheckPhase.Type, arg_span, "unknown or excess argument")
            }
            if assigned[*slot] {
                throw CheckError(CheckPhase.Type, arg_span, "duplicate argument")
            }
            assigned[*slot] = true
            resolved_slots.push(*slot)
        } else {
            if seen_named {
                throw CheckError(CheckPhase.Type, arg_span, "positional arguments must precede named arguments")
            }
            let slot = first + ai
            if !variadic && slot >= signature.parameters.len() {
                if let present(product) = ctor_product {
                    let base_id = if let present(app) = context.declarations[product.module_index].products[product.index].application.as_view() {
                        app.origin
                    } else { product }
                    let bname = context.declarations[base_id.module_index].products[base_id.index].name.as_slice()
                    body.detail = alloc.string.from_text("no constructor of '")
                    body.detail.push_str(alloc.string.String.from_utf8_lossy(bname).as_text())
                    body.detail.push_str("' accepts this argument shape")
                    throw CheckError(CheckPhase.Type, span, "no constructor accepts this argument shape")
                }
                throw CheckError(CheckPhase.Type, arg_span, "unknown or excess argument")
            }
            if slot < assigned.len() { assigned[slot] = true }
            resolved_slots.push(slot)
        }
    }
    for req in first..required {
        if req < assigned.len() && !assigned[req] {
            if let present(product) = ctor_product {
                let base_id = if let present(app) = context.declarations[product.module_index].products[product.index].application.as_view() {
                    app.origin
                } else { product }
                let bname = context.declarations[base_id.module_index].products[base_id.index].name.as_slice()
                body.detail = alloc.string.from_text("no constructor of '")
                body.detail.push_str(alloc.string.String.from_utf8_lossy(bname).as_text())
                body.detail.push_str("' accepts this argument shape")
                throw CheckError(CheckPhase.Type, span, "no constructor accepts this argument shape")
            }
            for entry in target_params {
                if entry.value == req {
                    body.detail = alloc.string.from_text("missing required argument '")
                    body.detail.push_str(alloc.string.String.from_utf8_lossy(entry.key.as_slice()).as_text())
                    body.detail.push_str("'")
                    break
                }
            }
            throw CheckError(CheckPhase.Type, span, "function argument count does not match its parameters")
        }
    }
    // Keep the argument chosen by parameter resolution. A named argument
    // need not occupy the same position as its source parameter.
    let origin = if signature.result_source.is_present() { signature.result_source }
        else { signature.result.region_parameter() }
    if let present(source) = origin {
        if first == 1usize && source == 0usize {
            let callee = node(parsed, child(parsed, node(parsed, id), 0u32))
            let _ = body.view_arguments.insert((id.index + 0u32, 0usize), child(parsed, callee, 0u32))
        }
        for ai in 0usize..resolved_slots.len() {
            let slot = resolved_slots[ai]
            if slot != source {
                let present(group) = context.declarations[target.module_index].view_sources.get(signature.declaration.index) else { continue }
                if !group.contains(slot) { continue }
            }
            let argument = child(parsed, arguments, ai as u32)
            let actual = if node(parsed, argument).kind.is(NodeKind.NamedArgument) {
                child(parsed, node(parsed, argument), 1u32)
            } else { argument }
            let _ = body.view_arguments.insert((id.index + 0u32, slot), actual)
        }
    }
    var completes = true
    var format_slot = 0usize
    let flows = within_flows(context, target)
    var argument_marks = List<usize>()
    for index in first..supplied {
        if !flows.is_empty() { argument_marks.push(body.exclusive_loans.mark()) }
        let argument = child(parsed, arguments, (index - first) as u32)
        let span = node(parsed, argument).span
        let param_index = resolved_slots[index - first]
        if param_index >= signature.parameters.len() {
            if node(parsed, argument).kind.is(NodeKind.NamedArgument) {
                throw CheckError(CheckPhase.Type, span, "unknown or excess argument")
            }
            let actual = try expression(context, mut body, argument, reachable && completes)
            if let present(value) = actual { body.c_varargs.push((span, value)) }
            else { completes = false }
            continue
        }
        let parameter = signature.parameters[param_index]
        if let present((SliceElement.Product(product), origin)) = parameter.slice(),
            let present(literal) = try readonly_array(context.source, argument) {
            if signature.error.is_present() || signature.result.is_scalar(Scalar.Never) ||
                signature.c_symbol.is_present() || supplied != signature.parameters.len() {
                throw unsupported(span)
            }
            let scoped = if let SliceBacking.Parameter(source) = origin {
                if !scoped_argument || signature.result.region_parameter() != present(source) {
                    throw CheckError(CheckPhase.Region, span, "array backing must stay within its enclosing consuming call")
                }
                true
            } else { false }
            let array = node(parsed, literal)
            let count = (array.children.end - array.children.begin) as usize
            if count == 0usize { throw CheckError(CheckPhase.Type, array.span, "cannot infer element type of empty array") }
            let present(layout) = context.layouts[product.module_index][product.index].layout else { throw unsupported(span) }
            if !layout.array_fits(count) {
                throw CheckError(CheckPhase.Type, array.span, "array size exceeds target address space")
            }
            let expected = ValueType.Product(product)
            var evaluated = true
            for position in array.children.begin..array.children.end {
                let element = parsed.children[position as usize]
                let actual = try expression(context, mut body, element, reachable && completes && evaluated,
                    false, false, present(expected))
                try require_value_type(context, mut body, actual, expected, node(parsed, element).span)
                evaluated = evaluated && actual.is_present()
            }
            let tracked = if scoped {
                let backing = SliceBacking.Temporary(literal.index)
                let DataType.RegionProduct(descriptor, _) = result_type else { throw unsupported(span) }
                result_type = DataType.RegionProduct(descriptor, backing)
                ValueType.TrackedSlice(SliceElement.Product(product), backing)
            } else { ValueType.TrackedSlice(SliceElement.Product(product), SliceBacking.Anonymous) }
            let result = if evaluated { present(tracked) } else { none }
            let binding = if scoped { Binding.ScopedArray(literal) } else { Binding.ArrayArgument(literal) }
            body.record(argument, Fact(result, present(binding), none))
            completes = completes && evaluated
            continue
        }
        if let present(source) = parameter.region_parameter() {
            let consumes_descriptor = match parameter {
                DataType.RegionProduct(_, SliceBacking.Parameter(_)) => true,
                _ => false
            }
            let actual = if format_slot < signature.format_parameters.len() && signature.format_parameters[format_slot] == index {
                format_slot += 1usize
                try format_argument(context, mut body, argument, parameter)
            } else {
                var operand = argument
                if consumes_descriptor {
                    let outer = node(parsed, ungroup(parsed, argument))
                    if outer.kind.is(NodeKind.Unary) {
                        let access = try operator_span(parsed, outer)
                        if read bytes[access.begin as usize..access.end as usize] == b"read" {
                            operand = child(parsed, outer, 0u32)
                        }
                    }
                }
                let value = try expression(context, mut body, operand, reachable && completes, parameter.is_byte_view(),
                    false, present(ValueType.from_data(parameter)), false, false, false, consumes_descriptor,
                    if parameter.is_byte_view() { ArrayOperand.ReadArgument } else { ArrayOperand.None })
                record_read_wrappers(mut body, parsed, argument, operand, value)
                value
            }
            if let present(value) = actual {
                let present(found) = value.region_operand() else {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the region parameter type")
                }
                let present(backing) = parameter.call_backing(found) else {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the region parameter type")
                }
                if let SliceBacking.Temporary(_) = backing, supplied != signature.parameters.len() {
                    throw unsupported(span)
                }
                if result_type.region_parameter() == present(source) {
                    if let SliceBacking.Temporary(_) = backing, !scoped_argument {
                        throw CheckError(CheckPhase.Region, span, "array-backed result escapes the consuming call")
                    }
                    let present(resolved) = result_type.with_backing(backing) else { throw unsupported(span) }
                    result_type = resolved
                }
            }
            completes = completes && actual.is_present()
            continue
        }
        let scoped_bytes = supplied == signature.parameters.len() &&
            !signature.result.is_receiver_borrow() && signature.result.region_backing().is_none()
        // Only `take` consumes; other arguments borrow a value that needs no drop.
        let borrowed = if let DataType.Product(product) = parameter {
            (try declared_mode(context, target, param_index + 0usize, b"take")) == present(false) &&
                context.declarations[product.module_index].products[product.index].destructor_function.is_none()
        } else { false }
        completes = (try call_argument(context, mut body, argument, reachable && completes, parameter, scoped_bytes, borrowed)) && completes
        if reachable && completes && borrowed {
            let given = node(parsed, ungroup(parsed, argument))
            if given.kind.is(NodeKind.Name),
                let present(entry) = context.resolve(body, try name(bytes, parsed, given)),
                let present(root) = super.super.place_key(entry.binding) {
                let empty = alloc.vec.List<usize>()
                try body.check_unloaned(root, empty.as_slice(), span, true, LoanMode.Shared)
                body.exclusive_loans.acquire(PlacePath(root, alloc.vec.List<usize>()), LoanMode.Shared)
            }
        }
        // A borrowed result passed on by reference stays live until this call
        // activates its receiver.
        let by_reference = (if let DataType.Place(_, _) = parameter { true } else { false }) ||
            (try declared_mode(context, target, param_index + 0usize, b"read")) == present(true)
        if reachable && completes && by_reference,
            let present(borrow) = super.statement_checks.call_borrows(context, body, argument), borrow.1 {
            let paths = try super.places.scalar_view_paths(context, body, argument)
            for path in paths.as_slice() {
                body.exclusive_loans.acquire(PlacePath(path.root, path.fields.as_slice().to_vec()), LoanMode.Shared)
            }
        }
        if parameter.is_receiver_borrow() && result_type.region_parameter() == present(param_index) {
            let backing = try read_argument_backing(context, body, argument, span)
            let present(resolved) = result_type.with_backing(backing) else { throw unsupported(span) }
            result_type = resolved
        }
    }
    if reachable && completes { try body.exclusive_loans.check_activation(mark, callee_span) }
    // Borrows made by an inline argument, before the call releases them.
    var temporaries = List<(usize, PlacePath, LoanMode)>()
    if !flows.is_empty() {
        argument_marks.push(body.exclusive_loans.mark())
        for position in 0usize..(argument_marks.len() - 1usize) {
            let slot = resolved_slots[position]
            var retained = false
            for flow in flows.as_slice() { if flow.0 == slot { retained = true } }
            if !retained { continue }
            let saved = body.exclusive_loans.snapshot_range(argument_marks[position], argument_marks[position + 1usize])
            for loan in saved.as_slice() {
                temporaries.push((slot + 0usize, body.exclusive_loans.source_path(loan), loan.mode))
            }
        }
    }
    body.exclusive_loans.release_to(mark)
    if reachable && completes {
        var inputs = List<(usize, NodeId, DataType)>()
        if first == 1usize && !signature.parameters.is_empty() {
            let callee = node(parsed, child(parsed, node(parsed, id), 0u32))
            inputs.push((0usize, child(parsed, callee, 0u32), signature.parameters[0usize]))
        }
        for ai in 0usize..resolved_slots.len() {
            let slot = resolved_slots[ai]
            if slot >= signature.parameters.len() { continue }
            let arg = child(parsed, arguments, ai as u32)
            let actual = if node(parsed, arg).kind.is(NodeKind.NamedArgument) {
                child(parsed, node(parsed, arg), 1u32)
            } else { arg }
            inputs.push((slot, actual, signature.parameters[slot]))
        }
        let implementation = if signature.is_c_import() { none } else { present(target) }
        if reachable { try move_taken_copies(context, mut body, target, inputs) }
        try apply_view_effects(context, mut body, implementation, inputs, span, capturing)
        try result_loans(context, mut body, result_type, inputs, origin, span)
        try retain_within(context, mut body, flows, inputs, temporaries, span)
    }
    if reachable && completes && first == 1usize,
        let present(initializer) = body.receiver_loan_initializer, initializer.index == id.index,
        let DataType.Optional(mettle_types.CopyPayload.Store(tid)) = signature.result,
        let present((_, false, exclusive)) = store_deref_info(context, tid) {
        // A lending iterator cannot be advanced while an exclusive item is
        // live. Retain the iterator's source too, even after its last call.
        let callee = node(parsed, child(parsed, node(parsed, id), 0u32))
        let receiver_id = ungroup(parsed, child(parsed, callee, 0u32))
        if let present(place) = try checked_place(context, mut body, receiver_id) {
            let mode = if exclusive { LoanMode.Exclusive } else { LoanMode.Shared }
            try body.check_unloaned(place.path.root, place.path.fields.as_slice(), span, true, mode)
            body.exclusive_loans.acquire(place.path, mode)
            if !place.path.root.parameter { body.exclusive_loans.inherit_loans(place.path.root.index) }
        }
    }
    if mutable_result && reachable && completes {
        let present(source) = origin else { throw unsupported(span) }
        let present(actual) = body.view_arguments.get((id.index, source)) else { throw unsupported(span) }
        let argument = node(parsed, ungroup(parsed, *actual))
        let operand = if argument.kind.is(NodeKind.Unary) {
            let access = try operator_span(parsed, argument)
            if read bytes[access.begin as usize..access.end as usize] != b"mut" { throw unsupported(access) }
            ungroup(parsed, child(parsed, argument, 0u32))
        } else if first == 1usize && source == 0usize { ungroup(parsed, *actual) }
        else { throw unsupported(argument.span) }
        let present(place) = try checked_place(context, mut body, operand) else { throw unsupported(argument.span) }
        if !place.path.root.parameter && body.receiver_loan_locals.contains(place.path.root.index) {
            throw unsupported(argument.span)
        }
        try loan_place(mut body, place, operand, operand, argument.span, reachable, LoanMode.Exclusive, false)
    }
    let binding = if let present(error) = signature.error {
        if capturing {
            let ok = if let present(p) = signature.result.effect_payload() { p }
                else if signature.result.is_scalar(Scalar.Never) { EffectPayload.Value(mettle_types.CopyPayload.Scalar(Scalar.Never)) }
                else { throw unsupported(span) }
            let err = if let present(p) = error.effect_payload() { p }
                else { throw unsupported(span) }
            if let EffectPayload.BorrowedBytes = ok {
                let diagnostic = CheckError(CheckPhase.Region, span, "capture of a borrowed receiver slice requires an immediate match")
                let present(scoped) = body.scoped_slice_capture else { throw diagnostic }
                if first != 1usize || scoped.index != id.index { throw diagnostic }
                let callee = node(parsed, child(parsed, node(parsed, id), 0u32))
                let receiver_id = child(parsed, callee, 0u32)
                let present(place) = try checked_place(context, mut body, receiver_id) else {
                    throw CheckError(CheckPhase.Region, span, "captured receiver slice requires a stable receiver place")
                }
                try body.check_unloaned(place.path.root, place.path.fields.as_slice(), span, reachable, LoanMode.Shared)
                if reachable && completes { body.exclusive_loans.acquire(place.path, LoanMode.Shared) }
            }
            let outcome = OutcomeType(ok, err)
            let result = if completes { present(ValueType.Outcome(outcome)) } else { none }
            return (result, Binding.CaptureCall(target, outcome, value_receiver))
        }
        if !body.propagating {
            throw CheckError(CheckPhase.Effects, span, "throwing call requires try or capture")
        }
        try body.add_effect(error, span)
        Binding.ThrowingCall(target, error, value_receiver)
    } else if value_receiver { Binding.ValueReceiverCall(target) } else { Binding.Function(target) }
    let result = if completes && !signature.result.is_scalar(Scalar.Never) {
        let is_ctor = {
            let target_scope = read context.declarations[target.module_index]
            let hdr_idx = target_scope.parameter_owners[target.index]
            hdr_idx < target_scope.function_headers.len() && target_scope.function_headers[hdr_idx].constructor.is_present()
        }
        var res_val = if is_ctor, let DataType.Place(Pointee.Product(_), PointerAccess.Mut) = result_type {
            ValueType.from_data(result_type)
        } else { ValueType.from_result(result_type) }
        if let ValueType.Pointer(pt) = res_val, let Pointee.Scalar(Scalar.U8 | Scalar.Usize) = pt.pointee {
            let target_scope = read context.declarations[target.module_index]
            let hdr_idx = target_scope.parameter_owners[target.index]
            if hdr_idx < target_scope.function_headers.len() {
                let target_src = source_file(context.sources, target.module_index)
                let target_parsed = read target_src.syntax
                let target_bytes = target_src.bytes.as_slice()
                let res_ann = node(target_parsed, target_scope.function_headers[hdr_idx].result)
                if res_ann.kind.is(NodeKind.TypePointer) && res_ann.children.end > res_ann.children.begin {
                    let inner_ann = node(target_parsed, child(target_parsed, res_ann, 0u32))
                    if inner_ann.kind.is(NodeKind.TypePointer) && inner_ann.children.end > inner_ann.children.begin {
                        let inner_acc = try thin_pointer_access(target_bytes, target_parsed, inner_ann)
                        let inner_pt_node = node(target_parsed, child(target_parsed, inner_ann, 0u32))
                        let target_mounts = read context.package_mounts[context.sources[target.module_index].package_index]
                        let inner_pt = if inner_pt_node.kind.is(NodeKind.TypePointer) || inner_pt_node.kind.is(NodeKind.TypeCallable) ||
                            inner_pt_node.kind.is(NodeKind.TypeSlice) || inner_pt_node.kind.is(NodeKind.TypeErased) {
                            Pointee.Scalar(Scalar.U8)
                        } else {
                            try product_pointee(context.sources, context.declarations, target_mounts, context.libraries,
                                target.module_index, none, inner_pt_node)
                        }
                        res_val = ValueType.DoublePointer(pt.access, mettle_types.ThinPointer(inner_acc, inner_pt))
                    } else if inner_ann.kind.is(NodeKind.TypeName),
                        let present(subs) = target_scope.member_substitutions.get(target.index) {
                        let sp = read target_bytes[inner_ann.span.begin as usize..inner_ann.span.end as usize]
                        if let present(found_sub) = subs.get(sp.to_vec()),
                            let TypeIdentity.Pointer(inner_acc, inner_pt) = *found_sub {
                            res_val = ValueType.DoublePointer(pt.access, mettle_types.ThinPointer(inner_acc, inner_pt))
                        }
                    }
                }
            }
        }
        present(res_val)
    } else { none }
    (result, binding)
}

// Owner construction (`heap x`, `shared x`, `local shared x`, `pinned heap x`): the seed parser
// desugars it to a call of the alloc constructor (bootstrap/syntax/parser/expressions.cpp), so it
// is checked as that generic call. The node is shaped [owner keywords, Arguments(operand)].
internal fn owner_expression<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode, id: NodeId,
    reachable: bool, expected_value: ValueType?): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let keywords = node(parsed, child(parsed, item, 0u32))
    let arguments = node(parsed, child(parsed, item, 1u32))
    let words = read bytes[keywords.span.begin as usize..keywords.span.end as usize]
    if owner_word(words, b"weak") {
        // The syntax already carries the receiver as the only argument.
        let operand = child(parsed, arguments, 0u32)
        let (is_place, operand_scalar) = if let present(place) = try checked_place(context, mut body, operand) {
            (true, place.target.scalar)
        } else {
            (false, try expression(context, mut body, operand, reachable))
        }
        let product_opt = match operand_scalar {
            present(ValueType.Product(product) | ValueType.ReadProduct(product)) => present(product),
            present(ValueType.Store(tid)) => store_product_id(context, tid),
            _ => none
        }
        let present(product) = product_opt else {
            throw CheckError(CheckPhase.Type, keywords.span, "weak requires a shared owner")
        }
        let present(app) = context.declarations[product.module_index].products[product.index].application.as_view() else {
            throw CheckError(CheckPhase.Type, keywords.span, "weak requires a shared owner")
        }
        let origin = read context.declarations[app.origin.module_index].products[app.origin.index]
        let present(root) = context.libraries.get(b"alloc".to_vec()) else { throw unsupported(keywords.span) }
        let is_local = origin.name.as_slice() == b"LocalShared"
        let module_name = if is_local { b"rc".to_vec() } else { b"arc".to_vec() }
        let present(owner) = declared_module(context.sources, *root, take module_name) else { throw unsupported(keywords.span) }
        if owner.index != app.origin.module_index || (!is_local && origin.name.as_slice() != b"Shared") {
            throw CheckError(CheckPhase.Type, keywords.span, "weak requires a shared owner")
        }
        let present(decl) = context.declarations[product.module_index].inherent_methods.get((0u8, product.index, b"downgrade".to_vec())) else {
            body.product_demand = present(ProductDemand.GenericMethod(product, b"downgrade".to_vec(), keywords.span))
            throw unsupported(keywords.span)
        }
        let present(index) = context.declarations[decl.module_index].definition_ids[decl.index] else { throw unsupported(keywords.span) }
        let target = FunctionId(decl.module_index, index)
        if !is_place {
            let signature = read context.declarations[target.module_index].functions[target.index]
            try require_call_safety(signature.unsafe_call, body.unsafe_context, keywords.span)
            return finish_expression(mut body, id, present(ValueType.from_result(signature.result)), present(Binding.Function(target)), false)
        }
        let mark = body.exclusive_loans.mark()
        let (result, call) = try check_direct_arguments(context, mut body, id, target, arguments, 0usize, false,
            reachable, mark, false, false, item.span, keywords.span)
        return finish_expression(mut body, id, result, present(call), false)
    }
    let module_name = if owner_word(words, b"heap") { b"boxed".to_vec() }
        else if owner_word(words, b"local") { b"rc".to_vec() } else { b"arc".to_vec() }
    let function_name = if owner_word(words, b"pinned") { b"pin".to_vec() } else { b"new".to_vec() }
    let present(root) = context.libraries.get(b"alloc".to_vec()) else {
        throw CheckError(CheckPhase.Name, keywords.span, "owner types require the alloc library")
    }
    let present(found_module) = declared_module(context.sources, *root, take module_name) else {
        throw CheckError(CheckPhase.Name, keywords.span, "owner types require the alloc library")
    }
    let declaration = try function_target(context, found_module.index, function_name, keywords.span)
    let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
    let present(signature) = header.generics.as_view() else { throw unsupported(item.span) }
    let mark = body.exclusive_loans.mark()
    let value = try infer_generic_call(context, mut body, id, declaration, signature, arguments, reachable, mark,
        false, false, expected_value)
    body.record(id, Fact(value, none, none))
    value
}

fn owner_word(read words: [u8], read word: [u8]): bool {
    if words.len() < word.len() { return false }
    for start in 0usize..words.len() - word.len() + 1usize {
        if read words[start..start + word.len()] != word { continue }
        let before = start == 0usize || words[start - 1usize] == b' ' || words[start - 1usize] == b'\t' || words[start - 1usize] == b'\n'
        let end = start + word.len()
        let after = end == words.len() || words[end] == b' ' || words[end] == b'\t' || words[end] == b'\n'
        if before && after { return true }
    }
    false
}
