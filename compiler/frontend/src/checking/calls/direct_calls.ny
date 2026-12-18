import alloc.vec.{ List }
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode }
import nylon_types.{ DataType, EffectPayload, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement, TypeIdentity }
import super.super.super.{ Binding, Body, CheckError, CheckPhase, CheckReason, Context, Fact, FunctionDeclaration, FunctionId, GenericArgument, IndirectEffect, NominalType, ProductDemand, ValueType }
import super.super.super.{ byte_pointer_intrinsic, call_argument, caller_location, check_pointer_method, checked_fact, child, consuming_operand, declared_module, dependent_product_instance, expression, finish_expression, generic_type_argument, has_generic_extension_member, intrinsic_path, macro_reference_scope, module_target, name, named_type_identity, node, object_layout, pointer_method, primitive_scalar, product_pointee, require_call_safety, require_type, signature_type, source_file, thin_pointee, thin_pointer_access, type_query, ungroup, unshadowed_core, unsupported_reason }
import super.super.super.interface_solving.interface_conformance.registration.{ interface_application }
import super.super.super.types.nominal_types.{ annotation_nominal }
import super.super.super.declaration.declaration_syntax.{ const_array_count, generic_parameter, scalar_array_annotation }
import super.super.super.generics.materialization.extension_members.{ has_generic_enum_extension_member }
import super.super.super.generics.materialization.structural_members.{ has_generic_scalar_member }
import super.super.places.{ field_value_base }
import super.super.arguments.{ place_argument }
import super.super.receiver_calls.{ ReceiverCall }
import super.super.receiver_calls.receiver_entry.{ check_receiver_call }
import super.super.store_support.{ generic_arg_pointee, mode_is_mut, mode_is_read, require_value_type, store_index_info, store_product_id, store_scalar, store_to_data_type, store_unwrap_view, store_value_type, value_is_non_scalar, value_scalar, value_type_to_store_id }
import super.super.super.interface_solving.interfaces
import super.{ DirectCallTarget }
import super.argument_checks.{ check_direct_arguments }
import super.constructors.{ builtin_cell_constructor, ref_cell_constructor }
import super.generic_application.{ generic_application_call }
import super.target_resolution.{ resolve_direct_target }
import super.super.super.error_reporting.{ unsupported_constant_expression }

internal fn call_expression<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    id: NodeId, reachable: bool, byte_view: bool, expected_value: ValueType?, capturing: bool,
    projecting: bool, scoped_argument: bool): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let callee = node(parsed, child(parsed, item, 0))
    let arguments = node(parsed, child(parsed, item, 1))
    let callee_id = child(parsed, item, 0u32)
    if !body.required_constant && (callee.kind.is(NodeKind.Projection) || callee.kind.is(NodeKind.TypeProjection)) &&
        callee.children.end - callee.children.begin >= 3u32 &&
        node(parsed, child(parsed, callee, 0u32)).kind.is(NodeKind.TypeArray),
        let success(method) = capture name(bytes, parsed, node(parsed, child(parsed, callee, 2u32))),
        method.as_slice() == b"try_from" {
        let annotation = node(parsed, child(parsed, callee, 1u32))
        if annotation.kind.is(NodeKind.TypeApply),
            let success(present(NominalType.Interface(contract))) = capture annotation_nominal(context.sources, context.declarations,
                context.mounts, context.libraries, context.owner.module_index, node(parsed, child(parsed, annotation, 0u32))),
            context.declarations[contract.module_index].interfaces.declaration_name(contract.index).as_slice() == b"TryFrom" {
            if arguments.children.end - arguments.children.begin != 1u32 {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            let array_node = node(parsed, child(parsed, callee, 0u32))
            let argument = child(parsed, arguments, 0u32)
            let actual = try expression(context, mut body, argument, reachable)
            let present(ValueType.Product(list)) = actual else { throw unsupported_reason(array_node.span, CheckReason.UnsupportedCallOperand) }
            let present(application) = context.declarations[list.module_index].products[list.index].application.as_view() else {
                throw unsupported_reason(array_node.span, CheckReason.UnsupportedCallOperand)
            }
            let present(alloc_root) = context.libraries.get(b"alloc".to_vec()) else { throw unsupported_reason(array_node.span, CheckReason.UnsupportedCallTarget) }
            let present(vector) = declared_module(context.sources, *alloc_root, b"vec".to_vec()) else { throw unsupported_reason(array_node.span, CheckReason.UnsupportedCallTarget) }
            if application.origin.module_index != vector.index || application.arguments.is_empty() ||
                context.declarations[application.origin.module_index].products[application.origin.index].name.as_slice() != b"List" {
                throw unsupported_reason(array_node.span, CheckReason.UnsupportedCallOperand)
            }
            let (array, length) = if let success(scalar) = capture scalar_array_annotation(bytes, parsed, array_node) {
                if let present(dt) = context.types.store.find_array_data(scalar) { (dt.id(), scalar.count) }
                else {
                    body.product_demand = present(ProductDemand.ArrayType(scalar, array_node.span))
                    throw unsupported_reason(array_node.span, CheckReason.UnsupportedCallMaterialization)
                }
            } else if let present(tid) = context.declarations[context.owner.module_index].typed_annotations.get(array_node.span.begin) {
                let present((_, count)) = context.types.store.array_parts(*tid) else { throw unsupported_reason(array_node.span, CheckReason.UnsupportedCallOperand) }
                (*tid, count as usize)
            } else {
                if array_node.children.end - array_node.children.begin != 2u32 { throw unsupported_reason(array_node.span, CheckReason.UnsupportedCallShape) }
                let element = node(parsed, child(parsed, array_node, 0u32))
                let extent = node(parsed, child(parsed, array_node, 1u32))
                let pointee = try product_pointee(context.sources, context.declarations, context.mounts, context.libraries,
                    context.owner.module_index, none, element)
                let present(identity) = context.types.store.find_identity_named(pointee) else { throw unsupported_reason(element.span, CheckReason.UnsupportedCallOperand) }
                let count = try const_array_count(context, context.owner.module_index, extent)
                if let present(dt) = context.types.store.find_array_type(identity.id(), count as u64) { (dt.id(), count) }
                else {
                    body.product_demand = present(ProductDemand.StoredArray(identity.id(), count, array_node.span))
                    throw unsupported_reason(array_node.span, CheckReason.UnsupportedCallMaterialization)
                }
            }
            let present((element, _)) = context.types.store.array_parts(array) else { throw unsupported_reason(array_node.span, CheckReason.UnsupportedCallOperand) }
            if !element.same(application.arguments[0usize].id()) {
                throw CheckError(CheckPhase.Type, node(parsed, argument).span, "array element type does not match the list element type")
            }
            let _ = try consuming_operand(context, mut body, argument, reachable, actual)
            let outcome = OutcomeType(EffectPayload.Value(nylon_types.CopyPayload.Store(array)),
                EffectPayload.Value(nylon_types.CopyPayload.Product(list)))
            if context.types.store.find_outcome_data(outcome).is_none() {
                body.product_demand = present(ProductDemand.OutcomeType(outcome, callee.span))
                throw unsupported_reason(callee.span, CheckReason.UnsupportedCallMaterialization)
            }
            let result = if reachable { present(ValueType.Outcome(outcome)) } else { none }
            body.record(id, Fact(result, present(Binding.ArrayTryFrom(list, array, length, argument)), none))
            return result
        }
    }
    if !body.required_constant && try ref_cell_constructor(context, mut body, callee, arguments, id, reachable, expected_value) {
        if capturing { throw unsupported_reason(item.span, CheckReason.UnsupportedCallCapture) }
        return checked_fact(body, id).or_panic().scalar
    }
    if !body.required_constant && try builtin_cell_constructor(context, mut body, callee, arguments, id, reachable, expected_value) {
        if capturing { throw unsupported_reason(item.span, CheckReason.UnsupportedCallCapture) }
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
        if capturing { throw unsupported_reason(item.span, CheckReason.UnsupportedCallCapture) }
        if arguments.children.begin != arguments.children.end {
            throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
        }
        let result = context.declarations[target.module_index].functions[target.index].result
        let value = if result.is_scalar(Scalar.Never) { none } else { present(ValueType.from_result(context.types.store, result)) }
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
    if !body.required_constant && callee.kind.is(NodeKind.Name),
        let present(found) = context.resolve(body, try name(bytes, parsed, callee)),
        let present(env_id) = match found.scalar {
            present(ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.MutReceiverResult(p)) => present(p),
            present(ValueType.Store(tid)) => super.super.store_support.store_product_id(context, tid),
            _ => none
        },
        let present(invoke_fn) = context.declarations[env_id.module_index].closure_product_fns.get(env_id.index) {
        let invoke_fn = *invoke_fn
        let sig = read context.declarations[invoke_fn.module_index].functions[invoke_fn.index]
        let supplied = (arguments.children.end - arguments.children.begin) as usize
        if supplied + 1usize != sig.parameters.len() {
            throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
        }
        var completes = try call_argument(context, mut body, callee_id, reachable, sig.parameters[0usize])
        for pos in 0usize..supplied {
            let arg = child(parsed, arguments, pos as u32)
            completes = (try call_argument(context, mut body, arg, reachable && completes, sig.parameters[pos + 1usize])) && completes
        }
        let value = if !completes || sig.result.is_scalar(Scalar.Never) { none }
            else { present(ValueType.from_result(context.types.store, sig.result)) }
        return finish_expression(mut body, id, value, present(Binding.ClosureEnvCall(invoke_fn)), byte_view)
    }
    let indirect = if body.required_constant { false }
        else if callee.kind.is(NodeKind.Name), let present(found) = context.resolve(body, try name(bytes, parsed, callee)) {
            match found.scalar {
                present(ValueType.Callable(_)) => true,
                present(ValueType.Store(tid)) => context.types.store.is_callable(store_unwrap_view(context, tid).0),
                _ => false
            }
        } else if callee.kind.is(NodeKind.Field), node(parsed, child(parsed, callee, 0u32)).kind.is(NodeKind.Name),
            let present(found) = context.resolve(body, try name(bytes, parsed, node(parsed, child(parsed, callee, 0u32)))),
            let present(owner) = match found.scalar {
                present(ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.MutReceiverResult(p)) => present(p),
                present(ValueType.Store(tid)) => super.super.store_support.store_product_id(context, tid),
                _ => none
            } {
            // `self.f(x)` where `f` is a field holding a callable.
            let member = try name(bytes, parsed, node(parsed, child(parsed, callee, 1u32)))
            var holds_callable = false
            for field in context.layouts[owner.module_index][owner.index].fields.as_slice() {
                if field.name.as_slice() == member.as_slice() {
                    holds_callable = context.types.store.is_callable(field.field_type.id())
                    if !holds_callable, let present(product) = context.types.store.product_of(DataType.Store(field.field_type.id())) {
                        holds_callable = context.declarations[product.module_index].closure_product_fns.get(product.index).is_present()
                    }
                }
            }
            holds_callable
        } else { callee.kind.is(NodeKind.Group) }
    if indirect {
        let target = try expression(context, mut body, callee_id, reachable)
        if let present(env_id) = match target {
            present(ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.MutReceiverResult(p)) => present(p),
            present(ValueType.Store(tid)) => super.super.store_support.store_product_id(context, tid),
            _ => none
        }, let present(invoke_fn) = context.declarations[env_id.module_index].closure_product_fns.get(env_id.index) {
            let invoke_fn = *invoke_fn
            let sig = read context.declarations[invoke_fn.module_index].functions[invoke_fn.index]
            let supplied = (arguments.children.end - arguments.children.begin) as usize
            if supplied + 1usize != sig.parameters.len() {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            var completes = true
            for pos in 0usize..supplied {
                let arg = child(parsed, arguments, pos as u32)
                completes = (try call_argument(context, mut body, arg, reachable && completes, sig.parameters[pos + 1usize])) && completes
            }
            let value = if !completes || sig.result.is_scalar(Scalar.Never) { none }
                else { present(ValueType.from_result(context.types.store, sig.result)) }
            return finish_expression(mut body, id, value, present(Binding.ClosureEnvCall(invoke_fn)), byte_view)
        }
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
            var mode = IndirectEffect.Plain
            let res_tid = sig.result
            var value = store_value_type(context, res_tid)
            if !sig.error.is_unknown() {
                let err_dt = store_to_data_type(context, sig.error)
                if capturing {
                    let ok_dt = store_to_data_type(context, res_tid)
                    let ok_eff = if let present(p) = context.types.store.effect_payload(ok_dt) { p } else { EffectPayload.Value(nylon_types.CopyPayload.Store(res_tid)) }
                    let err_eff = if let present(p) = context.types.store.effect_payload(err_dt) { p } else { EffectPayload.Value(nylon_types.CopyPayload.Store(sig.error)) }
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
        var completes = true
        for position in 0usize..signature.parameters.len() {
            let argument = child(parsed, arguments, position as u32)
            completes = (try call_argument(context, mut body, argument, reachable && completes,
                signature.parameters[position])) && completes
        }
        var mode = IndirectEffect.Plain
        var value = if let present(o) = signature.outcome { ValueType.Outcome(o) } else { ValueType.from_data(context.types.store, signature.result) }
        if let present(error) = signature.error {
            // Contracts that throw have scalar results (see type_resolution callable_signature).
            let present(ok_scalar) = signature.result.scalar() else { throw unsupported_reason(item.span, CheckReason.UnsupportedCallOperand) }
            if capturing {
                value = ValueType.Outcome(OutcomeType(EffectPayload.Value(nylon_types.CopyPayload.Scalar(ok_scalar)), error.as_effect()))
                mode = IndirectEffect.Capture
            } else {
                if !body.propagating {
                    throw CheckError(CheckPhase.Effects, item.span, "throwing call requires try or capture")
                }
                try body.add_effect(context.types.store.copy_value_type(error), item.span)
                mode = IndirectEffect.Propagate(context.types.store.copy_value_type(error))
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
        // The address of a function pointer lowers like `pointer.addr()`.
        let argument = child(parsed, arguments, 0u32)
        let value = try expression(context, mut body, argument, reachable)
        if value.is_none() { return none }
        let present(ValueType.Callable(_)) = value else {
            throw CheckError(CheckPhase.Type, item.span, "invalid primitive operation or operand types")
        }
        let result = present(ValueType.Concrete(Scalar.Usize))
        body.record(id, Fact(result, present(Binding.Ext(1u8, 0u8, argument, NodeId(0u32), NodeId(0u32))), none))
        return result
    }
    if try intrinsic_path(context, body, path, b"black_box", intrinsic_scope, b"hint") {
        if body.required_constant {
            throw unsupported_constant_expression(item.span)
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
            let ty = try signature_type(context.types.store, context.sources, context.declarations, context.layouts, context.mounts, context.libraries,
                context.owner.module_index, annotation, true, false, false, true)
            present(ValueType.from_data(context.types.store, ty))
        } else { none }
        let argument = child(parsed, arguments, 0u32)
        if node(parsed, argument).kind.is(NodeKind.NamedArgument) { throw unsupported_reason(node(parsed, argument).span, CheckReason.UnsupportedCallShape) }
        let value = try expression(context, mut body, argument, reachable, false, false,
            if explicit.is_present() { explicit } else { expected_value })
        if let present(required) = explicit {
            try require_value_type(context, mut body, value, required, node(parsed, argument).span)
        }
        body.record(id, Fact(value, present(Binding.BlackBox(argument)), none))
        return value
    }
    if try intrinsic_path(context, body, path, b"pin", intrinsic_scope, b"pin") {
        if body.required_constant {
            throw unsupported_constant_expression(item.span)
        }
        if arguments.children.end - arguments.children.begin != 1u32 {
            throw CheckError(CheckPhase.Type, arguments.span, "primitive operation requires exactly one operand")
        }
        let argument = child(parsed, arguments, 0u32)
        if node(parsed, argument).kind.is(NodeKind.NamedArgument) { throw unsupported_reason(node(parsed, argument).span, CheckReason.UnsupportedCallShape) }
        let value = try expression(context, mut body, argument, reachable, true, false, expected_value)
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
                argument.children.end - argument.children.begin != 1u32 { throw unsupported_reason(argument.span, CheckReason.UnsupportedCallShape) }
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
                let result = present(ValueType.DoublePointer(access, nylon_types.ThinPointer(inner_acc, inner_pt)))
                body.record(id, Fact(result, present(Binding.NullPointer), none))
                return result
            }
            let target = if annotation.kind.is(NodeKind.TypeCallable) {
                Pointee.Scalar(Scalar.U8)
            } else {
                let argument = try super.super.super.generics.specialization.call_arguments.generic_call_argument(context, annotation)
                let present(pointee) = generic_arg_pointee(context.types.store, argument) else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedCallPointerType) }
                pointee
            }
            if !thin_pointee(context.types.store, target, context.layouts) { throw unsupported_reason(annotation.span, CheckReason.UnsupportedCallPointerType) }
            let result = present(ValueType.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(access, target))))
            body.record(id, Fact(result, present(Binding.NullPointer), none))
            return result
        }
    }
    if !body.required_constant && callee.kind.is(NodeKind.GenericApply) &&
        (try intrinsic_path(context, body, path, b"transmute", intrinsic_scope, b"mem")) {
        let types = node(parsed, child(parsed, callee, 1u32))
        if types.children.end - types.children.begin == 1u32 {
            let annotation = try generic_type_argument(parsed, child(parsed, types, 0u32))
            if annotation.kind.is(NodeKind.TypeCallable) {
                if !body.unsafe_context {
                    throw CheckError(CheckPhase.Unsafe, path.span, "operation requires an unsafe block or unsafe function")
                }
                if arguments.children.end - arguments.children.begin != 1u32 {
                    throw CheckError(CheckPhase.Type, arguments.span, "primitive operation requires exactly one operand")
                }
                let operand = child(parsed, arguments, 0u32)
                let target_dt = try signature_type(context.types.store, context.sources, context.declarations, context.layouts,
                    context.mounts, context.libraries, context.owner.module_index, annotation, true, true, false, true)
                let value = try expression(context, mut body, operand, reachable)
                if let present(src_vt) = value {
                    let src_size: u64 = match src_vt {
                        ValueType.Concrete(sc) => sc.hosted_layout().size,
                        ValueType.Integer(_) => {
                            let sc = body.integers.known(src_vt).or(Scalar.I32)
                            try require_type(context.types.store, mut body, value, ValueType.Concrete(sc), node(parsed, operand).span)
                            sc.hosted_layout().size
                        },
                        ValueType.RawBytePointer(_, _) | ValueType.DoublePointer(_, _) | ValueType.Callable(_) => 8u64,
                        ValueType.Product(p) | ValueType.ReadProduct(p) => {
                            let present(lay) = context.layouts[p.module_index][p.index].layout else {
                                throw unsupported_reason(node(parsed, operand).span, CheckReason.UnsupportedCallLayout)
                            }
                            lay.size
                        },
                        ValueType.Enumeration(e) => {
                            let en = read context.declarations[e.module_index].enumerations[e.index]
                            if !en.has_payloads { en.representation.hosted_layout().size }
                            else if let present(lay) = en.payload_layout { lay.size }
                            else { throw unsupported_reason(node(parsed, operand).span, CheckReason.UnsupportedCallLayout) }
                        },
                        ValueType.Store(tid) => {
                            let present(sl) = nylon_types.store.layout.object_layout(context.types.store, tid) else {
                                throw unsupported_reason(node(parsed, operand).span, CheckReason.UnsupportedCallLayout)
                            }
                            sl.size
                        },
                        _ => { throw CheckError(CheckPhase.Type, item.span, "invalid primitive operation or operand types") }
                    }
                    if src_size != 8u64 {
                        throw CheckError(CheckPhase.Type, item.span, "invalid primitive operation or operand types")
                    }
                }
                let result = if value.is_present() { present(ValueType.from_data(context.types.store, target_dt)) } else { none }
                body.record(id, Fact(result, present(Binding.Ext(3u8, 0u8, operand, NodeId(0u32), NodeId(0u32))), none))
                return result
            }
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
            let instance = try super.super.super.field_value_base(context, body, owner)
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
                    // An unchecked conversion target must be a concrete integer, not an abstract generic parameter.
                    if method == b"to_int_unchecked", !context.type_arguments.is_empty(),
                        context.owner.index < context.declarations[context.owner.module_index].parameter_owners.len(),
                        let origin = context.declarations[context.owner.module_index].parameter_owners[context.owner.index],
                        origin < context.declarations[context.owner.module_index].function_headers.len(),
                        let present(signature) = context.declarations[context.owner.module_index].function_headers[origin].generics.as_view(),
                        let present(_) = try generic_parameter(bytes, parsed, annotation, signature.names) {
                        throw CheckError(CheckPhase.Feature, item.span, "unchecked float conversion requires a concrete integer target")
                    }
                    let ident = try named_type_identity(context, annotation)
                    let present(sc) = store_scalar(ident.id()) else {
                        throw CheckError(CheckPhase.Type, item.span, "invalid primitive operation or operand types")
                    }
                    sc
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
                    let result = present(ValueType.Optional(nylon_types.CopyPayload.Scalar(target)))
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
        // A product receiver (`NonNull<T>.from_mut(...).cast<U>()`) calls the product's own
        // method; its already-checked base goes to the receiver path, which does not check it again.
        let product_receiver = match input {
            present(ValueType.Product(_) | ValueType.ReadProduct(_)) => true,
            present(ValueType.Store(tid)) => store_product_id(context, tid).is_present(),
            _ => false
        }
        if !product_receiver {
            let result = try check_pointer_method(context, mut body, method, callee, path, arguments, input, reachable)
            body.record(id, Fact(result, present(method), none))
            return result
        }
        match try check_receiver_call(context, mut body, item, id, callee, path, arguments, reachable,
            capturing, byte_view, expected_value, true) {
            ReceiverCall.Checked(result) => { return result },
            ReceiverCall.Resolve(target, by_value) => {
                return try check_direct_call(context, mut body, item, id, callee, path, arguments, target, by_value,
                    reachable, byte_view, expected_value, capturing, projecting, scoped_argument)
            }
        }
    }
    var instance: FunctionId? = none
    var value_receiver = false
    if callee.kind.is(NodeKind.Field) ||
        (callee.kind.is(NodeKind.GenericApply) && path.kind.is(NodeKind.Field) &&
         ({
             let mname = node(parsed, child(parsed, path, 1u32)).span
             let msp = read bytes[mname.begin as usize..mname.end as usize]
             msp == b"arg" || msp == b"next_arg" || msp == b"to_int_unchecked"
         } || (try field_value_base(context, body, node(parsed, child(parsed, path, 0u32)))))) {
        match try check_receiver_call(context, mut body, item, id, callee, path, arguments, reachable,
            capturing, byte_view, expected_value) {
            ReceiverCall.Checked(result) => { return result },
            ReceiverCall.Resolve(target, by_value) => {
                instance = target
                value_receiver = by_value
            }
        }
    }
    try check_direct_call(context, mut body, item, id, callee, path, arguments, instance, value_receiver,
        reachable, byte_view, expected_value, capturing, projecting, scoped_argument)
}

pub parent fn is_const_function<region r>(read context: Context<region r>, declaration: FunctionDeclaration): bool {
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
    value_receiver: bool, reachable: bool, byte_view: bool, expected_value: ValueType?,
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
                let present(layout) = context.layouts[p.module_index][p.index].layout else { throw unsupported_reason(item.span, CheckReason.UnsupportedCallLayout) }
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
            _ => { throw unsupported_reason(item.span, CheckReason.UnsupportedCallLayout) }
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
            reachable, capturing, projecting, expected_value)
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
                    let res = if arg.is_present() { present(ValueType.from_result(context.types.store, sig.result)) } else { none }
                    body.record(id, Fact(res, present(Binding.Function(target)), none))
                    return res
                }
                throw unsupported_reason(callee.span, CheckReason.UnsupportedCallTarget)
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
                let expected_arr = ValueType.Array(nylon_types.ScalarArray(Scalar.U8, byte_len))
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
                    present(ValueType.Array(a)) => present(GenericArgument.Store(DataType.from_scalar(a.element).id())),
                    present(ValueType.TrackedSlice(SliceElement.Product(p), SliceBacking.Anonymous)) =>
                        if let present(tid) = context.types.store.product_id_type(p) { present(GenericArgument.Store(tid)) } else { none },
                    present(ValueType.TrackedSlice(SliceElement.Enumeration(e), _)) =>
                        if let present(tid) = context.types.store.enumeration_id_type(e) { present(GenericArgument.Store(tid)) } else { none },
                    present(ValueType.TrackedSlice(SliceElement.Scalar(s), _)) => present(GenericArgument.Store(DataType.from_scalar(s).id())),
                    present(ValueType.TrackedSlice(SliceElement.Product(p), _)) =>
                        if let present(tid) = context.types.store.product_id_type(p) { present(GenericArgument.Store(tid)) } else { none },
                    present(ValueType.TrackedSlice(SliceElement.Store(elem_tid), _)) => present(GenericArgument.Store(elem_tid)),
                    present(ValueType.TrackedSlice(SliceElement.Optional(cp), _)) =>
                        if let present(dt) = context.types.store.find_optional_data(cp) { present(GenericArgument.Store(dt.id())) } else { none },
                    present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)) => present(GenericArgument.Store(nylon_types.store.records.TypeId.u8())),
                    present(ValueType.Store(tid)) => if let present((elem_tid, _, _)) = store_index_info(context, tid) {
                        present(GenericArgument.Store(elem_tid))
                    } else { none },
                    _ => if arg_node.kind.is(NodeKind.Array) && arg_node.children.end > arg_node.children.begin {
                        let first_id = parsed.children[arg_node.children.begin as usize]
                        if let present(fact) = checked_fact(body, first_id), let present(fv) = fact.scalar,
                            let present(tid) = value_type_to_store_id(context.types.store, body.integers, fv) {
                            present(GenericArgument.Store(tid))
                        } else { none }
                    } else { none }
                }
                if let present(ea) = elem_arg {
                    let present(list_inst) = dependent_product_instance(context.declarations, list_origin, ea) else {
                        body.product_demand = present(ProductDemand.UnaryDefault(list_origin, ea, callee.span))
                        throw unsupported_reason(callee.span, CheckReason.UnsupportedCallMaterialization)
                    }
                    let init_binding = if let present(push_d) = context.declarations[list_inst.module_index].inherent_methods.get((0u8, list_inst.index, b"push".to_vec())),
                        let present(push_idx) = context.declarations[push_d.module_index].definition_ids[push_d.index] {
                        present(Binding.ToVec(FunctionId(push_d.module_index, push_idx), arg_id))
                    } else {
                        body.product_demand = present(ProductDemand.GenericMethod(list_inst, b"push".to_vec(), callee.span))
                        throw unsupported_reason(callee.span, CheckReason.UnsupportedCallMaterialization)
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
            reachable, expected_value, capturing, projecting) {
            DirectCallTarget.Resolved(function) => function,
        DirectCallTarget.Checked(result) => { return result }
        }
    }
    let (result, call) = try check_direct_arguments(context, mut body, id, target, arguments,
        instance.is_present() as usize, value_receiver, reachable, capturing, scoped_argument, item.span)
    if let Binding.CaptureCall(_, _, _) = call {
        body.record(id, Fact(result, present(call), none))
        return result
    }
    finish_expression(mut body, id, result, present(call), byte_view)
}

pub parent fn contextual_interface_application<region r>(read context: Context<region r>, annotation: SyntaxNode): (interfaces.InterfaceId, List<Pointee>) throws CheckError {
    let scope = context.owner.module_index
    match take capture interface_application(context.sources, context.declarations,
        context.mounts, context.libraries, scope, annotation) {
        success(application) => { return take application }
        failure(_) => {}
    }
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    if !annotation.kind.is(NodeKind.TypeApply) { throw unsupported_reason(annotation.span, CheckReason.UnsupportedCallInterfaceTarget) }
    let head = node(parsed, child(parsed, annotation, 0u32))
    let present(NominalType.Interface(contract)) = try super.super.super.types.nominal_types.annotation_nominal(
        context.sources, context.declarations, context.mounts, context.libraries, scope, head) else {
        throw CheckError(CheckPhase.Name, head.span, "unresolved interface")
    }
    let arguments = node(parsed, child(parsed, annotation, 1u32))
    var supplied = List<Pointee>()
    for pos in arguments.children.begin..arguments.children.end {
        let raw = node(parsed, parsed.children[pos as usize])
        if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
        if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 { continue }
        let argument = try generic_type_argument(parsed, parsed.children[pos as usize])
        if argument.kind.is(NodeKind.TypeName) && argument.children.end - argument.children.begin == 1u32 {
            let spelling = try name(bytes, parsed, node(parsed, child(parsed, argument, 0u32)))
            var resolved: Pointee? = none
            if let present(subs) = context.declarations[scope].member_substitutions.get(context.owner.index),
                let present(identity) = subs.get(spelling) {
                resolved = context.types.store.identity_pointee(*identity)
            }
            if resolved.is_none() && !context.type_arguments.is_empty() &&
                context.owner.index < context.declarations[scope].parameter_owners.len() {
                let origin = context.declarations[scope].parameter_owners[context.owner.index]
                if origin < context.declarations[scope].function_headers.len(),
                    let present(signature) = context.declarations[scope].function_headers[origin].generics.as_view() {
                    for slot in 0usize..signature.names.len() {
                        if slot < context.type_arguments.len() && signature.names[slot] == spelling {
                            resolved = generic_arg_pointee(context.types.store, context.type_arguments[slot])
                            break
                        }
                    }
                }
            }
            if let present(pt) = resolved { supplied.push(pt); continue }
        }
        supplied.push(try product_pointee(context.sources, context.declarations, context.mounts, context.libraries, scope, none, argument))
    }
    (contract, take supplied)
}

// Binds the parameters of the generic product `target` from one of its field annotations written
// as an application over them (`Shared<ResultSlot<T>>`) and the application `actual` the argument has.
// The argument a constructor field's type is inferred from: the named argument for that field, else
// the positional argument at the field's place; none when that place holds another field's named argument.
pub parent fn constructor_inference_argument(read bytes: [u8], read parsed: Parsed, arguments: SyntaxNode, position: usize,
    read field_name: List<u8>): NodeId? {
    for pos in arguments.children.begin..arguments.children.end {
        let raw = node(parsed, parsed.children[pos as usize])
        if raw.kind.is(NodeKind.NamedArgument) && raw.children.end - raw.children.begin == 2u32 {
            let argument_name = node(parsed, child(parsed, raw, 0u32))
            let argument_text = read bytes[argument_name.span.begin as usize..argument_name.span.end as usize]
            if argument_text == field_name.as_slice() { return present(child(parsed, raw, 1u32)) }
        }
    }
    if position >= (arguments.children.end - arguments.children.begin) as usize { return none }
    let positional = child(parsed, arguments, position as u32)
    if node(parsed, positional).kind.is(NodeKind.NamedArgument) { return none }
    present(positional)
}

pub parent fn bind_field_application<region r>(read context: Context<region r>, target: ProductId, annotation: SyntaxNode,
    actual: ProductId, mut inferred: List<TypeIdentity?>): Unit {
    // An owner field (`heap T`) binds its payload parameter from the owner application's first argument.
    if annotation.kind.is(NodeKind.TypeOwner) && annotation.children.end - annotation.children.begin == 1u32 {
        let present(owned) = context.declarations[actual.module_index].products[actual.index].application.as_view() else { return }
        if owned.arguments.is_empty() { return }
        let owner_source = source_file(context.sources, target.module_index)
        let success(owner) = capture super.super.super.types.type_resolution.owner_origin(context.sources, context.declarations,
            context.libraries, owner_source.bytes.as_slice(), owner_source.syntax, annotation, false) else { return }
        if !owned.origin.is(owner) { return }
        let payload = node(owner_source.syntax, child(owner_source.syntax, annotation, 0u32))
        let payload_identity = owned.arguments[0usize]
        if payload.kind.is(NodeKind.TypeName) && payload.children.end - payload.children.begin == 1u32 {
            let spelling = read owner_source.bytes.as_slice()[payload.span.begin as usize..payload.span.end as usize]
            let parameters = read context.declarations[target.module_index].products[target.index].parameters
            for index in 0usize..parameters.len() {
                if parameters[index].name.as_slice() == spelling && inferred[index].is_none() {
                    inferred[index] = present(payload_identity)
                    break
                }
            }
        } else if let present(inner) = context.types.store.product_of(DataType.Store(payload_identity.id())) {
            bind_field_application(context, target, payload, inner, mut inferred)
        }
        return
    }
    if !annotation.kind.is(NodeKind.TypeApply) || annotation.children.end - annotation.children.begin != 2u32 { return }
    let present(app) = context.declarations[actual.module_index].products[actual.index].application.as_view() else { return }
    let source = source_file(context.sources, target.module_index)
    let head = node(source.syntax, child(source.syntax, annotation, 0u32))
    var origin_opt: ProductId? = none
    if let success(present(NominalType.Product(found))) = capture annotation_nominal(context.sources, context.declarations,
        context.package_mounts[context.sources[target.module_index].package_index], context.libraries, target.module_index, head) {
        origin_opt = present(found)
    }
    let present(origin) = origin_opt else { return }
    if !app.origin.is(origin) { return }
    let args = node(source.syntax, child(source.syntax, annotation, 1u32))
    var slot = 0usize
    for pos in args.children.begin..args.children.end {
        let raw = node(source.syntax, source.syntax.children[pos as usize])
        if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
        if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 { continue }
        let argument = if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 1u32 {
            node(source.syntax, child(source.syntax, raw, 0u32))
        } else { raw }
        if slot >= app.arguments.len() { return }
        let identity = app.arguments[slot]
        slot += 1usize
        if argument.kind.is(NodeKind.TypeName) && argument.children.end - argument.children.begin == 1u32 {
            let spelling = read source.bytes.as_slice()[argument.span.begin as usize..argument.span.end as usize]
            let parameters = read context.declarations[target.module_index].products[target.index].parameters
            for index in 0usize..parameters.len() {
                if parameters[index].name.as_slice() == spelling && inferred[index].is_none() {
                    inferred[index] = present(identity)
                    break
                }
            }
        } else if let present(inner) = context.types.store.product_of(DataType.Store(identity.id())) {
            bind_field_application(context, target, argument, inner, mut inferred)
        }
    }
}

// The `From`/`TryFrom` witness a blanket `Into`/`TryInto` call stands for.
// The member of a generic implementation that witnesses `method` for `target`; records the
// materialization demand when the member exists but is not materialized yet.
internal fn generic_implementation_witness<region r>(read context: Context<region r>, mut body: Body, target: interfaces.Target,
    read method: List<u8>, span: Span): FunctionId? throws CheckError {
    match target {
        interfaces.Target.Product(product) => {
            if let present(d) = context.declarations[product.module_index].inherent_methods.get((0u8, product.index, method.as_slice().to_vec())),
                let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                return present(FunctionId(d.module_index, fi))
            }
            if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                context.libraries, product, method.as_slice().to_vec(), false) {
                body.product_demand = present(ProductDemand.GenericMethod(product, method.as_slice().to_vec(), span))
                throw unsupported_reason(span, CheckReason.UnsupportedCallMaterialization)
            }
            none
        },
        interfaces.Target.Enumeration(enumeration) => {
            if let present(d) = context.declarations[enumeration.module_index].inherent_methods.get((1u8, enumeration.index, method.as_slice().to_vec())),
                let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                return present(FunctionId(d.module_index, fi))
            }
            if has_generic_enum_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                context.libraries, enumeration, method.as_slice().to_vec()) {
                body.product_demand = present(ProductDemand.GenericEnumMethod(enumeration, method.as_slice().to_vec(), span))
                throw unsupported_reason(span, CheckReason.UnsupportedCallMaterialization)
            }
            none
        },
        interfaces.Target.Scalar(scalar) => {
            // A blanket implementation (`extend<T> T implements From<T>`) for a primitive.
            if let present(d) = context.declarations[0usize].inherent_methods.get((2u8, scalar as usize, method.as_slice().to_vec())),
                let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                return present(FunctionId(d.module_index, fi))
            }
            if has_generic_scalar_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                context.libraries, scalar, method.as_slice().to_vec()) {
                body.product_demand = present(ProductDemand.GenericScalarMethod(scalar, method.as_slice().to_vec(), span))
                throw unsupported_reason(span, CheckReason.UnsupportedCallMaterialization)
            }
            none
        }
    }
}

pub parent fn delegated_witness<region r>(read context: Context<region r>, contract: interfaces.InterfaceId, target: interfaces.Target,
    read supplied: [Pointee], read method: [u8], span: Span): FunctionId? {
    if supplied.len() != 1usize { return none }
    let table = read context.declarations[contract.module_index].interfaces
    let written = table.declaration_name(contract.index)
    let from_name = if written.as_slice() == b"Into" && read method == b"into" { b"From".to_vec() }
        else if written.as_slice() == b"TryInto" && read method == b"try_into" { b"TryFrom".to_vec() }
        else { return none }
    let from_method = if read method == b"into" { b"from".to_vec() } else { b"try_from".to_vec() }
    let present(from_index) = table.named_index(from_name) else { return none }
    let subject: interfaces.Target? = match supplied[0usize] {
        Pointee.Product(p) => present(interfaces.Target.Product(p)),
        Pointee.Enumeration(e) => present(interfaces.Target.Enumeration(e)),
        Pointee.Scalar(s) => present(interfaces.Target.Scalar(s)),
        _ => none
    }
    let present(subject_target) = subject else { return none }
    let argument: Pointee? = match target {
        interfaces.Target.Product(p) => present(Pointee.Product(p)),
        interfaces.Target.Enumeration(e) => present(Pointee.Enumeration(e)),
        interfaces.Target.Scalar(s) => present(Pointee.Scalar(s)),
    }
    let present(argument_pointee) = argument else { return none }
    var arguments = List<Pointee>()
    arguments.push(argument_pointee)
    match capture table.select(from_index, subject_target, take arguments, from_method, span) {
        success(found) => present(found),
        failure(_) => none
    }
}
