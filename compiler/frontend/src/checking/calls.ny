import alloc.vec.{ List, with_capacity }
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode }
import nylon_types.{ DataType, EffectPayload, FieldType, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement, TypeIdentity }
import super.super.{ ArrayOperand, Binding, Body, CheckError, CheckPhase, Context, Fact, FunctionDeclaration, FunctionId, GenericArgument, GenericSignature, GenericType, InherentOwner, IndirectEffect, NominalType, ProductDemand, Specialization, SpecializationArguments, SpecializedEffect, ValueType }
import super.super.{ byte_pointer_intrinsic, call_argument, caller_location, check_pointer_method, checked_fact, checked_place, checked_type_identity, child, constructor_target, consuming_operand, declared_module, dependent_product_instance, expression, finish_expression, format_argument, function_target, generated_constructor, generic_type_argument, has_generic_extension_member, inherent_method_declaration, inside_module, intrinsic_path, loan_place, macro_reference_scope, module_target, name, named_type_identity, node, object_layout, operator_span, owned_product_value, pointer_method, primitive_scalar, product_pointee, readonly_array, record_read_wrappers, ref_cell_new_root, ref_cell_payload, require_call_safety, require_type, scalar_witness_method, signature_type, source_file, specialize_call, specialize_read_call, specialize_typed_call, static_method_path, substitute, take_owned_place, thin_pointee, thin_pointer_access, type_query, type_query_annotation, ungroup, unshadowed_core, unsupported, value_field_type, visible_at, visible_nominal }
import super.super.interface_solving.interface_conformance.interface_application
import super.super.types.nominal_types.{ annotation_nominal, byte_slice_annotation, product_field_type, product_member, read_product_type }
import super.super.types.type_resolution.copy_payload_from_pointee
import super.super.declaration.declaration_syntax.{ const_array_count, generic_parameter, required_parameter_count, scalar_array_annotation }
import super.super.generics.obligations.{ dependent_copy_product, dependent_enum_instance, require_concrete_bounds }
import super.super.generics.materialization.{ has_generic_enum_extension_member, has_generic_scalar_member }
import super.patterns.coerce_placeholder_value
import super.places.{ field_value_base, place_is_borrowed, safe_view_operand }
import super.arguments.{ call_argument_value, place_argument }
import super.super.generics.specialization.{ check_generic_apply_param, field_closure_identity, resolve_generic_unit_result, substitute_value }
import super.erasure.{ erased_effect, erased_method, erased_method_in, store_erased_shape }
import super.receiver_calls.{ ReceiverCall, check_receiver_call, check_sort_call }
import super.store_support.{ copy_payload_to_store_id, generic_arg_erased, generic_arg_is_slice, generic_arg_is_text, generic_arg_optional_payload, generic_arg_pointee, generic_arg_product, generic_arg_scalar, generic_arg_slice_element, identity_to_generic_arg, identity_to_value_type, mode_is_mut, mode_is_read, require_value_type, slice_element_to_pointee, store_deref_info, store_enum_id, store_generic_arg, store_index_info, store_is_text, store_product_id, store_scalar, store_to_data_type, store_tuple_components, store_unify, store_unwrap_view, store_value_type, value_is_non_scalar, value_is_owned, value_scalar, value_type_to_store_id }
import super.super.interface_solving.interfaces
import super.super.resolution.name_lookup.same_type_identity
import super.super.resolution.intrinsics.intrinsic_root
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
        ref_cell_payload(context.types.store, context.declarations, context.layouts, cell).is_present() {
        let fields = read context.layouts[core][cell.index].fields
        present(try value_field_type(context.types.store, fields[1usize].field_type, span))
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
            try require_type(context.types.store, mut body, actual, ValueType.Concrete(scalar), span)
            Pointee.Scalar(scalar)
        },
        ValueType.Store(tid) => {
            if let present(sc) = store_scalar(tid) { Pointee.Scalar(sc) }
            else if let present(p) = store_product_id(context, tid) { Pointee.Product(p) }
            else if let present(e) = store_enum_id(context, tid) { Pointee.Enumeration(e) }
            else if context.types.store.array_parts(tid).is_present() { context.types.store.pointee_form(tid) }
            else { Pointee.Store(tid) }
        },
        ValueType.Array(array) => Pointee.Array(array),
        _ => { throw unsupported(span) }
    }
    let present(cell) = context.declarations[core].ref_cells.get(payload.identity_key()) else {
        body.product_demand = present(ProductDemand.RefCell(core, payload, span))
        throw unsupported(span)
    }
    if !owned_product_value(context.types.store, context.declarations, context.layouts, *cell) { throw unsupported(span) }
    body.record(id, Fact(present(ValueType.Product(*cell)), present(Binding.ConstructRefCell(*cell)), none))
    true
}

fn builtin_wrapper_origin<region r>(read context: Context<region r>, read body: Body, callee: SyntaxNode): ProductId? throws CheckError {
    let parsed = read context.source.syntax
    if !callee.kind.is(NodeKind.Field) { return none }
    let bytes = context.source.bytes.as_slice()
    if (try name(bytes, parsed, node(parsed, child(parsed, callee, 1u32)))).as_slice() != b"new" { return none }
    let owner = node(parsed, child(parsed, callee, 0u32))
    let present(core_root) = context.libraries.get(b"core".to_vec()) else { return none }
    if let present(cell_mod) = declared_module(context.sources, *core_root, b"cell".to_vec()) {
        if let present(root) = take try intrinsic_root(context, owner, b"Cell", b"cell"),
            unshadowed_core(context, body, root),
            let present(found) = context.declarations[cell_mod.index].type_names.get(b"Cell".to_vec()),
            let NominalType.Product(origin) = *found { return present(origin) }
        if let present(root) = take try intrinsic_root(context, owner, b"UnsafeCell", b"cell"),
            unshadowed_core(context, body, root),
            let present(found) = context.declarations[cell_mod.index].type_names.get(b"UnsafeCell".to_vec()),
            let NominalType.Product(origin) = *found { return present(origin) }
    }
    if let present(mem_mod) = declared_module(context.sources, *core_root, b"mem".to_vec()) {
        if let present(root) = take try intrinsic_root(context, owner, b"MaybeUninit", b"mem"),
            unshadowed_core(context, body, root),
            let present(found) = context.declarations[mem_mod.index].type_names.get(b"MaybeUninit".to_vec()),
            let NominalType.Product(origin) = *found { return present(origin) }
        if let present(root) = take try intrinsic_root(context, owner, b"ManuallyDrop", b"mem"),
            unshadowed_core(context, body, root),
            let present(found) = context.declarations[mem_mod.index].type_names.get(b"ManuallyDrop".to_vec()),
            let NominalType.Product(origin) = *found { return present(origin) }
    }
    if owner.kind.is(NodeKind.Name),
        let present(NominalType.Product(origin)) = try visible_nominal(context, context.owner.module_index, try name(bytes, parsed, owner), owner.span) {
        let oname = context.declarations[origin.module_index].products[origin.index].name.as_slice()
        if let present(cell_mod) = declared_module(context.sources, *core_root, b"cell".to_vec()),
            origin.module_index == cell_mod.index && (oname == b"Cell" || oname == b"UnsafeCell") {
            return present(origin)
        }
        if let present(mem_mod) = declared_module(context.sources, *core_root, b"mem".to_vec()),
            origin.module_index == mem_mod.index && (oname == b"MaybeUninit" || oname == b"ManuallyDrop") {
            return present(origin)
        }
    }
    none
}

fn builtin_cell_constructor<region r>(read context: Context<region r>, mut body: Body, callee: SyntaxNode,
    arguments: SyntaxNode, id: NodeId, reachable: bool, expected: ValueType?): bool throws CheckError {
    let parsed = read context.source.syntax
    let present(origin) = try builtin_wrapper_origin(context, body, callee) else { return false }
    if arguments.children.end - arguments.children.begin != 1u32 {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    let argument = child(parsed, arguments, 0u32)
    let span = node(parsed, argument).span
    let expected_prod = match expected {
        present(ValueType.Product(p)) => present(p),
        present(ValueType.Store(tid)) => store_product_id(context, tid),
        _ => none
    }
    let matched_expected = if let present(p) = expected_prod,
        let present(app) = context.declarations[p.module_index].products[p.index].application.as_view(),
        app.origin.is(origin), !context.layouts[p.module_index][p.index].fields.is_empty() {
        present(p)
    } else { none }
    let expected_payload = if let present(p) = matched_expected {
        let fields = read context.layouts[p.module_index][p.index].fields
        present(try value_field_type(context.types.store, fields[0usize].field_type, span))
    } else { none }
    let actual = try consuming_operand(context, mut body, argument, reachable, expected_payload)
    let present(value) = actual else {
        body.record(id, Fact(none, none, none))
        return true
    }
    if let present(ty) = expected_payload { try require_value_type(context, mut body, actual, ty, span) }
    if let ValueType.Integer(_) = value {
        let scalar = body.integers.known(value).or(Scalar.I32)
        try require_type(context.types.store, mut body, actual, ValueType.Concrete(scalar), span)
    }
    let prod = if let present(p) = matched_expected { p } else {
        let present(tid) = value_type_to_store_id(context.types.store, body.integers, value) else { throw unsupported(span) }
        let ga = GenericArgument.Store(tid)
        let present(found) = dependent_product_instance(context.declarations, origin, ga) else {
            body.product_demand = present(ProductDemand.UnaryDefault(origin, ga, span))
            throw unsupported(span)
        }
        found
    }
    body.record(id, Fact(present(ValueType.Product(prod)), present(Binding.Construct(prod)), none))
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
            let present(ValueType.Product(list)) = actual else { throw unsupported(array_node.span) }
            let present(application) = context.declarations[list.module_index].products[list.index].application.as_view() else {
                throw unsupported(array_node.span)
            }
            let present(alloc_root) = context.libraries.get(b"alloc".to_vec()) else { throw unsupported(array_node.span) }
            let present(vector) = declared_module(context.sources, *alloc_root, b"vec".to_vec()) else { throw unsupported(array_node.span) }
            if application.origin.module_index != vector.index || application.arguments.is_empty() ||
                context.declarations[application.origin.module_index].products[application.origin.index].name.as_slice() != b"List" {
                throw unsupported(array_node.span)
            }
            let (array, length) = if let success(scalar) = capture scalar_array_annotation(bytes, parsed, array_node) {
                if let present(dt) = context.types.store.find_array_data(scalar) { (dt.id(), scalar.count) }
                else {
                    body.product_demand = present(ProductDemand.ArrayType(scalar, array_node.span))
                    throw unsupported(array_node.span)
                }
            } else if let present(tid) = context.declarations[context.owner.module_index].typed_annotations.get(array_node.span.begin) {
                let present((_, count)) = context.types.store.array_parts(*tid) else { throw unsupported(array_node.span) }
                (*tid, count as usize)
            } else {
                if array_node.children.end - array_node.children.begin != 2u32 { throw unsupported(array_node.span) }
                let element = node(parsed, child(parsed, array_node, 0u32))
                let extent = node(parsed, child(parsed, array_node, 1u32))
                let pointee = try product_pointee(context.sources, context.declarations, context.mounts, context.libraries,
                    context.owner.module_index, none, element)
                let present(identity) = context.types.store.find_identity_named(pointee) else { throw unsupported(element.span) }
                let count = try const_array_count(context, context.owner.module_index, extent)
                if let present(dt) = context.types.store.find_array_type(identity.id(), count as u64) { (dt.id(), count) }
                else {
                    body.product_demand = present(ProductDemand.StoredArray(identity.id(), count, array_node.span))
                    throw unsupported(array_node.span)
                }
            }
            let present((element, _)) = context.types.store.array_parts(array) else { throw unsupported(array_node.span) }
            if !element.same(application.arguments[0usize].id()) {
                throw CheckError(CheckPhase.Type, node(parsed, argument).span, "array element type does not match the list element type")
            }
            let _ = try consuming_operand(context, mut body, argument, reachable, actual)
            let outcome = OutcomeType(EffectPayload.Value(nylon_types.CopyPayload.Store(array)),
                EffectPayload.Value(nylon_types.CopyPayload.Product(list)))
            if context.types.store.find_outcome_data(outcome).is_none() {
                body.product_demand = present(ProductDemand.OutcomeType(outcome, callee.span))
                throw unsupported(callee.span)
            }
            let result = if reachable { present(ValueType.Outcome(outcome)) } else { none }
            body.record(id, Fact(result, present(Binding.ArrayTryFrom(list, array, length, argument)), none))
            return result
        }
    }
    if !body.required_constant && try ref_cell_constructor(context, mut body, callee, arguments, id, reachable, expected_value) {
        if capturing { throw unsupported(item.span) }
        return checked_fact(body, id).or_panic().scalar
    }
    if !body.required_constant && try builtin_cell_constructor(context, mut body, callee, arguments, id, reachable, expected_value) {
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
            present(ValueType.Store(tid)) => super.store_support.store_product_id(context, tid),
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
                present(ValueType.Store(tid)) => super.store_support.store_product_id(context, tid),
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
            present(ValueType.Store(tid)) => super.store_support.store_product_id(context, tid),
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
            let present(ok_scalar) = signature.result.scalar() else { throw unsupported(item.span) }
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
            let ty = try signature_type(context.types.store, context.sources, context.declarations, context.layouts, context.mounts, context.libraries,
                context.owner.module_index, annotation, true, false, false, true)
            present(ValueType.from_data(context.types.store, ty))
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
    if try intrinsic_path(context, body, path, b"pin", intrinsic_scope, b"pin") {
        if body.required_constant {
            throw CheckError(CheckPhase.Feature, item.span, "unsupported expression in native required constant")
        }
        if arguments.children.end - arguments.children.begin != 1u32 {
            throw CheckError(CheckPhase.Type, arguments.span, "primitive operation requires exactly one operand")
        }
        let argument = child(parsed, arguments, 0u32)
        if node(parsed, argument).kind.is(NodeKind.NamedArgument) { throw unsupported(node(parsed, argument).span) }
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
                let result = present(ValueType.DoublePointer(access, nylon_types.ThinPointer(inner_acc, inner_pt)))
                body.record(id, Fact(result, present(Binding.NullPointer), none))
                return result
            }
            let target = if annotation.kind.is(NodeKind.TypeCallable) {
                Pointee.Scalar(Scalar.U8)
            } else {
                let argument = try super.super.generics.specialization.generic_call_argument(context, annotation)
                let present(pointee) = generic_arg_pointee(context.types.store, argument) else { throw unsupported(annotation.span) }
                pointee
            }
            if !thin_pointee(context.types.store, target, context.layouts) { throw unsupported(annotation.span) }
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
                                throw unsupported(node(parsed, operand).span)
                            }
                            lay.size
                        },
                        ValueType.Enumeration(e) => {
                            let en = read context.declarations[e.module_index].enumerations[e.index]
                            if !en.has_payloads { en.representation.hosted_layout().size }
                            else if let present(lay) = en.payload_layout { lay.size }
                            else { throw unsupported(node(parsed, operand).span) }
                        },
                        ValueType.Store(tid) => {
                            let present(sl) = nylon_types.store.layout.object_layout(context.types.store, tid) else {
                                throw unsupported(node(parsed, operand).span)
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
            reachable, expected_value, capturing, projecting) {
            DirectCallTarget.Resolved(function) => function,
        DirectCallTarget.Checked(result) => { return result }
        }
    }
    let (result, call) = try check_direct_arguments(context, mut body, id, target, arguments,
        instance.is_present() as usize, value_receiver, reachable, capturing, scoped_argument, item.span, callee.span)
    if let Binding.CaptureCall(_, _, _) = call {
        body.record(id, Fact(result, present(call), none))
        return result
    }
    finish_expression(mut body, id, result, present(call), byte_view)
}

copy enum DirectCallTarget { Resolved(FunctionId), Checked(ValueType?) }

fn contextual_interface_application<region r>(read context: Context<region r>, annotation: SyntaxNode): (interfaces.InterfaceId, List<Pointee>) throws CheckError {
    let scope = context.owner.module_index
    match take capture interface_application(context.sources, context.declarations,
        context.mounts, context.libraries, scope, annotation) {
        success(application) => { return take application }
        failure(_) => {}
    }
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    if !annotation.kind.is(NodeKind.TypeApply) { throw unsupported(annotation.span) }
    let head = node(parsed, child(parsed, annotation, 0u32))
    let present(NominalType.Interface(contract)) = try super.super.types.nominal_types.annotation_nominal(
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
fn constructor_inference_argument(read bytes: [u8], read parsed: Parsed, arguments: SyntaxNode, position: usize,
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

fn bind_field_application<region r>(read context: Context<region r>, target: ProductId, annotation: SyntaxNode,
    actual: ProductId, mut inferred: List<TypeIdentity?>): Unit {
    // An owner field (`heap T`) binds its payload parameter from the owner application's first argument.
    if annotation.kind.is(NodeKind.TypeOwner) && annotation.children.end - annotation.children.begin == 1u32 {
        let present(owned) = context.declarations[actual.module_index].products[actual.index].application.as_view() else { return }
        if owned.arguments.is_empty() { return }
        let owner_source = source_file(context.sources, target.module_index)
        let success(owner) = capture super.super.types.type_resolution.owner_origin(context.sources, context.declarations,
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
                throw unsupported(span)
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
                throw unsupported(span)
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
                throw unsupported(span)
            }
            none
        }
    }
}

fn delegated_witness<region r>(read context: Context<region r>, contract: interfaces.InterfaceId, target: interfaces.Target,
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

fn resolve_direct_target<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    id: NodeId, callee: SyntaxNode, arguments: SyntaxNode, reachable: bool, 
    expected_value: ValueType?, capturing: bool, projecting: bool): DirectCallTarget throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let scope = context.owner.module_index
    let target = if callee.kind.is(NodeKind.Projection) {
        let base_id = child(parsed, callee, 0u32)
        let base = node(parsed, base_id)
        let target = if base.kind.is(NodeKind.GenericApply) {
            // A generic enumeration base is materialized into enum_applications, not product_applications.
            if let present(enum_ref) = context.declarations[scope].enum_applications.get(base.span.begin) {
                interfaces.Target.Enumeration(*enum_ref)
            } else {
                let present(product_ref) = context.declarations[scope].product_applications.get(base.span.begin) else {
                    body.product_demand = present(ProductDemand.GenericApplyProduct(scope, base_id, base.span))
                    throw unsupported(base.span)
                }
                interfaces.Target.Product(*product_ref)
            }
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
            if body.required_constant || context.owner.index >= context.declarations[scope].functions.len() {
                throw unsupported(base.span)
            }
            let fn_params = read context.declarations[scope].functions[context.owner.index].parameters
            if fn_params.is_empty() { throw unsupported(base.span) }
            if let present((p, _)) = context.types.store.product_place(fn_params[0usize]) { interfaces.Target.Product(p) } else if let present((s, _)) = context.types.store.scalar_place(fn_params[0usize]) { interfaces.Target.Scalar(s) } else if let present((e, place_access)) = context.types.store.enumeration_place(fn_params[0usize]), let PointerAccess.Read = place_access { interfaces.Target.Enumeration(e) } else if let present(s) = fn_params[0usize].scalar() { interfaces.Target.Scalar(s) } else if let present(p) = context.types.store.product_of(fn_params[0usize]) { interfaces.Target.Product(p) } else if let present(e) = context.types.store.enumeration_of(fn_params[0usize]) { interfaces.Target.Enumeration(e)             } else if let present(p) = context.types.store.read_byte_product_of(fn_params[0usize]) { interfaces.Target.Product(p) } else {
                let tid = fn_params[0usize].id()
                let (inner, _, _) = store_unwrap_view(context, tid)
                if let present(p) = store_product_id(context, inner) { interfaces.Target.Product(p) }
                else if let present(s) = store_scalar(inner) { interfaces.Target.Scalar(s) }
                else if let present(e) = store_enum_id(context, inner) { interfaces.Target.Enumeration(e) }
                else { throw unsupported(base.span) }
            }
        } else if let present(subs) = context.declarations[scope].member_substitutions.get(context.owner.index),
            let present(ident) = subs.get(base_bytes.to_vec()) {
            let store = read context.types.store
            let tid = ident.id()
            let (inner, _, _) = store_unwrap_view(context, tid)
            if let present(p) = store_product_id(context, inner) { interfaces.Target.Product(p) }
            else if let present(s) = store_scalar(inner) { interfaces.Target.Scalar(s) }
            else if let present(e) = store_enum_id(context, inner) { interfaces.Target.Enumeration(e) }
            else {
                let m_sp = try name(bytes, parsed, node(parsed, child(parsed, callee, 2u32)))
                let argc = arguments.children.end - arguments.children.begin
                let is_eq = (m_sp.as_slice() == b"eq" || m_sp.as_slice() == b"ne") && argc == 2u32
                let is_key_view = m_sp.as_slice() == b"key_view" && argc == 1u32
                let is_copy_clone = m_sp.as_slice() == b"clone" && argc == 1u32
                let eq_ok = store_is_text(context, inner) || store.is_pointer(inner) || store.is_slice(inner) ||
                    if let present(pay) = store.optional_payload(inner) { store_scalar(pay).is_present() } else { false }
                let kv_ok = store_is_text(context, inner) || store.is_pointer(inner) || store.is_slice(inner) || store.is_optional(inner)
                let clone_ok = store.is_copy(inner) || store_is_text(context, inner)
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
                    let (handled, view) = try array_view_witness_call(context, mut body, id, arguments, inner, m_sp.as_slice(), reachable)
                    if handled { return DirectCallTarget.Checked(view) }
                    throw CheckError(CheckPhase.Type, callee.span, "unresolved interface witness method")
                }
        } else {
            let found_ti: usize? = if !context.type_arguments.is_empty() && !body.required_constant &&
                context.owner.index < context.declarations[scope].parameter_owners.len() {
                let origin = context.declarations[scope].parameter_owners[context.owner.index]
                if origin < context.declarations[scope].function_headers.len(),
                    let present(gen_sig) = context.declarations[scope].function_headers[origin].generics.as_view() {
                    var found: usize? = none
                    for ni in 0usize..gen_sig.names.len() {
                        if gen_sig.names[ni].as_slice() == base_bytes { found = present(ni); break }
                    }
                    found
                } else { none }
            } else { none }
            if let present(ti) = found_ti {
                let targ = context.type_arguments[ti]
                if let GenericArgument.Store(tid) = targ {
                    let store = read context.types.store
                    let (inner, _, _) = store_unwrap_view(context, tid)
                    if let present(shape) = store_erased_shape(context, inner) {
                        let iface_ann = node(parsed, child(parsed, callee, 1u32))
                        let m_sp = try name(bytes, parsed, node(parsed, child(parsed, callee, 2u32)))
                        let argc = (arguments.children.end - arguments.children.begin) as usize
                        let resolved_erased = match take capture contextual_interface_application(context, iface_ann) {
                            success((contract, _)) => erased_method_in(context, shape, contract, m_sp),
                            failure(_) => erased_method(context, shape, m_sp)
                        }
                        if argc >= 1usize, let present((owner, slot, _)) = resolved_erased {
                            let method = read context.declarations[0usize].erased_shapes[owner].methods[slot]
                            if method.unavailable.is_empty() && argc - 1usize == method.parameters.len() {
                                let recv_id = child(parsed, arguments, 0u32)
                                let recv_val = try expression(context, mut body, recv_id, reachable, false, false, present(ValueType.Erased(shape)), false, false, true)
                                var completes = recv_val.is_present()
                                for ai in 0usize..method.parameters.len() {
                                    let operand = child(parsed, arguments, (ai + 1usize) as u32)
                                    completes = (try call_argument(context, mut body, operand, reachable && completes, method.parameters[ai])) && completes
                                }
                                let res = if completes { present(ValueType.from_result(store, method.result)) } else { none }
                                if let present(error) = method.error { try erased_effect(mut body, error, node(parsed, id).span) }
                                body.record(id, Fact(res, present(Binding.ErasedCall(shape, owner, slot)), none))
                                return DirectCallTarget.Checked(res)
                            }
                        }
                        throw CheckError(CheckPhase.Type, callee.span, "unresolved interface witness method on erased type")
                    } else if let present(p) = store_product_id(context, inner) {
                        interfaces.Target.Product(p)
                    } else if let present(s) = store_scalar(inner) {
                        interfaces.Target.Scalar(s)
                    } else if let present(e) = store_enum_id(context, inner) {
                        interfaces.Target.Enumeration(e)
                    } else {
                        let m_sp = try name(bytes, parsed, node(parsed, child(parsed, callee, 2u32)))
                        let argc = arguments.children.end - arguments.children.begin
                        let is_eq = (m_sp.as_slice() == b"eq" || m_sp.as_slice() == b"ne") && argc == 2u32
                        let is_key_view = m_sp.as_slice() == b"key_view" && argc == 1u32
                        let is_copy_clone = m_sp.as_slice() == b"clone" && argc == 1u32
                        let eq_ok = store_is_text(context, inner) || store.is_pointer(inner) || store.is_slice(inner) ||
                            if let present(pay) = store.optional_payload(inner) { store_scalar(pay).is_present() } else { false }
                        let kv_ok = store_is_text(context, inner) || store.is_pointer(inner) || store.is_slice(inner) || store.is_optional(inner)
                        let clone_ok = store.is_copy(inner) || store_is_text(context, inner)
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
                        let (handled, view) = try array_view_witness_call(context, mut body, id, arguments, inner, m_sp.as_slice(), reachable)
                        if handled { return DirectCallTarget.Checked(view) }
                        throw CheckError(CheckPhase.Type, callee.span, "unresolved interface witness method")
                    }
                } else {
                    let m_sp = try name(bytes, parsed, node(parsed, child(parsed, callee, 2u32)))
                    let argc = arguments.children.end - arguments.children.begin
                    let is_copy_clone = m_sp.as_slice() == b"clone" && argc == 1u32
                    let clone_ok = if let GenericArgument.DirectCallback(_) = targ { true } else { false }
                    if is_copy_clone && clone_ok {
                        let a0 = child(parsed, arguments, 0u32)
                        let av = try expression(context, mut body, a0, reachable, false, false, none, false, false, true)
                        body.record(id, Fact(av, present(Binding.Ext(3u8, 0u8, a0, NodeId(0u32), NodeId(0u32))), none))
                        return DirectCallTarget.Checked(av)
                    }
                    throw CheckError(CheckPhase.Type, callee.span, "unresolved interface witness method")
                }
            } else if let present(scalar) = primitive_scalar(base_bytes) {
                interfaces.Target.Scalar(scalar)
            } else if let present(nominal) = try visible_nominal(context, scope,
                try name(bytes, parsed, base), base.span) {
                match nominal {
                    NominalType.Product(product) => {
                        let pdecl = read context.declarations[product.module_index].products[product.index]
                        if !pdecl.parameters.is_empty() && pdecl.application.is_none() {
                            var all_defaulted = true
                            for pi in 0usize..pdecl.parameters.len() {
                                if pdecl.parameters[pi].default_type.is_none() { all_defaulted = false; break }
                            }
                            if all_defaulted {
                                var default_pid: ProductId? = none
                                let cands = read context.declarations[product.module_index].products
                                for ci in 0usize..cands.len() {
                                    if let present(app) = cands[ci].application.as_view(), app.origin.is(product) {
                                        default_pid = present(ProductId(product.module_index, ci))
                                        break
                                    }
                                }
                                if let present(dp) = default_pid { interfaces.Target.Product(dp) }
                                else {
                                    body.product_demand = present(ProductDemand.DefaultProduct(scope, product, base.span))
                                    throw unsupported(base.span)
                                }
                            } else { interfaces.Target.Product(product) }
                        } else { interfaces.Target.Product(product) }
                    },
                    NominalType.Enumeration(enumeration) => interfaces.Target.Enumeration(enumeration),
                    _ => throw unsupported(base.span)
                }
            } else { throw unsupported(base.span) }
        }
        }
        let annotation = node(parsed, child(parsed, callee, 1u32))
        let method = try name(bytes, parsed, node(parsed, child(parsed, callee, 2u32)))
        if annotation.kind.is(NodeKind.TypeApply) &&
            context.declarations[scope].member_substitutions.get(context.owner.index).is_none() {
            let iface_args = node(parsed, child(parsed, annotation, 1u32))
            for offset in iface_args.children.begin..iface_args.children.end {
                let raw_id = parsed.children[offset as usize]
                let raw = node(parsed, raw_id)
                if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 { continue }
                let arg_id = if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 1u32 {
                    child(parsed, raw, 0u32)
                } else { raw_id }
                let arg_node = node(parsed, arg_id)
                // A generic enumeration argument is materialized into enum_applications, not product_applications.
                if arg_node.kind.is(NodeKind.TypeApply) &&
                    context.declarations[scope].product_applications.get(arg_node.span.begin).is_none() &&
                    context.declarations[scope].enum_applications.get(arg_node.span.begin).is_none() {
                    body.product_demand = present(ProductDemand.GenericApplyProduct(scope, arg_id, arg_node.span))
                    throw unsupported(arg_node.span)
                }
            }
        }
        let selected_target = match take capture contextual_interface_application(context, annotation) {
            success((contract, supplied)) => {
                match capture context.declarations[contract.module_index].interfaces.select(contract.index, target, take supplied, method, callee.span) {
                    success(fn_id) => present(fn_id),
                    failure(_) => {
                        // `T.(Into<U>).into(x)` is `U.(From<T>).from(x)`, as the blanket implementation spells it.
                        if let success((contract_again, supplied_again)) = capture contextual_interface_application(context, annotation),
                            let present(delegated) = delegated_witness(context, contract_again, target, supplied_again.as_slice(),
                                method.as_slice(), callee.span) {
                            return DirectCallTarget.Resolved(delegated)
                        }
                        // A witness supplied by a generic implementation (`extend<T> Range<T> implements
                        // RangeBounds<T>`, `extend<T> List<T> implements Borrow<[T]>`) is a member of the
                        // applied product, materialized on demand like its other generic members.
                        if let present(witness) = try generic_implementation_witness(context, mut body, target, method, callee.span) {
                            return DirectCallTarget.Resolved(witness)
                        }
                        if annotation.kind.is(NodeKind.TypeApply) && arguments.children.end - arguments.children.begin == 1u32 {
                            let arg_id = ungroup(parsed, child(parsed, arguments, 0u32))
                            let operand = if node(parsed, arg_id).kind.is(NodeKind.Unary) {
                                ungroup(parsed, child(parsed, node(parsed, arg_id), 0u32))
                            } else { arg_id }
                            if node(parsed, operand).kind.is(NodeKind.Name),
                                let success(spelling) = capture name(bytes, parsed, node(parsed, operand)),
                                let present(location) = context.resolve(body, spelling) {
                                let pointee = match location.scalar {
                                    present(ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.ReadByteProduct(p) | ValueType.RegionProduct(p, _) | ValueType.MutReceiverResult(p)) => present(Pointee.Product(p)),
                                    present(ValueType.Enumeration(e)) => present(Pointee.Enumeration(e)),
                                    present(ValueType.Concrete(s)) => present(Pointee.Scalar(s)),
                                    present(ValueType.Store(tid)) => {
                                        let (inner, _, _) = store_unwrap_view(context, tid)
                                        if let present(p) = store_product_id(context, inner) { present(Pointee.Product(p)) }
                                        else if let present(e) = store_enum_id(context, inner) { present(Pointee.Enumeration(e)) }
                                        else if let present(s) = store_scalar(inner) { present(Pointee.Scalar(s)) }
                                        else { none }
                                    },
                                    _ => none
                                }
                                if let present(pt) = pointee {
                                    var actual = List<Pointee>()
                                    actual.push(pt)
                                    if let success(fn_id) = capture context.declarations[contract.module_index].interfaces.select(
                                        contract.index, target, take actual, method, callee.span) {
                                        return DirectCallTarget.Resolved(fn_id)
                                    }
                                }
                            }
                        }
                        if let interfaces.Target.Product(p) = target,
                            (method.as_slice() == b"from" || method.as_slice() == b"try_from") &&
                            (context.declarations[contract.module_index].interfaces.declaration_name(contract.index).as_slice() == b"From" ||
                             context.declarations[contract.module_index].interfaces.declaration_name(contract.index).as_slice() == b"TryFrom") {
                            if let present(d) = context.declarations[p.module_index].inherent_methods.get((0u8, p.index, method.as_slice().to_vec())),
                                let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                                present(FunctionId(d.module_index, fi))
                            } else if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                                context.libraries, p, method.as_slice().to_vec(), false) {
                                body.product_demand = present(ProductDemand.GenericMethod(p, method.as_slice().to_vec(), callee.span))
                                throw unsupported(callee.span)
                            } else { none }
                        } else if let interfaces.Target.Product(p) = target,
                            let success(_) = capture context.declarations[contract.module_index].interfaces.read_instance(contract.index, p, callee.span) {
                            if let present(d) = context.declarations[p.module_index].inherent_methods.get((0u8, p.index, method.as_slice().to_vec())),
                                let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                                present(FunctionId(d.module_index, fi))
                            } else if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                                context.libraries, p, method.as_slice().to_vec(), false) {
                                body.product_demand = present(ProductDemand.GenericMethod(p, method.as_slice().to_vec(), callee.span))
                                throw unsupported(callee.span)
                            } else { none }
                        } else { none }
                    }
                }
            },
            failure(_) => {
                // Fallback when a parameterized interface arg (e.g. From<Heap<Text, A>>) uses an enclosing member type parameter:
                // peek the single call argument's resolved type to select the concrete witness.
                // An argument naming the specialized function's own type parameter (`R.(RangeBounds<Q>)`)
                // takes that parameter's actual type.
                var fallback: FunctionId? = try specialized_interface_witness(context, body, scope, annotation,
                    target, method, callee.span)
                if fallback.is_none() && annotation.kind.is(NodeKind.TypeApply) && arguments.children.end - arguments.children.begin == 1u32 {
                    let head = node(parsed, child(parsed, annotation, 0u32))
                    if head.kind.is(NodeKind.TypeName),
                        let success(present(NominalType.Interface(contract))) = capture super.super.types.nominal_types.annotation_nominal(
                            context.sources, context.declarations, context.mounts, context.libraries, scope, head) {
                        var arg_id = ungroup(parsed, child(parsed, arguments, 0u32))
                        if node(parsed, arg_id).kind.is(NodeKind.Unary) {
                            arg_id = ungroup(parsed, child(parsed, node(parsed, arg_id), 0u32))
                        }
                        if node(parsed, arg_id).kind.is(NodeKind.Name),
                            let success(arg_sp) = capture name(bytes, parsed, node(parsed, arg_id)) {
                          if let present(loc) = context.resolve(body, arg_sp) {
                            let pt_opt: Pointee? = match loc.scalar {
                                present(ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.ReadByteProduct(p)) => present(Pointee.Product(p)),
                                present(ValueType.Enumeration(e)) => present(Pointee.Enumeration(e)),
                                present(ValueType.Concrete(s)) => present(Pointee.Scalar(s)),
                                present(ValueType.Store(tid)) => {
                                    let (inner, _, _) = store_unwrap_view(context, tid)
                                    if let present(p) = store_product_id(context, inner) { present(Pointee.Product(p)) }
                                    else if let present(e) = store_enum_id(context, inner) { present(Pointee.Enumeration(e)) }
                                    else if let present(s) = store_scalar(inner) { present(Pointee.Scalar(s)) }
                                    else { none }
                                },
                                _ => none
                            }
                            if let present(pt) = pt_opt {
                                var supplied = List<Pointee>()
                                supplied.push(pt)
                                if let success(fn_id) = capture context.declarations[contract.module_index].interfaces.select(
                                    contract.index, target, take supplied, method, callee.span) {
                                    fallback = present(fn_id)
                                }
                            }
                          }
                        }
                    }
                }
                fallback
            }
        }
        if let present(fn_id) = selected_target { fn_id }
        else if method.as_slice() == b"clone" && arguments.children.end - arguments.children.begin == 1u32 {
            let clone_fn = if let interfaces.Target.Product(p) = target {
                if let present(d) = context.declarations[p.module_index].inherent_methods.get((0u8, p.index, b"clone".to_vec())),
                    let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                    present(FunctionId(d.module_index, fi))
                } else if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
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
                    let (contract, supplied) = try contextual_interface_application(context, annotation)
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
            let success((contract, supplied)) = take capture contextual_interface_application(context, annotation),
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
            let (contract, supplied) = try contextual_interface_application(context, annotation)
            try context.declarations[contract.module_index].interfaces.select(contract.index, target, take supplied, method, callee.span)
        }
    } else if callee.kind.is(NodeKind.Field) && node(parsed, child(parsed, callee, 0u32)).kind.is(NodeKind.GenericApply) {
        let base_id = child(parsed, callee, 0u32)
        let base_node = node(parsed, base_id)
        let member = node(parsed, child(parsed, callee, 1u32))
        // A generic enumeration base (`Choice<i32>.make()`) is materialized into enum_applications.
        let method_owner = if let present(enum_ref) = context.declarations[scope].enum_applications.get(base_node.span.begin) {
            InherentOwner.Enumeration(*enum_ref)
        } else {
            let present(product_ref) = context.declarations[scope].product_applications.get(base_node.span.begin) else {
                body.product_demand = present(ProductDemand.GenericApplyProduct(scope, base_id, base_node.span))
                throw unsupported(base_node.span)
            }
            InherentOwner.Product(*product_ref)
        }
        let present(method) = try inherent_method_declaration(context, method_owner, member, false) else {
            let method_name = try name(bytes, parsed, member)
            if let InherentOwner.Product(product) = method_owner {
                if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                    context.libraries, product, method_name, false) {
                    body.product_demand = present(ProductDemand.GenericMethod(product, take method_name, callee.span))
                    throw unsupported(callee.span)
                }
            } else if let InherentOwner.Enumeration(enumeration) = method_owner {
                if has_generic_enum_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                    context.libraries, enumeration, method_name) {
                    body.product_demand = present(ProductDemand.GenericEnumMethod(enumeration, take method_name, callee.span))
                    throw unsupported(callee.span)
                }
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
                        arguments, reachable, capturing)
                    body.record(id, Fact(value, none, none))
                    return DirectCallTarget.Checked(value)
                }
                let value = try infer_generic_call(context, mut body, NodeId(id.index), method, signature,
                    arguments, reachable, capturing, projecting, expected_value)
                body.record(id, Fact(value, none, none))
                return DirectCallTarget.Checked(value)
            }
            throw unsupported(callee.span)
        }
        if body.required_constant && !is_const_function(context, method) {
            throw CheckError(CheckPhase.Constant, callee.span, "only const functions can be called in a constant expression")
        }
        FunctionId(method.module_index, index)
    } else if let present(method) = try static_method_or_infer(context, mut body, callee, arguments, expected_value) {
        let present(index) = context.declarations[method.module_index].definition_ids[method.index] else {
            let header = read context.declarations[method.module_index].function_headers[method.index]
            if let present(signature) = header.generics.as_view() {
                if body.required_constant && !is_const_function(context, method) {
                    throw CheckError(CheckPhase.Constant, callee.span, "only const functions can be called in a constant expression")
                }
                if signature.implicit_read && !body.required_constant {
                    let value = try specialize_read_call(context, mut body, NodeId(id.index), method, signature,
                        arguments, reachable, capturing)
                    body.record(id, Fact(value, none, none))
                    return DirectCallTarget.Checked(value)
                }
                let value = try infer_generic_call(context, mut body, NodeId(id.index), method, signature,
                    arguments, reachable, capturing, projecting, expected_value)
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
        // `bool.default()`: a static method a primitive gets from an interface implementation.
        if callee.kind.is(NodeKind.Field), node(parsed, child(parsed, callee, 0u32)).kind.is(NodeKind.Name) {
            let owner = node(parsed, child(parsed, callee, 0u32))
            if let present(scalar) = primitive_scalar(read bytes[owner.span.begin as usize..owner.span.end as usize]),
                let present(witness) = try scalar_witness_method(context, scalar, none, node(parsed, child(parsed, callee, 1u32))) {
                return DirectCallTarget.Resolved(witness)
            }
        }
        if callee.kind.is(NodeKind.Field) {
            try require_callable_type_member(context, body, scope, callee)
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
            has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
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
                if !context.type_arguments.is_empty() && !body.required_constant &&
                    context.owner.index < context.declarations[context.owner.module_index].parameter_owners.len() {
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
                            if let present(identity) = try field_closure_identity(context, mut body, target, 0usize, argument, List<TypeIdentity?>()),
                                let present(product) = store_product_id(context, identity.id()) {
                                first_value = present(ValueType.Product(product))
                            } else {
                                first_value = try expression(context, mut body, argument, reachable, false, false, none)
                            }
                            let present(value) = first_value else { throw unsupported(annotation.span) }
                            let identity = if let ValueType.Integer(_) = value {
                                GenericArgument.Store(DataType.from_scalar(body.integers.known(value).or(Scalar.I32)).id())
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
                                if let present(ValueType.DoublePointer(_, inner)) = actual {
                                    let identity = GenericArgument.Store(context.types.store.thin_pointer_id(inner))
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
                        if let present(p) = a0_prod, let present(pid) = context.types.store.product_id_type(p) {
                            let identity = GenericArgument.Store(pid)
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
            } else if let present(ValueType.Product(exp) | ValueType.RegionProduct(exp, _)) = expected_value,
                let present(app) = context.declarations[exp.module_index].products[exp.index].application.as_view(),
                app.origin.is(target) {
                // The expected application fixes the arguments; a same-named parameter of the
                // enclosing generic body must not stand in for the product's own parameter.
                present(exp)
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
                    let (field_name, ann, _) = try product_member(source.bytes.as_slice(), source.syntax, field)
                    let field_argument = constructor_inference_argument(bytes, parsed, arguments, fi, field_name)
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
                    if let present(slot) = matched_slot, inferred[slot].is_none(), let present(arg_id) = field_argument {
                        let closure_identity = if match_kind == 1u8 {
                            try field_closure_identity(context, mut body, target, slot, arg_id, inferred)
                        } else { none }
                        let av = if let present(identity) = closure_identity,
                            let present(product) = store_product_id(context, identity.id()) {
                            present(ValueType.Product(product))
                        } else {
                            try expression(context, mut body, arg_id, reachable, false, false, none, false, false, true)
                        }
                        if let present(actual) = av {
                            let store = read context.types.store
                            let ti: TypeIdentity? = if match_kind == 2u8 {
                                match actual {
                                    ValueType.Store(tid) => if let present((pt_tid, _)) = store.pointee_of(tid) {
                                        present(TypeIdentity.Store(pt_tid))
                                    } else { none },
                                    _ => none
                                }
                            } else if match_kind == 3u8 {
                                match actual {
                                    ValueType.Optional(cp) => if let present(pt) = copy_payload_to_store_id(store, cp) {
                                        present(TypeIdentity.Store(pt))
                                    } else { none },
                                    ValueType.Store(tid) => if let present(pay_tid) = store.optional_payload(tid) {
                                        present(TypeIdentity.Store(pay_tid))
                                    } else { none },
                                    _ => none
                                }
                            } else {
                                match actual {
                                    ValueType.Product(p) | ValueType.ReadProduct(p) => store.find_identity_named(Pointee.Product(p)),
                                    ValueType.Enumeration(e) => store.find_identity_named(Pointee.Enumeration(e)),
                                    ValueType.Concrete(_) | ValueType.Integer(_) =>
                                        store.find_identity_named(Pointee.Scalar(body.integers.known(actual).or(Scalar.I32))),
                                    ValueType.Optional(cp) => store.find_identity_optional(cp),
                                    ValueType.Store(tid) => present(TypeIdentity.Store(tid)),
                                    _ => if actual.is_text() { store.find_identity_text() } else { none }
                                }
                            }
                            if ti.is_present() { inferred[slot] = ti }
                        }
                    }
                    // A field written over an application (`Shared<Slot<T>>`) binds the parameters
                    // from the argument's application before any same-named outer parameter can.
                    if matched_slot.is_none() && (ann.kind.is(NodeKind.TypeApply) || ann.kind.is(NodeKind.TypeOwner)) {
                        if let present(arg_id) = field_argument,
                            let success(present(actual)) = capture expression(context, mut body, arg_id, reachable, false, false, none, false, false, true) {
                            let applied = match actual {
                                ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.RegionProduct(p, _) => present(p),
                                ValueType.Store(tid) => store_product_id(context, tid),
                                _ => none
                            }
                            if let present(p) = applied { bind_field_application(context, target, ann, p, mut inferred) }
                        }
                    }
                    fi += 1usize
                }
                if let present(subst) = context.declarations[context.owner.module_index].member_substitutions.get(context.owner.index) {
                    for slot in 0usize..param_count {
                        if inferred[slot].is_none(), let present(ti) = subst.get(header.parameters[slot].name) {
                            inferred[slot] = present(*ti)
                        }
                    }
                }
                if !context.type_arguments.is_empty() && !body.required_constant &&
                    context.owner.index < context.declarations[context.owner.module_index].parameter_owners.len() {
                    let hdr_idx = context.declarations[context.owner.module_index].parameter_owners[context.owner.index]
                    if hdr_idx < context.declarations[context.owner.module_index].function_headers.len(),
                        let present(gsig) = context.declarations[context.owner.module_index].function_headers[hdr_idx].generics.as_view() {
                        for slot in 0usize..param_count {
                            if inferred[slot].is_present() { continue }
                            let pname = header.parameters[slot].name.as_slice()
                            for ni in 0usize..gsig.names.len() {
                                if gsig.names[ni].as_slice() == pname && ni < context.type_arguments.len(),
                                    let present(ti) = context.type_arguments[ni].find_identity(context.types.store) {
                                    inferred[slot] = present(ti)
                                    break
                                }
                            }
                        }
                    }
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
            let header = read context.declarations[product.module_index].products[product.index]
            let union_type = node(source_file(context.sources, product.module_index).syntax, header.declaration).kind.is(NodeKind.Union)
            let supplied_count = (arguments.children.end - arguments.children.begin) as usize
            if union_type && supplied_count != 1usize {
                throw CheckError(CheckPhase.Type, item.span, "union constructor requires exactly one named field")
            }
            if !union_type && supplied_count != fields.len() {
                throw CheckError(CheckPhase.Type, item.span, "constructor argument count does not match its fields")
            }
            // Arguments are checked in source order; a named argument selects its field.
            var field_order = List<usize>()
            var supplied = List<bool>()
            supplied.resize(fields.len(), false)
            for position in 0usize..supplied_count {
                let raw = node(parsed, child(parsed, arguments, position as u32))
                var selected = position
                if raw.kind.is(NodeKind.NamedArgument) && raw.children.end - raw.children.begin == 2u32 {
                    let spelled = try name(bytes, parsed, node(parsed, child(parsed, raw, 0u32)))
                    selected = fields.len()
                    for candidate in 0usize..fields.len() {
                        if fields[candidate].name.as_slice() == spelled.as_slice() { selected = candidate; break }
                    }
                    if selected == fields.len() { throw CheckError(CheckPhase.Name, raw.span, "unknown field") }
                } else if union_type {
                    throw CheckError(CheckPhase.Type, raw.span, "union constructor requires exactly one named field")
                }
                if supplied[selected] { throw CheckError(CheckPhase.Name, raw.span, "duplicate constructor field argument") }
                supplied[selected] = true
                field_order.push(selected)
            }
            var completes = true
            for position in 0usize..supplied_count {
                let field_index = field_order[position]
                let field = read fields[field_index]
                if !(try super.places.product_field_visible(context, product, field_index, context.owner.module_index)) {
                    throw CheckError(CheckPhase.Name, callee.span, "constructor has a private product field")
                }
                let raw_argument = child(parsed, arguments, position as u32)
                let argument = if node(parsed, raw_argument).kind.is(NodeKind.NamedArgument) &&
                    node(parsed, raw_argument).children.end - node(parsed, raw_argument).children.begin == 2u32 {
                    child(parsed, node(parsed, raw_argument), 1u32)
                } else { raw_argument }
                let span = node(parsed, argument).span
            if let present(view) = super.places.stored_scalar_view(context, product, field_index) {
                completes = (try call_argument(context, mut body, argument, reachable && completes, view)) && completes
                if let present(source) = body.mutable_arguments.get(argument.index),
                    let super.super.MutArgument.Temporary(_) = *source {
                    throw CheckError(CheckPhase.Ownership, span, "a stored view requires a stable backing place")
                }
                continue
            }
            let ftid = field.field_type.id()
            let fdt = DataType.Store(ftid)
            if let present((sink_id, _)) = context.types.store.field_erased_mut_write_of(field.field_type) {
                var operand = ungroup(parsed, argument)
                let outer = node(parsed, operand)
                if outer.kind.is(NodeKind.Unary) { operand = ungroup(parsed, child(parsed, outer, 0u32)) }
                let present(place) = try checked_place(context, mut body, operand) else { throw unsupported(span) }
                if place.borrowed_field || !place.path.root.parameter || !place.path.fields.is_empty() { throw unsupported(span) }
                let param_idx = place.path.root.index
                if body.required_constant || context.owner.index >= context.declarations[context.owner.module_index].functions.len() {
                    throw unsupported(span)
                }
                let parameter = context.declarations[context.owner.module_index].functions[context.owner.index].parameters[param_idx]
                let present(writer_prod) = context.types.store.mut_product_place(parameter) else { throw unsupported(span) }
                try loan_place(mut body, place, argument, operand, span, reachable && completes, LoanMode.Exclusive)
                let sink_scope = sink_id.module_index
                let present(sw_decl_idx) = context.declarations[sink_scope].names.get(b"sink_write".to_vec()) else { throw unsupported(span) }
                let sw_decl = super.super.FunctionDeclaration(sink_scope, *sw_decl_idx)
                let err_ty = if let present(found_err) = context.declarations[sink_scope].type_names.get(b"Error".to_vec()),
                    let NominalType.Product(ep) = *found_err {
                    present(context.types.store.product_data(ep))
                } else { none }
                body.record(argument, Fact(present(ValueType.Product(sink_id)), none, none))
                body.specializations.push(Specialization(argument, sw_decl,
                    SpecializationArguments.Explicit(alloc.vec.from_array([GenericArgument.Store(context.types.store.product_data(writer_prod).id())]),
                        present(DataType.from_scalar(Scalar.Unit)), err_ty, none, none),
                    SpecializedEffect.ErasedWriteSink(sink_id, param_idx)))
                let present(common) = backing.common(SliceBacking.Parameter(param_idx)) else { throw unsupported(span) }
                backing = common
                continue
            }
            if let present((target, _, PointerAccess.Mut)) = context.types.store.field_region_product_of(field.field_type) {
                completes = (try call_argument(context, mut body, argument, reachable && completes,
                    context.types.store.place(Pointee.Product(target), PointerAccess.Mut))) && completes
                var operand = ungroup(parsed, argument)
                let outer = node(parsed, operand)
                if outer.kind.is(NodeKind.Unary) { operand = ungroup(parsed, child(parsed, outer, 0u32)) }
                let present(place) = try checked_place(context, mut body, operand) else { throw unsupported(span) }
                if place.borrowed_field { throw unsupported(span) }
                let origin = if place.path.root.parameter {
                    if body.required_constant || context.owner.index >= context.declarations[context.owner.module_index].functions.len() {
                        throw unsupported(span)
                    }
                    let parameter = context.declarations[context.owner.module_index].functions[context.owner.index].parameters[place.path.root.index]
                    let present(_) = context.types.store.mut_product_place(parameter) else { throw unsupported(span) }
                    SliceBacking.Parameter(place.path.root.index)
                } else {
                    SliceBacking.Anonymous
                }
                let present(common) = backing.common(origin) else { throw unsupported(span) }
                backing = common
                continue
            }
            let region_product_field = if let present((target, _, access)) = context.types.store.field_region_product_of(field.field_type) {
                present((target, access))
            } else if let present((target, access)) = context.types.store.product_place(fdt) {
                present((target, access))
            } else { none }
            if let present((target, access)) = region_product_field {
                completes = (try call_argument(context, mut body, argument, reachable && completes,
                    context.types.store.place(Pointee.Product(target), access))) && completes
                if let PointerAccess.Read = access,
                    let present(source) = body.mutable_arguments.get(argument.index), let super.super.MutArgument.Temporary(_) = *source {
                    throw CheckError(CheckPhase.Region, span, "a stored read view requires a stable backing place")
                }
                if state.region_field.is_present() {
                    var operand = ungroup(parsed, argument)
                    let item = node(parsed, operand)
                    if item.kind.is(NodeKind.Unary) { operand = ungroup(parsed, child(parsed, item, 0u32)) }
                    let origin = if let present(fact) = checked_fact(body, operand),
                        let present(Binding.Parameter(index)) = fact.binding,
                        !body.required_constant && context.owner.index < context.declarations[context.owner.module_index].functions.len(),
                        context.types.store.is_receiver_borrow(context.declarations[context.owner.module_index].functions[context.owner.index].parameters[index]) {
                        SliceBacking.Parameter(index)
                    } else { SliceBacking.Anonymous }
                    let present(common) = backing.common(origin) else { throw unsupported(span) }
                    backing = common
                }
                continue
            }
            if let present(nested) = context.types.store.product_of(fdt),
                context.layouts[nested.module_index][nested.index].region_field.is_present() {
                let actual = try expression(context, mut body, argument, reachable && completes, false, false,
                    present(ValueType.RegionProduct(nested, SliceBacking.Anonymous)))
                if let present(value) = actual {
                    if let ValueType.RegionProduct(found, origin) = value, found.is(nested) {
                        let present(common) = backing.common(origin) else { throw unsupported(span) }
                        backing = common
                    } else if let ValueType.Product(found) = value, found.is(nested) {
                        // An owned regional value (a specialized by-value parameter) carries no named backing.
                        let present(common) = backing.common(SliceBacking.Anonymous) else { throw unsupported(span) }
                        backing = common
                    } else { throw CheckError(CheckPhase.Type, span, "regional field requires the declared nominal product") }
                } else { completes = false }
                continue
            }
                let expected = try value_field_type(context.types.store, field.field_type, span)
                let owner = read context.declarations[context.owner.module_index]
                let has_owner_fn = !body.required_constant && context.owner.index < owner.functions.len()
                let actual = if position == 0usize && field_index == 0usize && first_value.is_present() {
                    first_value
                } else if let present(fact) = checked_fact(body, argument),
                    let present(Binding.ClosureConstruct(_)) = fact.binding {
                    fact.scalar
                } else if has_owner_fn && owner.interface_defaults.contains_key(context.owner.index) &&
                    owner.functions[context.owner.index].result.is(context.types.store.product_data(product)),
                    node(parsed, argument).kind.is(NodeKind.Name),
                    context.owner.index < owner.parameter_owners.len(),
                    let present(slot) = owner.parameters[owner.parameter_owners[context.owner.index]].get(
                        try name(bytes, parsed, node(parsed, argument))), *slot < owner.functions[context.owner.index].parameters.len(),
                    let present(input_type) = context.types.store.product_of(owner.functions[context.owner.index].parameters[*slot]),
                    let ValueType.Product(inner) = expected, inner.is(input_type) {
                    try take_owned_place(context, mut body, argument, argument, reachable && completes)
                } else {
                    try expression(context, mut body, argument, reachable && completes, expected.is_byte_view(),
                        false, present(expected))
                }
                if state.region_field.is_present(), let present((_, SliceBacking.Parameter(_))) = context.types.store.field_slice_of(field.field_type) {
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
                } else if let present(SliceBacking.Parameter(_)) = context.types.store.text_backing_of(fdt) {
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
            let result = if !completes { none } else if state.region_field.is_present() {
                present(ValueType.RegionProduct(product, backing))
            } else { present(ValueType.Product(product)) }
            body.record(id, Fact(result, present(Binding.Construct(product)), none))
            return DirectCallTarget.Checked(result)
        }
        if callee.kind.is(NodeKind.Name) && identifier.as_slice() == b"from_valid_bytes" &&
            arguments.children.end - arguments.children.begin == 1u32,
            !body.required_constant && context.owner.index < context.declarations[scope].functions.len(),
            let present(found_str) = context.declarations[scope].type_names.get(b"String".to_vec()),
            let NominalType.Product(str_origin) = *found_str,
            let present(ret_str) = context.types.store.product_of(context.declarations[scope].functions[context.owner.index].result),
            let present(app) = context.declarations[ret_str.module_index].products[ret_str.index].application.as_view(),
            app.origin.is(str_origin) {
            let arg0 = child(parsed, arguments, 0u32)
            let av = try expression(context, mut body, arg0, reachable, false, false, none, false, false, true)
            let res = if av.is_present() { present(ValueType.Product(ret_str)) } else { none }
            body.record(id, Fact(res, present(Binding.Construct(ret_str)), none))
            return DirectCallTarget.Checked(res)
        }
        let declaration = if let present(target) = custom { target }
            else {
                let lookup_scope = if callee.kind.is(NodeKind.Name),
                    let present(def_scope) = macro_reference_scope(context.source, callee.span.begin) { def_scope }
                    else { module_index }
                try function_target(context, lookup_scope, identifier, callee.span)
            }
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
                            let present(pt) = context.types.store.identity_pointee(*found_sub) {
                            known_elem = present(pt)
                        }
                    }
                }
            }
            if cl_node.kind.is(NodeKind.Closure) && known_elem.is_present() {
                let res = try check_sort_call(context, mut body, id, a1, known_elem, none, false, true, reachable)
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
                    arguments, reachable, capturing)
                body.record(id, Fact(value, none, none))
                return DirectCallTarget.Checked(value)
            }
            if let present(signature) = header.generics.as_view() {
                let value = try infer_generic_call(context, mut body, NodeId(id.index), declaration, signature,
                    arguments, reachable, capturing, projecting, expected_value)
                body.record(id, Fact(value, none, none))
                return DirectCallTarget.Checked(value)
            }
            throw CheckError(CheckPhase.Feature, callee.span, "native generic calls require explicit scalar type arguments")
        }
        FunctionId(declaration.module_index, index)
    }
    DirectCallTarget.Resolved(target)
}

fn generic_arg_from_value<region r>(read context: Context<region r>, mut body: Body, value: ValueType): GenericArgument? {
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

fn infer_generic_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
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
                            throw unsupported(span)
                        }
                        if let ValueType.Outcome(outcome) = value, context.types.store.find_outcome_data(outcome).is_none() {
                            body.product_demand = present(ProductDemand.OutcomeType(outcome, span))
                            throw unsupported(span)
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
                            throw unsupported(span)
                        }
                        if let ValueType.Outcome(outcome) = value, context.types.store.find_outcome_data(outcome).is_none() {
                            body.product_demand = present(ProductDemand.OutcomeType(outcome, span))
                            throw unsupported(span)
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
                        } else { throw unsupported(span) }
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
                                else { throw unsupported(span) }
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
                            } else { throw unsupported(span) }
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
                            throw unsupported(span)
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
                        throw unsupported(span)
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
        for obligation in super.super.generics.obligations.generic_obligations(signature.bounds[i]) {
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
            throw CheckError(CheckPhase.Type, arguments.span, "cannot infer generic type argument")
        }
        actual_types.push(actual)
    }
    try super.super.generics.obligations.check_thread_bounds(context, signature, actual_types, node(parsed, id).span)
    let (result_data, computed_value): (DataType?, ValueType) = if let GenericType.DependentProduct(origin, slot) = signature.result {
        let present(product) = dependent_product_instance(context.declarations, origin, actual_types[slot]) else {
            body.product_demand = present(ProductDemand.UnaryDefault(origin, actual_types[slot], arguments.span))
            throw unsupported(arguments.span)
        }
        let dt = context.types.store.product_data(product)
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else if let GenericType.CopyProductParameter(origin, slot) = signature.result {
        let dt = context.types.store.product_data(try dependent_copy_product(context, mut body, origin, actual_types[slot], arguments.span))
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else if let GenericType.DependentEnumeration(origin, slot) = signature.result {
        let present(enumeration) = dependent_enum_instance(context.declarations, origin, actual_types[slot]) else {
            body.product_demand = present(ProductDemand.UnaryEnumDefault(origin, actual_types[slot], arguments.span))
            throw unsupported(arguments.span)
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
                    _ => throw CheckError(CheckPhase.Feature, arguments.span, "native generic parameter results require scalar types")
                }
                (context.types.store.find_optional_data(cp), ValueType.Optional(cp))
            } else {
                throw CheckError(CheckPhase.Feature, arguments.span, "native generic parameter results require scalar types")
            }
        } else {
            throw CheckError(CheckPhase.Feature, arguments.span, "native generic parameter results require scalar types")
        }
    } else if let GenericType.Store(tid) = signature.result, tid.same(nylon_types.store.records.TypeId.unit()),
        let present(ValueType.Product(exp)) = expected_value,
        context.declarations[exp.module_index].products[exp.index].application.is_present() {
        let dt = context.types.store.product_data(exp)
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else {
        throw CheckError(CheckPhase.Feature, arguments.span, "native generic parameter results require scalar types")
    }
    // A region-product result views its by-value region-product argument.
    let regional_value = if header.method_receiver.is_none(), let present(dt) = result_data {
        try super.super.generics.specialization.regional_generic_result(context, body, signature, arguments, dt, arguments.span)
    } else { none }
    let result_value = if let present(regional) = regional_value { regional } else { computed_value }
    let span = node(parsed, id).span
    let result_never = if let present(dt) = result_data { dt.is_scalar(Scalar.Never) } else { false }
    let (error, effect, value) = if let present(abstract) = signature.error {
        let resolved = if let GenericType.DependentProduct(origin, slot) = abstract {
            let present(product) = dependent_product_instance(context.declarations, origin, actual_types[slot]) else {
                body.product_demand = present(ProductDemand.UnaryDefault(origin, actual_types[slot], span))
                throw unsupported(span)
            }
            context.types.store.product_data(product)
        } else if let GenericType.CopyProductParameter(origin, slot) = abstract {
            context.types.store.product_data(try dependent_copy_product(context, mut body, origin, actual_types[slot], span))
        } else if let GenericType.Store(err_tid) = abstract, err_tid.same(nylon_types.store.records.TypeId.unit()),
            let present(err_node) = header.error {
            // A nested generic throws type (`E<P<T>>`) was deferred as Unit; resolve it per call.
            let (err_data, _) = try resolve_generic_unit_result(context, mut body, declaration, signature,
                actual_types.as_slice(), none, span, present(err_node))
            let present(err_resolved) = err_data else { throw unsupported(span) }
            err_resolved
        } else if let present(sub) = substitute(context.types.store, abstract, actual_types.as_slice(), context.layouts) {
            sub
        } else {
            throw unsupported(span)
        }
        if capturing {
            let ok = if let present(dt) = result_data, let present(p) = context.types.store.effect_payload(dt) { p }
                else if let present(dt) = result_data, let present((rp, _)) = context.types.store.region_product_of(dt) {
                    EffectPayload.Value(nylon_types.CopyPayload.Product(rp))
                }
                else if let ValueType.Optional(cp) = result_value { EffectPayload.Optional(cp) }
                else if result_never { EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.Never)) }
                else { throw unsupported(span) }
            let err = if let present(p) = context.types.store.effect_payload(resolved) { p }
                else if resolved.is_scalar(Scalar.Never) { EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.Unit)) }
                else if let present((ep, _)) = context.types.store.region_product_of(resolved) {
                    EffectPayload.Value(nylon_types.CopyPayload.Product(ep))
                }
                else { throw unsupported(span) }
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

fn layout_operand_type<region r>(read context: Context<region r>, annotation: SyntaxNode): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    var ann = annotation
    while ann.kind.is(NodeKind.TypeGroup) { ann = node(parsed, child(parsed, ann, 0u32)) }
    if ann.kind.is(NodeKind.TypeName) && ann.children.end - ann.children.begin == 1u32 {
        let sp = try name(bytes, parsed, node(parsed, child(parsed, ann, 0u32)))
        if !context.type_arguments.is_empty() && context.owner.index < context.declarations[context.owner.module_index].parameter_owners.len() {
            let scope = read context.declarations[context.owner.module_index]
            let origin = scope.parameter_owners[context.owner.index]
            if origin < scope.function_headers.len(),
                let present(signature) = scope.function_headers[origin].generics.as_view(),
                let present(ti) = try generic_parameter(bytes, parsed, ann, signature.names) {
                return if let GenericArgument.Store(tid) = context.type_arguments[ti] {
                    if context.types.store.identity_is_text(TypeIdentity.Store(tid)) {
                        present(ValueType.Text(SliceBacking.Anonymous))
                    } else {
                        identity_to_value_type(context, TypeIdentity.Store(tid))
                    }
                } else { none }
            }
        }
        if let present(subs) = context.declarations[context.owner.module_index].member_substitutions.get(context.owner.index),
            let present(ident) = subs.get(sp) {
            if context.types.store.identity_is_text(*ident) { return present(ValueType.Text(SliceBacking.Anonymous)) }
            return super.store_support.identity_to_value_type(context, *ident)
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
    if let success(ft) = capture product_field_type(context.types.store, context.sources, context.declarations, context.mounts,
        context.libraries, context.owner.module_index, none, ann) {
        let store = read context.types.store
        let id = ft.id()
        let dt = DataType.Store(id)
        if let present(s) = dt.scalar() { return present(ValueType.Concrete(s)) }
        if let present(p) = store.product_of(dt) { return present(ValueType.Product(p)) }
        if let present(e) = store.enumeration_of(dt) { return present(ValueType.Enumeration(e)) }
        if let present(a) = store.array_of(dt) { return present(ValueType.Array(a)) }
        if let present(cp) = store.optional_payload_of(dt) { return present(ValueType.Optional(cp)) }
        if store.is_text_data(dt) { return present(ValueType.Text(SliceBacking.Anonymous)) }
        if let present((pt, backing)) = store.field_slice_of(ft) {
            if let Pointee.Scalar(Scalar.U8) = pt {
                if let SliceBacking.Static | SliceBacking.Parameter(_) = backing {
                    return present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous))
                }
            }
            if let SliceBacking.Parameter(_) = backing, let present(se) = SliceElement.from_pointee(pt) {
                return present(ValueType.TrackedSlice(se, SliceBacking.Anonymous))
            }
            return none
        }
        if let present(acc) = store.byte_slice_pointer_of(dt) { return present(ValueType.ByteSlicePointer(acc)) }
        if !store.is_byte_tail_field(ft) && !store.is_mutable_region_bytes_field(ft) &&
            store.field_region_product_of(ft).is_none() && store.field_erased_mut_write_of(ft).is_none() &&
            store.field_erased_pointer_of(ft).is_none() && store.outcome_of(dt).is_none() && !store.is_callable(id) {
            return present(store_value_type(context, id))
        }
        return none
    }
    none
}

// `Type.member(...)` naming a type rather than a module: a body-less interface method and a
// destructor cannot be called through the type name.
fn require_callable_type_member<region r>(read context: Context<region r>, read body: Body, scope: usize,
    callee: SyntaxNode): Unit throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let base = node(parsed, child(parsed, callee, 0u32))
    let member = node(parsed, child(parsed, callee, 1u32))
    if !base.kind.is(NodeKind.Name) || !member.kind.is(NodeKind.Name) { return }
    let base_name = try name(bytes, parsed, base)
    if context.resolve(body, base_name).is_present() || declared_module(context.sources, scope, base_name).is_present() { return }
    let present(nominal) = context.declarations[scope].type_names.get(base_name) else { return }
    let member_name = try name(bytes, parsed, member)
    match *nominal {
        NominalType.Interface(contract) => {
            let defined = source_file(context.sources, contract.module_index)
            let table = read context.declarations[contract.module_index].interfaces
            for method in table.method_declarations(contract.index) {
                let shape = try interfaces.method_shape(defined.bytes.as_slice(), defined.syntax, node(defined.syntax, method))
                if shape.name == member_name && shape.body.is_none() {
                    throw CheckError(CheckPhase.Type, callee.span,
                        "an interface method without a body cannot be called through the interface name; call it as a method or as 'T.(Interface).method'")
                }
            }
        },
        NominalType.Product(product) => {
            if member_name.as_slice() == b"drop" && context.declarations[product.module_index].products[product.index].destructor.is_present() {
                throw CheckError(CheckPhase.Ownership, callee.span, "cannot invoke a destructor directly")
            }
        },
        _ => {}
    }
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

// Whether the method `method` declared in the body of product `origin` has its own generic
// parameters; none when the body declares no such method.
fn declared_method_generics<region r>(read context: Context<region r>, origin: ProductId, read method: [u8]): bool? {
    // Methods of the product, wherever declared, are its inherent methods: their own declaration
    // says whether they bind generic parameters (`fn make<U>()`), separate from the owner's.
    let wanted = read method[0usize..method.len()]
    if let present(found) = context.declarations[origin.module_index].inherent_methods.get((0u8, origin.index, wanted.to_vec())) {
        let declaration = *found
        let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
        let declared = source_file(context.sources, declaration.module_index)
        let declared_syntax = read declared.syntax
        let function = node(declared_syntax, header.declaration)
        if !function.kind.is(NodeKind.Function) { return none }
        for part in function.children.begin..function.children.end {
            let piece = node(declared_syntax, declared_syntax.children[part as usize])
            if piece.kind.is(NodeKind.GenericParameters) { return present(true) }
            if piece.kind.is(NodeKind.Parameters) { break }
        }
        return present(false)
    }
    let members = context.declarations[origin.module_index].products[origin.index].members
    if !members.kind.is(NodeKind.Members) { return none }
    let source = source_file(context.sources, origin.module_index)
    let syntax = read source.syntax
    let text = source.bytes.as_slice()
    for position in members.children.begin..members.children.end {
        let member = node(syntax, syntax.children[position as usize])
        if !member.kind.is(NodeKind.Function) { continue }
        var matched = false
        var generic = false
        for part in member.children.begin..member.children.end {
            let piece = node(syntax, syntax.children[part as usize])
            if !matched && piece.kind.is(NodeKind.Name) {
                if read text[piece.span.begin as usize..piece.span.end as usize] != wanted { break }
                matched = true
            } else if matched && piece.kind.is(NodeKind.GenericParameters) { generic = true }
        }
        if matched { return present(generic) }
    }
    none
}

fn generic_application_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId, item: SyntaxNode,
    callee: SyntaxNode, path: SyntaxNode, arguments: SyntaxNode, reachable: bool, 
    capturing: bool, projecting: bool, expected_value: ValueType?): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let definition_scope = macro_reference_scope(context.source, path.span.begin)
    let va_scope = if let present(d) = definition_scope { d } else { context.owner.module_index }
    let va_target_opt: ProductId? = if path.kind.is(NodeKind.Name),
        let success(sp) = take capture name(bytes, parsed, path),
        let success(present(NominalType.Product(t))) = capture visible_nominal(context, va_scope, sp, path.span) {
        present(t)
    } else if path.kind.is(NodeKind.Field),
        let success(m_idx) = capture module_target(context, body, node(parsed, child(parsed, path, 0u32)), path.span),
        let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, path, 1u32))),
        let success(present(NominalType.Product(t))) = capture visible_nominal(context, m_idx, sp, path.span) {
        present(t)
    } else { none }
    if let present(va_target) = va_target_opt {
        let va_prod = read context.declarations[va_target.module_index].products[va_target.index]
        if va_prod.name.as_slice() == b"VaList",
            let present(core_idx) = context.libraries.get(b"core".to_vec()),
            let present(ffi_link) = declared_module(context.sources, *core_idx, b"ffi".to_vec()),
            va_target.module_index == ffi_link.index {
            throw CheckError(CheckPhase.Type, item.span, "VaList construction requires a compiler-owned variadic frame")
        }
    }
    if !body.required_constant && try intrinsic_path(context, body, path, b"caller_location", definition_scope) {
        if body.default_argument { throw unsupported(callee.span) }
        let scope = if let present(definition) = definition_scope { definition } else { context.owner.module_index }
        let target = try caller_location(context, callee, arguments, scope)
        let result = present(ValueType.Product(target))
        body.record(id, Fact(result, present(Binding.CallerLocation(target)), none))
        return result
    }
    if try intrinsic_path(context, body, path, b"variant_ordinal", definition_scope) {
        // The enum tag of a value widened to `usize`; 0 for a type that is not an enum.
        if arguments.children.end - arguments.children.begin != 1u32 {
            throw CheckError(CheckPhase.Type, arguments.span, "primitive operation requires exactly one operand")
        }
        let argument = child(parsed, arguments, 0u32)
        let value = try expression(context, mut body, argument, reachable, false, false, none, false, false, true)
        if value.is_none() { return none }
        let result = present(ValueType.Concrete(Scalar.Usize))
        body.record(id, Fact(result, present(Binding.Ext(90u8, 0u8, argument, NodeId(0u32), NodeId(0u32))), none))
        return result
    }
    if let present((root, identity)) = take try type_query(context, path), unshadowed_core(context, body, root, definition_scope) {
        let ty = try type_query_annotation(parsed, callee, arguments)
        let (value, binding) = if identity {
            (ValueType.Concrete(Scalar.U64), Binding.TypeIdentity(try checked_type_identity(context, ty)))
        } else {
            if body.required_constant { throw unsupported(callee.span) }
            let target = try named_type_identity(context, ty)
            if let present(product) = context.types.store.product_of(DataType.Store(target.id())) {
                let header = read context.declarations[product.module_index].products[product.index]
                if header.application.is_present() || (header.members.kind.is(NodeKind.TypeTuple) &&
                    !context.layouts[product.module_index][product.index].value_eligible) { throw unsupported(ty.span) }
            } else if let present(Pointee.Product(product)) = context.types.store.identity_slice_element(target) {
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
    // Type arguments on a static method that declares no generic parameters of its own: the
    // owner's parameters are not the method's (the seed's explicit argument count check).
    if path.kind.is(NodeKind.Field) && node(parsed, child(parsed, path, 0u32)).kind.is(NodeKind.Name) {
        var type_arguments = 0u32
        for position in types.children.begin..types.children.end {
            if !node(parsed, parsed.children[position as usize]).kind.is(NodeKind.TypeRegionArgument) { type_arguments += 1u32 }
        }
        let base = node(parsed, child(parsed, path, 0u32))
        if type_arguments != 0u32, let success(owner_name) = take capture name(bytes, parsed, base),
            context.resolve(body, owner_name).is_none(),
            let success(present(NominalType.Product(origin))) = take capture visible_nominal(context, ref_scope, owner_name, path.span),
            let success(method_name) = take capture name(bytes, parsed, node(parsed, child(parsed, path, 1u32))),
            let present(false) = declared_method_generics(context, origin, method_name.as_slice()) {
            throw CheckError(CheckPhase.Type, item.span, "excess explicit generic arguments")
        }
    }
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
            !context.declarations[origin.module_index].products[origin.index].parameters.is_empty() ||
                !context.declarations[origin.module_index].products[origin.index].regions.is_empty() {
            present(origin)
        } else { none }
    }
    if let present(origin) = generic_product_origin,
        context.declarations[origin.module_index].products[origin.index].parameters.is_empty(),
        context.declarations[origin.module_index].constructors.get(origin.index).is_none(),
        context.layouts[origin.module_index][origin.index].region_field.is_present() {
        // `P<region s>(..)` over a product generic only over regions: the generated constructor
        // tracks the backing of its regional fields exactly as the unapplied `P(..)` does.
        let checked = match try resolve_direct_target(context, mut body, item, id, path, arguments,
            reachable, expected_value, capturing, projecting) {
            DirectCallTarget.Resolved(_) => { throw unsupported(callee.span) },
            DirectCallTarget.Checked(result) => result
        }
        return checked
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
        let product = if context.declarations[origin.module_index].products[origin.index].parameters.is_empty() {
            origin
        } else if let present(ep) = expected_matching { ep } else {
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
                let bname = context.declarations[origin.module_index].products[origin.index].name.as_slice()
                body.detail = alloc.string.from_text("no constructor of '")
                body.detail.push_str(alloc.string.String.from_utf8_lossy(bname).as_text())
                body.detail.push_str("' accepts this argument shape")
                throw CheckError(CheckPhase.Type, item.span, "no constructor accepts this argument shape")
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
        if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
            context.libraries, product, b"".to_vec(), true) {
            body.product_demand = present(ProductDemand.GenericConstructor(product, callee.span))
            throw unsupported(callee.span)
        }
        let state = read context.layouts[product.module_index][product.index]
        let supplied = (arguments.children.end - arguments.children.begin) as usize
        let header = read context.declarations[product.module_index].products[product.index]
        let union_type = node(source_file(context.sources, product.module_index).syntax, header.declaration).kind.is(NodeKind.Union)
        if union_type && supplied != 1usize {
            throw CheckError(CheckPhase.Type, item.span, "union constructor requires exactly one named field")
        }
        if !union_type && supplied != state.fields.len() {
            throw CheckError(CheckPhase.Type, item.span, "product constructor argument count does not match its fields")
        }
        var completes = true
        for pos in 0usize..supplied {
            let raw = child(parsed, arguments, pos as u32)
            var field = pos
            var arg = raw
            if node(parsed, raw).kind.is(NodeKind.NamedArgument) && node(parsed, raw).children.end - node(parsed, raw).children.begin == 2u32 {
                let spelling = try name(bytes, parsed, node(parsed, child(parsed, node(parsed, raw), 0u32)))
                field = state.fields.len()
                for candidate in 0usize..state.fields.len() {
                    if state.fields[candidate].name.as_slice() == spelling.as_slice() { field = candidate; break }
                }
                if field == state.fields.len() { throw CheckError(CheckPhase.Name, node(parsed, raw).span, "unknown field") }
                arg = child(parsed, node(parsed, raw), 1u32)
            } else if union_type {
                throw CheckError(CheckPhase.Type, node(parsed, raw).span, "union constructor requires exactly one named field")
            }
            let expected = try value_field_type(context.types.store, state.fields[field].field_type, node(parsed, arg).span)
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
            arguments, reachable, capturing, projecting, expected_value)
        body.record(id, Fact(value, none, none))
        return value
    }
    let value = try specialize_call(context, mut body, NodeId(id.index), path, types, arguments, reachable, capturing, projecting, expected_value)
    body.record(id, Fact(value, none, none))
    return value
}

// Selects the witness of a qualified interface call whose interface arguments name
// the specialized function's own type parameters, which the plain annotation cannot resolve.
fn specialized_interface_witness<region r>(read context: Context<region r>, read body: Body, scope: usize,
    annotation: SyntaxNode, target: interfaces.Target, read method: List<u8>, span: Span): FunctionId? throws CheckError {
    if body.required_constant || context.type_arguments.is_empty() || !annotation.kind.is(NodeKind.TypeApply) { return none }
    if context.owner.index >= context.declarations[scope].parameter_owners.len() { return none }
    let origin = context.declarations[scope].parameter_owners[context.owner.index]
    if origin >= context.declarations[scope].function_headers.len() { return none }
    let present(gen_sig) = context.declarations[scope].function_headers[origin].generics.as_view() else { return none }
    let source = source_file(context.sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let head = node(parsed, child(parsed, annotation, 0u32))
    if !head.kind.is(NodeKind.TypeName) { return none }
    let present(NominalType.Interface(contract)) = try super.super.types.nominal_types.annotation_nominal(
        context.sources, context.declarations, context.mounts, context.libraries, scope, head) else { return none }
    var supplied = List<Pointee>()
    var substituted = false
    let interface_arguments = node(parsed, child(parsed, annotation, 1u32))
    for offset in interface_arguments.children.begin..interface_arguments.children.end {
        let raw = node(parsed, parsed.children[offset as usize])
        if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
        if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 { continue }
        let argument = try generic_type_argument(parsed, parsed.children[offset as usize])
        var slot: usize? = none
        if argument.kind.is(NodeKind.TypeName) {
            let spelling = read bytes[argument.span.begin as usize..argument.span.end as usize]
            for ni in 0usize..gen_sig.names.len() {
                if gen_sig.names[ni].as_slice() == spelling { slot = present(ni); break }
            }
        }
        if let present(index) = slot {
            if index >= context.type_arguments.len() { return none }
            let present(pointee) = generic_arg_pointee(context.types.store, context.type_arguments[index]) else { return none }
            supplied.push(pointee)
            substituted = true
        } else {
            let success(pointee) = capture product_pointee(context.sources, context.declarations, context.mounts,
                context.libraries, scope, none, argument) else { return none }
            supplied.push(pointee)
        }
    }
    if !substituted { return none }
    if let success(fn_id) = capture context.declarations[contract.module_index].interfaces.select(
        contract.index, target, take supplied, method, span) {
        return present(fn_id)
    }
    none
}

fn stable_read_result<region r>(read context: Context<region r>, read body: Body, id: NodeId): SliceBacking? {
    let parsed = read context.source.syntax
    // A field projected from a borrowed call result lives in the same backing place.
    var cursor = ungroup(parsed, id)
    while node(parsed, cursor).kind.is(NodeKind.Field) {
        cursor = ungroup(parsed, child(parsed, node(parsed, cursor), 0u32))
    }
    let id = cursor
    let item = node(parsed, id)
    if !item.kind.is(NodeKind.Call) { return none }
    let present(fact) = checked_fact(body, id) else { return none }
    let present(Binding.Function(target)) = fact.binding else { return none }
    let signature = read context.declarations[target.module_index].functions[target.index]
    if !context.types.store.is_receiver_borrow(signature.result) { return none }
    let callee = node(parsed, child(parsed, item, 0u32))
    let arguments = node(parsed, child(parsed, item, 1u32))
    let count = (arguments.children.end - arguments.children.begin) as usize
    let method = callee.kind.is(NodeKind.Field) && signature.parameters.len() == count + 1usize
    let result_source = if signature.result_source.is_present() { signature.result_source }
        else { context.types.store.region_parameter_of(signature.result) }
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
                if context.owner.index >= context.declarations[context.owner.module_index].functions.len() { return none }
                let parameter = context.declarations[context.owner.module_index].functions[context.owner.index].parameters[index]
                present(if context.types.store.is_receiver_borrow(parameter) { SliceBacking.Parameter(index) } else { SliceBacking.Anonymous })
            },
            super.super.MutArgument.Temporary(_) => none,
            _ => present(SliceBacking.Anonymous)
        }
    } else { none }
}

// A `mut` receiver that is the caller's own receiver-place parameter forwards
// that parameter's region; any other receiver gives an anonymous backing.
fn mut_receiver_backing<region r>(read context: Context<region r>, read body: Body, id: NodeId): SliceBacking {
    if let present(source) = body.mutable_arguments.get(id.index),
        let super.super.MutArgument.Parameter(index) = *source,
        context.owner.index < context.declarations[context.owner.module_index].functions.len() {
        let parameters = read context.declarations[context.owner.module_index].functions[context.owner.index].parameters
        if index < parameters.len() && (context.types.store.mut_product_place(parameters[index]).is_present() ||
            context.types.store.is_receiver_borrow(parameters[index])) {
            return SliceBacking.Parameter(index)
        }
    }
    SliceBacking.Anonymous
}

fn read_argument_backing<region r>(read context: Context<region r>, read body: Body, id: NodeId, span: Span): SliceBacking throws CheckError {
    if let present(source) = body.mutable_arguments.get(id.index) {
        match *source {
            super.super.MutArgument.Parameter(index) => {
                if context.owner.index < context.declarations[context.owner.module_index].functions.len() &&
                    context.types.store.is_receiver_borrow(context.declarations[context.owner.module_index].functions[context.owner.index].parameters[index]) {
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

fn value_region_parameter(value: ValueType): usize? {
    let backing: SliceBacking? = match value {
        ValueType.RegionProduct(_, b) | ValueType.ExclusiveByteDescriptor(_, b) | ValueType.MutableBytes(b) => present(b),
        ValueType.Text(SliceBacking.Parameter(idx)) => present(SliceBacking.Parameter(idx)),
        _ => if let present((_, b)) = value.slice() { present(b) } else { none }
    }
    if let present(SliceBacking.Parameter(idx)) = backing { present(idx) } else { none }
}

fn value_with_backing(value: ValueType, backing: SliceBacking): ValueType? {
    if let ValueType.RegionProduct(id, _) = value { return present(ValueType.RegionProduct(id, backing)) }
    if let ValueType.ExclusiveByteDescriptor(id, _) = value { return present(ValueType.ExclusiveByteDescriptor(id, backing)) }
    if let ValueType.MutableBytes(_) = value { return present(ValueType.MutableBytes(backing)) }
    if let present((element, _)) = value.slice() { return present(ValueType.TrackedSlice(element, backing)) }
    if let ValueType.Text(SliceBacking.Parameter(_)) = value {
        return if let SliceBacking.Temporary(_) = backing { none } else { present(ValueType.Text(backing)) }
    }
    none
}

fn names_place(read parsed: Parsed, id: NodeId): bool {
    var cursor = ungroup(parsed, id)
    if node(parsed, cursor).kind.is(NodeKind.Unary) {
        cursor = ungroup(parsed, child(parsed, node(parsed, cursor), 0u32))
    }
    node(parsed, cursor).kind.is(NodeKind.Name) || node(parsed, cursor).kind.is(NodeKind.Field)
}

// Whether a parameter of a function (in this module or an imported module) is declared with a mode.
internal fn declared_mode<region r>(read context: Context<region r>, target: FunctionId, slot: usize,
    read wanted: [u8]): bool? {
    if target.module_index >= context.sources.len() || target.module_index >= context.declarations.len() { return none }
    let target_source = source_file(context.sources, target.module_index)
    let parsed = read target_source.syntax
    let bytes = target_source.bytes.as_slice()
    let scope = read context.declarations[target.module_index]
    if target.index >= scope.functions.len() { return none }
    let signature = read scope.functions[target.index]
    if (signature.declaration.index as usize) >= parsed.nodes.len() { return none }
    let function = node(parsed, signature.declaration)
    for pos in function.children.begin..function.children.end {
        let list = node(parsed, parsed.children[pos as usize])
        if !list.kind.is(NodeKind.Parameters) { continue }
        var formal_len = 0usize
        for at in list.children.begin..list.children.end {
            if node(parsed, parsed.children[at as usize]).kind.is(NodeKind.Parameter) {
                formal_len = formal_len + 1usize
            }
        }
        if signature.parameters.len() < formal_len || signature.parameters.len() > formal_len + 1usize { return none }
        let receiver_offset = signature.parameters.len() - formal_len
        if slot < receiver_offset {
            var is_mut = false
            var is_take = false
            for mpos in function.children.begin..function.children.end {
                let child_node = node(parsed, parsed.children[mpos as usize])
                if !child_node.kind.is(NodeKind.Modifier) { continue }
                let mword = read bytes[child_node.span.begin as usize..child_node.span.end as usize]
                if mword == b"take" { is_take = true }
                else if mword == b"mut" { is_mut = true }
            }
            if is_take { return present(read b"take"[..] == wanted) }
            if is_mut { return present(read b"mut"[..] == wanted) }
            return present(read b"read"[..] == wanted)
        }
        let target_formal = slot - receiver_offset
        if target_formal >= formal_len { return none }
        var seen = 0usize
        for at in list.children.begin..list.children.end {
            let parameter = node(parsed, parsed.children[at as usize])
            if !parameter.kind.is(NodeKind.Parameter) { continue }
            if seen != target_formal {
                seen = seen + 1usize
                continue
            }
            let explicit_receiver = parameter.children.end > parameter.children.begin && {
                let first_child = node(parsed, child(parsed, parameter, 0u32))
                first_child.kind.is(NodeKind.Modifier) &&
                    read bytes[first_child.span.begin as usize..first_child.span.end as usize] == b"receiver"
            }
            let present(operation) = parameter.operation else {
                return present(if explicit_receiver { read b"take"[..] == wanted } else { false })
            }
            let word = parsed.tokens[operation as usize].span
            return present(read bytes[word.begin as usize..word.end as usize] == wanted)
        }
        return none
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
        if declared_mode(context, target, input.0 + 0usize, b"take") != present(true) { continue }
        let actual = ungroup(parsed, input.1)
        if !node(parsed, actual).kind.is(NodeKind.Name) { continue }
        let present(fact) = checked_fact(body, actual) else { continue }
        let present(Binding.Local(slot)) = fact.binding else { continue }
        if let present(ValueType.ReadProduct(product)) = fact.scalar,
            !context.declarations[product.module_index].products[product.index].copyable,
            let present(binding) = super.patterns.enclosing_arm_binding(context, actual) {
            let bytes = context.source.bytes.as_slice()
            throw super.patterns.borrowed_payload_move(mut body, binding, read bytes[binding.span.begin as usize..binding.span.end as usize])
        }
        let present(ValueType.Concrete(_) | ValueType.Integer(_)) = fact.scalar else { continue }
        body.record(actual, Fact(fact.scalar, present(Binding.TakeLocal(slot)), none))
        let _ = body.taken_places.insert((false, slot))
    }
}


fn is_aggregate(read store: nylon_types.TypeStore, value: DataType): bool {
    store.product_of(value).is_present() || store.region_product_of(value).is_present() ||
        store.product_place(value).is_present() || store.erased_of(value).is_present()
}

fn check_direct_arguments<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    target: FunctionId, arguments: SyntaxNode, first: usize, value_receiver: bool, reachable: bool,
    capturing: bool, scoped_argument: bool, span: Span, callee_span: Span): (ValueType?, Binding) throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    for position in arguments.children.begin..arguments.children.end {
        let argument = parsed.children[position as usize]
        let slot = first + (position - arguments.children.begin) as usize
        if declared_mode(context, target, slot, b"read") == present(true) ||
            declared_mode(context, target, slot, b"mut") == present(true) {
            try super.places.require_aligned_view(context, body, argument)
        }
    }
    let signature = read context.declarations[target.module_index].functions[target.index]
    let mutable_result = if signature.result_source.is_present(), let present(_) = context.types.store.mut_product_place(signature.result) {
        if let present(initializer) = body.receiver_loan_initializer, initializer.index == id.index {
            true
        } else {
            throw unsupported(span)
        }
    } else { false }
    var result_value = ValueType.from_result(context.types.store, signature.result)
    if first == 1usize, value_region_parameter(result_value) == present(0usize) {
        let callee = node(parsed, child(parsed, node(parsed, id), 0u32))
        let base = child(parsed, callee, 0u32)
        let parameter = signature.parameters[0usize]
        let backing = if context.types.store.is_receiver_borrow(parameter) {
            try read_argument_backing(context, body, base, span)
        } else if context.types.store.mut_product_place(parameter).is_present() {
            mut_receiver_backing(context, body, base)
        } else {
            let present(fact) = checked_fact(body, base) else { throw unsupported(span) }
            let present(actual) = fact.scalar else { throw unsupported(span) }
            let present(backing) = call_backing_for_value(context.types.store, parameter, actual) else {
                throw CheckError(CheckPhase.Type, span, "receiver does not match the region parameter type")
            }
            backing
        }
        let present(resolved) = value_with_backing(result_value, backing) else { throw unsupported(span) }
        result_value = resolved
    } else if first == 1usize, signature.result_source.is_none() || signature.result_source == present(0usize),
        !signature.parameters.is_empty(),
        context.types.store.is_receiver_borrow(signature.parameters[0usize]),
        let present((_, SliceBacking.Anonymous)) = result_value.slice(),
        !body.required_constant && context.owner.index < context.declarations[context.owner.module_index].functions.len() {
        // A slice viewed from a read receiver lives in the storage of the
        // borrowed parameter that the receiver place is rooted at.
        let callee = node(parsed, child(parsed, node(parsed, id), 0u32))
        let base = ungroup(parsed, child(parsed, callee, 0u32))
        if let present(place) = try checked_place(context, mut body, base),
            place.path.root.parameter && !place.borrowed_field,
            context.types.store.is_receiver_borrow(context.declarations[context.owner.module_index].functions[context.owner.index].parameters[place.path.root.index]),
            let present(resolved) = value_with_backing(result_value, SliceBacking.Parameter(place.path.root.index)) {
            result_value = resolved
        }
    }
    if body.default_argument && (signature.error.is_present() || signature.track_caller) {
        throw unsupported(callee_span)
    }
    let variadic = if let present(symbol) = signature.c_symbol.as_view() { symbol.variadic } else { false }
    try require_call_safety(signature.unsafe_call || variadic, body.unsafe_context, span)
    let callee_source = source_file(context.sources, target.module_index)
    let callee_features = super.super.declaration.source_items.function_target_features(
        callee_source.bytes.as_slice(), callee_source.syntax, node(callee_source.syntax, signature.declaration))
    if !callee_features.is_empty() && !body.required_constant &&
        context.owner.index < context.declarations[context.owner.module_index].functions.len() {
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
    let coroutine_poll = first == 1usize && arg_count == 1usize && signature.parameters.len() == 1usize &&
        context.declarations[target.module_index].async_functions.contains_key(target.index)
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
            let arg_span = node(parsed, child(parsed, node(parsed, argument), 1u32)).span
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
            if !variadic && !coroutine_poll && slot >= signature.parameters.len() {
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
        else { context.types.store.region_parameter_of(signature.result) }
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
    for index in first..supplied {
        let argument = child(parsed, arguments, (index - first) as u32)
        let span = node(parsed, argument).span
        let param_index = resolved_slots[index - first]
        if param_index >= signature.parameters.len() {
            if node(parsed, argument).kind.is(NodeKind.NamedArgument) {
                throw CheckError(CheckPhase.Type, span, "unknown or excess argument")
            }
            let arg_expr = if coroutine_poll && node(parsed, argument).kind.is(NodeKind.Modifier) {
                child(parsed, node(parsed, argument), 0u32)
            } else { argument }
            let actual = try expression(context, mut body, arg_expr, reachable && completes)
            if let present(value) = actual {
                if !coroutine_poll { body.c_varargs.push((span, value)) }
            } else { completes = false }
            continue
        }
        let parameter = signature.parameters[param_index]
        if let present((SliceElement.Product(product), origin)) = context.types.store.slice_of(parameter),
            let present(literal) = try readonly_array(context.source, argument) {
            if signature.error.is_present() || signature.result.is_scalar(Scalar.Never) ||
                signature.c_symbol.is_present() || supplied != signature.parameters.len() {
                throw unsupported(span)
            }
            let scoped = if let SliceBacking.Parameter(source) = origin {
                if !scoped_argument || context.types.store.region_parameter_of(signature.result) != present(source) {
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
                let ValueType.RegionProduct(descriptor, _) = result_value else { throw unsupported(span) }
                result_value = ValueType.RegionProduct(descriptor, backing)
                ValueType.TrackedSlice(SliceElement.Product(product), backing)
            } else { ValueType.TrackedSlice(SliceElement.Product(product), SliceBacking.Anonymous) }
            let result = if evaluated { present(tracked) } else { none }
            let binding = if scoped { Binding.ScopedArray(literal) } else { Binding.ArrayArgument(literal) }
            body.record(argument, Fact(result, present(binding), none))
            completes = completes && evaluated
            continue
        }
        if let present(source) = context.types.store.region_parameter_of(parameter) {
            let consumes_descriptor = if let present((_, SliceBacking.Parameter(_))) = context.types.store.region_product_of(parameter) { true } else { false }
            let param_wants_mut_bytes = context.types.store.mutable_bytes_of(parameter).is_present()
            let param_wants_read_bytes = if let present((SliceElement.Byte, _)) = context.types.store.tracked_slice_of(parameter) { true } else { false }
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
                let param_byte_view = context.types.store.is_byte_view_data(parameter)
                let value = try expression(context, mut body, operand, reachable && completes, param_byte_view,
                    false, present(ValueType.from_data(context.types.store, parameter)), false, false, false, consumes_descriptor,
                    if param_byte_view { ArrayOperand.ReadArgument } else { ArrayOperand.None })
                record_read_wrappers(mut body, parsed, argument, operand, value)
                value
            }
            if let present(value) = actual {
                var resolved_backing = call_backing_for_value(context.types.store, parameter, value)
                if resolved_backing.is_none() && (param_wants_read_bytes || param_wants_mut_bytes) {
                    let is_u8_array = match value {
                        ValueType.Array(a) => a.element.is(Scalar.U8),
                        ValueType.Store(tid) => {
                            if let present((etid, _)) = context.types.store.array_parts(store_unwrap_view(context, tid).0) {
                                if let present(Scalar.U8) = store_scalar(etid) { true } else { false }
                            } else { false }
                        },
                        _ => false
                    }
                    if is_u8_array {
                        var base_expr = ungroup(parsed, argument)
                        let outer_arg = node(parsed, base_expr)
                        if outer_arg.kind.is(NodeKind.Unary),
                            let success(op) = capture operator_span(parsed, outer_arg) {
                            let op_bytes = read bytes[op.begin as usize..op.end as usize]
                            if op_bytes == b"read" || op_bytes == b"mut" {
                                base_expr = ungroup(parsed, child(parsed, outer_arg, 0u32))
                            }
                        }
                        if let present(place) = try checked_place(context, mut body, base_expr) {
                            if param_wants_mut_bytes && (!place.target.writable || place.read_only) {
                                throw CheckError(CheckPhase.Ownership, span, "mut view requires a mutable place")
                            }
                            let mode = if param_wants_mut_bytes { LoanMode.Exclusive } else { LoanMode.Shared }
                            try loan_place(mut body, place, argument, base_expr, span, reachable && completes, mode)
                            let view = if param_wants_mut_bytes {
                                ValueType.MutableBytes(SliceBacking.Anonymous)
                            } else {
                                ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)
                            }
                            body.record(argument, Fact(present(view), present(Binding.ByteArrayArgument(param_wants_mut_bytes, none)), none))
                            resolved_backing = present(SliceBacking.Anonymous)
                        }
                    }
                }
                let present(backing) = resolved_backing else {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the region parameter type")
                }
                if let SliceBacking.Temporary(_) = backing, supplied != signature.parameters.len() {
                    throw unsupported(span)
                }
                if value_region_parameter(result_value) == present(source) {
                    if let SliceBacking.Temporary(_) = backing, !scoped_argument {
                        throw CheckError(CheckPhase.Region, span, "array-backed result escapes the consuming call")
                    }
                    let present(resolved) = value_with_backing(result_value, backing) else { throw unsupported(span) }
                    result_value = resolved
                }
            }
            completes = completes && actual.is_present()
            continue
        }
        let scoped_bytes = supplied == signature.parameters.len() &&
            !context.types.store.is_receiver_borrow(signature.result) && context.types.store.region_backing_of(signature.result).is_none()
        // A `take` parameter consumes its argument even for Copy elements indexed out of a viewed place.
        if declared_mode(context, target, param_index + 0usize, b"take") == present(true) {
            var arg_inner = ungroup(parsed, argument)
            let arg_outer = node(parsed, arg_inner)
            if arg_outer.kind.is(NodeKind.Unary),
                let success(op) = capture operator_span(parsed, arg_outer),
                read bytes[op.begin as usize..op.end as usize] == b"take" {
                arg_inner = ungroup(parsed, child(parsed, arg_outer, 0u32))
            }
            let arg_node = node(parsed, arg_inner)
            if arg_node.kind.is(NodeKind.Index) && !node(parsed, child(parsed, arg_node, 1u32)).kind.is(NodeKind.Range) {
                let idx_base = ungroup(parsed, child(parsed, arg_node, 0u32))
                if let present(place) = try checked_place(context, mut body, idx_base) {
                    let viewed_base = (try place_is_borrowed(context, body, idx_base, place)) ||
                        (try safe_view_operand(context, body, idx_base)) ||
                        match place.target.scalar {
                        present(ValueType.TrackedSlice(_, _) | ValueType.MutableBytes(_) | ValueType.ReadProduct(_) | ValueType.ReadByteProduct(_) | ValueType.ByteSlicePointer(_)) => true,
                        present(ValueType.Store(tid)) => context.types.store.is_view(tid) || context.types.store.is_slice(tid),
                        _ => false
                    }
                    if viewed_base {
                        let copy_elem = !value_is_owned(context, present(ValueType.from_data(context.types.store, parameter)))
                        throw CheckError(CheckPhase.Ownership, arg_node.span,
                            if copy_elem {
                                "cannot move out of a viewed place; a `take` argument consumes its value, so copy it into a binding first"
                            } else {
                                "cannot move out of a viewed place"
                            })
                    }
                }
            }
        }
        // Only `take` consumes; other arguments borrow a value that needs no drop.
        let borrowed = if let present(product) = context.types.store.product_of(parameter) {
            declared_mode(context, target, param_index + 0usize, b"take") == present(false) &&
                context.declarations[product.module_index].products[product.index].destructor_function.is_none()
        } else { false }
        completes = (try call_argument(context, mut body, argument, reachable && completes, parameter, scoped_bytes, borrowed)) && completes
        // `mut xs: [T]` shares the tracked slice type of `read xs: [T]`: only a mutable slice is passed to it.
        if context.types.store.tracked_slice_of(parameter).is_present() &&
            declared_mode(context, target, param_index + 0usize, b"mut") == present(true) {
            let slice_operand = ungroup(parsed, argument)
            if let present(fact) = checked_fact(body, slice_operand),
                let present(ValueType.TrackedSlice(element, backing)) = fact.scalar,
                !super.store_support.is_mutable_slice_value(context, body, slice_operand, ValueType.TrackedSlice(element, backing)) {
                // `mut xs` passes the slice that `xs` names.
                var inner_mutable = false
                let outer_slice = node(parsed, slice_operand)
                if outer_slice.kind.is(NodeKind.Unary),
                    let success(op) = capture operator_span(parsed, outer_slice),
                    read bytes[op.begin as usize..op.end as usize] == b"mut" {
                    let inner_slice = ungroup(parsed, child(parsed, outer_slice, 0u32))
                    inner_mutable = super.store_support.is_mutable_slice_value(context, body, inner_slice, ValueType.TrackedSlice(element, backing))
                }
                if !inner_mutable {
                    throw CheckError(CheckPhase.Ownership, span, "a mut slice parameter requires a mutable slice")
                }
            }
        }
        if context.types.store.is_receiver_borrow(parameter) && value_region_parameter(result_value) == present(param_index) {
            let backing = try read_argument_backing(context, body, argument, span)
            let present(resolved) = value_with_backing(result_value, backing) else { throw unsupported(span) }
            result_value = resolved
        }
    }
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
        if reachable { try move_taken_copies(context, mut body, target, inputs) }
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
            let ok = if let present(p) = context.types.store.effect_payload(signature.result) { p }
                else if let present((rp, _)) = context.types.store.region_product_of(signature.result) {
                    EffectPayload.Value(nylon_types.CopyPayload.Product(rp))
                }
                else if signature.result.is_scalar(Scalar.Never) { EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.Never)) }
                else { throw unsupported(span) }
            let err = if let present(p) = context.types.store.effect_payload(error) { p }
                else if error.is_scalar(Scalar.Never) { EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.Unit)) }
                else if let present((ep, _)) = context.types.store.region_product_of(error) {
                    EffectPayload.Value(nylon_types.CopyPayload.Product(ep))
                }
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
        let target_scope = read context.declarations[target.module_index]
        let hdr_idx_opt: usize? = {
            let guess = target_scope.parameter_owners[target.index]
            if guess < target_scope.definition_ids.len(), target_scope.definition_ids[guess] == present(target.index) {
                present(guess)
            } else {
                var found_hi: usize? = none
                for hi in 0usize..target_scope.definition_ids.len() {
                    if target_scope.definition_ids[hi] == present(target.index) { found_hi = present(hi); break }
                }
                found_hi
            }
        }
        let is_ctor = if let present(hdr_idx) = hdr_idx_opt {
            hdr_idx < target_scope.function_headers.len() && target_scope.function_headers[hdr_idx].constructor.is_present()
        } else { false }
        var res_val = if is_ctor, let present(p) = context.types.store.mut_product_place(signature.result) {
            ValueType.Product(p)
        } else { result_value }
        if let ValueType.Store(rtid) = res_val,
            let present(pt) = context.types.store.thin_pointer_parts(rtid),
            let Pointee.Scalar(Scalar.U8 | Scalar.Usize) = pt.pointee {
            if let present(hdr_idx) = hdr_idx_opt, hdr_idx < target_scope.function_headers.len() {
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
                        res_val = ValueType.DoublePointer(pt.access, nylon_types.ThinPointer(inner_acc, inner_pt))
                    } else if inner_ann.kind.is(NodeKind.TypeName),
                        let present(subs) = target_scope.member_substitutions.get(target.index) {
                        let sp = read target_bytes[inner_ann.span.begin as usize..inner_ann.span.end as usize]
                        if let present(found_sub) = subs.get(sp.to_vec()),
                            let present(sub_pt) = context.types.store.thin_pointer_parts(found_sub.id()) {
                            res_val = ValueType.DoublePointer(pt.access, sub_pt)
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
            return finish_expression(mut body, id, present(ValueType.from_result(context.types.store, signature.result)), present(Binding.Function(target)), false)
        }
        let (result, call) = try check_direct_arguments(context, mut body, id, target, arguments, 0usize, false,
            reachable, false, false, item.span, keywords.span)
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
    let value = try infer_generic_call(context, mut body, id, declaration, signature, arguments, reachable,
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

fn call_backing_for_value(read store: nylon_types.TypeStore, formal: DataType, actual: ValueType): SliceBacking? {
    if let present((id, _)) = store.product_place(formal) {
        match actual {
            ValueType.Product(found) | ValueType.ReadProduct(found) | ValueType.ReadByteProduct(found) | ValueType.MutReceiverResult(found) => {
                if id.is(found) { return present(SliceBacking.Anonymous) }
            },
            ValueType.RegionProduct(found, backing) => {
                if id.is(found) { return present(backing) }
            },
            ValueType.Store(tid) => {
                if let present(found) = store.product_of(DataType.Store(tid)), id.is(found) {
                    return present(SliceBacking.Anonymous)
                }
                if let present((found, backing)) = store.region_product_of(DataType.Store(tid)), id.is(found) {
                    return present(backing)
                }
            },
            _ => {}
        }
    }
    if let present(SliceBacking.Parameter(_)) = store.text_backing_of(formal) {
        if let ValueType.Store(tid) = actual { return store.text_backing_of(DataType.Store(tid)) }
        return actual.text_backing()
    }
    if let present((id, _)) = store.region_product_of(formal) {
        if let ValueType.RegionProduct(found, backing) = actual {
            return if id.is(found) { present(backing) } else { none }
        }
        if let ValueType.Store(tid) = actual, let present((found, backing)) = store.region_product_of(DataType.Store(tid)) {
            return if id.is(found) { present(backing) } else { none }
        }
        return none
    }
    if let present((id, _)) = store.exclusive_byte_descriptor_of(formal) {
        if let ValueType.ExclusiveByteDescriptor(found, backing) = actual {
            return if id.is(found) { present(backing) } else { none }
        }
        if let ValueType.Store(tid) = actual, let present((found, backing)) = store.exclusive_byte_descriptor_of(DataType.Store(tid)) {
            return if id.is(found) { present(backing) } else { none }
        }
        return none
    }
    if store.mutable_bytes_of(formal).is_present() {
        if let ValueType.MutableBytes(backing) = actual { return present(backing) }
        if let ValueType.Store(tid) = actual, let present(backing) = store.mutable_bytes_of(DataType.Store(tid)) {
            return present(backing)
        }
        return none
    }
    if let present((element, _)) = store.tracked_slice_of(formal) {
        if let present((found, backing)) = actual.slice(), element.is(found) {
            return present(backing)
        }
        if let ValueType.Store(tid) = actual, let present((found, backing)) = store.tracked_slice_of(DataType.Store(tid)), element.is(found) {
            return present(backing)
        }
        return none
    }
    // A by-value (`take`) receiver of a regional product: its formal is the plain product, and
    // the result's region comes from the actual value's own backing.
    if let present(id) = store.product_of(formal) {
        match actual {
            ValueType.Product(found) => {
                if id.is(found) { return present(SliceBacking.Anonymous) }
            },
            ValueType.RegionProduct(found, backing) => {
                if id.is(found) { return present(backing) }
            },
            ValueType.Store(tid) => {
                if let present(found) = store.product_of(DataType.Store(tid)), id.is(found) {
                    return present(SliceBacking.Anonymous)
                }
                if let present((found, backing)) = store.region_product_of(DataType.Store(tid)), id.is(found) {
                    return present(backing)
                }
            },
            _ => {}
        }
    }
    none
}

fn static_method_or_infer<region r>(read context: Context<region r>, mut body: Body, callee: SyntaxNode,
    arguments: SyntaxNode, expected_value: ValueType?): FunctionDeclaration? throws CheckError {
    match capture static_method_path(context, mut body, callee, expected_value) {
        success(found) => found,
        failure(err) => {
            if body.product_demand.is_none(), let CheckPhase.Feature = err.phase,
                callee.kind.is(NodeKind.Field), arguments.children.end > arguments.children.begin,
                let present(inferred) = try infer_generic_static_method(context, mut body, callee, arguments) {
                return present(inferred)
            }
            throw err
        }
    }
}

fn infer_generic_static_method<region r>(read context: Context<region r>, mut body: Body, callee: SyntaxNode,
    arguments: SyntaxNode): FunctionDeclaration? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let base = node(parsed, child(parsed, callee, 0u32))
    if try field_value_base(context, body, base) { return none }
    let (owner_scope, owner_node) = if base.kind.is(NodeKind.Field) {
        (try module_target(context, body, node(parsed, child(parsed, base, 0u32)), base.span),
            node(parsed, child(parsed, base, 1u32)))
    } else { (context.owner.module_index, base) }
    let present(origin) = try constructor_target(context, owner_scope, try name(bytes, parsed, owner_node), owner_node.span) else { return none }
    let pdecl = read context.declarations[origin.module_index].products[origin.index]
    if pdecl.parameters.len() != 1usize || pdecl.application.is_present() { return none }
    let member = node(parsed, child(parsed, callee, 1u32))
    let member_sp = try name(bytes, parsed, member)
    let argc = arguments.children.end - arguments.children.begin
    let arg_idx: u32 = if argc == 1u32 { 0u32 }
        else if argc == 2u32 && member_sp.as_slice() == b"with_capacity" { 1u32 }
        else { return none }
    let arg_id = child(parsed, arguments, arg_idx)
    let present(arg_val) = try peek_static_arg_value(context, mut body, arg_id) else { return none }
    // `NonNull.new(pointer)`: the type argument is the pointee of the pointer argument.
    let non_null = context.declarations[origin.module_index].products[origin.index].name.as_slice() == b"NonNull"
    let stored_pointer = if let ValueType.Store(tid) = arg_val { context.types.store.pointer_of(DataType.Store(tid)) } else { none }
    let identity = if let ValueType.DoublePointer(_, thin) = arg_val, non_null {
        let present(pointee) = context.types.store.find_identity_named(thin.pointee) else { return none }
        GenericArgument.Store(pointee.id())
    } else if let present(thin) = stored_pointer, non_null {
        // `NonNull.new(values.as_mut_ptr())`: a raw pointer typed by the store names its pointee the same way.
        let present(pointee) = context.types.store.find_identity_named(thin.pointee) else { return none }
        GenericArgument.Store(pointee.id())
    } else {
        let present(plain) = generic_arg_from_value(context, mut body, arg_val) else { return none }
        plain
    }
    let present(actual) = dependent_product_instance(context.declarations, origin, identity) else {
        body.product_demand = present(ProductDemand.UnaryDefault(origin, identity, callee.span))
        throw unsupported(callee.span)
    }
    if let present(found) = try inherent_method_declaration(context, InherentOwner.Product(actual), member, false) {
        return present(found)
    }
    if has_generic_extension_member(context.types.store, context.sources, context.declarations,
        context.package_mounts, context.libraries, actual, member_sp.as_slice().to_vec(), false) {
        body.product_demand = present(ProductDemand.GenericMethod(actual, take member_sp, callee.span))
        throw unsupported(callee.span)
    }
    none
}

fn peek_static_arg_value<region r>(read context: Context<region r>, mut body: Body, expr_id: NodeId): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    var inner_id = ungroup(parsed, expr_id)
    let outer = node(parsed, inner_id)
    if outer.kind.is(NodeKind.Unary), let success(op) = capture operator_span(parsed, outer) {
        let op_bytes = read bytes[op.begin as usize..op.end as usize]
        if op_bytes == b"take" || op_bytes == b"read" || op_bytes == b"mut" {
            inner_id = ungroup(parsed, child(parsed, outer, 0u32))
        }
    }
    let item = node(parsed, inner_id)
    if item.kind.is(NodeKind.Name), let success(sp) = capture name(bytes, parsed, item) {
        if let present(loc) = context.resolve(body, sp) {
            return loc.scalar
        }
    }
    if item.kind.is(NodeKind.Call) {
        let sub_callee = node(parsed, child(parsed, item, 0u32))
        let sub_args = node(parsed, child(parsed, item, 1u32))
        if sub_callee.kind.is(NodeKind.GenericApply) {
            let sub_base = node(parsed, child(parsed, sub_callee, 0u32))
            let sub_targs = node(parsed, child(parsed, sub_callee, 1u32))
            let (gmod_i, gid_node) = if sub_base.kind.is(NodeKind.Field),
                let success(mi) = capture module_target(context, body, node(parsed, child(parsed, sub_base, 0u32)), sub_base.span) {
                (mi, node(parsed, child(parsed, sub_base, 1u32)))
            } else if sub_base.kind.is(NodeKind.Name) {
                (context.owner.module_index, sub_base)
            } else { return none }
            if let success(sp) = capture name(bytes, parsed, gid_node) {
                if let success(decl) = capture function_target(context, gmod_i, sp.as_slice().to_vec(), gid_node.span) {
                    if let present(sig) = context.declarations[decl.module_index].function_headers[decl.index].generics.as_view() {
                        if let GenericType.DependentProduct(origin, slot) = sig.result {
                            if (slot as u32) < sub_targs.children.end - sub_targs.children.begin {
                                let targ_node = try generic_type_argument(parsed, child(parsed, sub_targs, slot as u32))
                                let identity = try super.super.generics.specialization.generic_call_argument(context, targ_node)
                                if let present(prod) = dependent_product_instance(context.declarations, origin, identity) {
                                    return present(ValueType.Product(prod))
                                }
                                body.product_demand = present(ProductDemand.UnaryDefault(origin, identity, item.span))
                                throw unsupported(item.span)
                            }
                        }
                    }
                }
                if let success(present(origin)) = capture constructor_target(context, gmod_i, sp.as_slice().to_vec(), gid_node.span) {
                    if sub_targs.children.end - sub_targs.children.begin == 1u32 &&
                        !context.declarations[origin.module_index].products[origin.index].parameters.is_empty() {
                        let targ_node = try generic_type_argument(parsed, child(parsed, sub_targs, 0u32))
                        let identity = try super.super.generics.specialization.generic_call_argument(context, targ_node)
                        if let present(prod) = dependent_product_instance(context.declarations, origin, identity) {
                            return present(ValueType.Product(prod))
                        }
                        body.product_demand = present(ProductDemand.UnaryDefault(origin, identity, item.span))
                        throw unsupported(item.span)
                    }
                }
            }
            return none
        }
        // `values.as_mut_ptr()` / `values.as_ptr()` on a local array, slice or list: a raw pointer to its elements.
        if sub_callee.kind.is(NodeKind.Field) && sub_args.children.begin == sub_args.children.end,
            let success(method) = capture name(bytes, parsed, node(parsed, child(parsed, sub_callee, 1u32))),
            method.as_slice() == b"as_mut_ptr" || method.as_slice() == b"as_ptr" {
            let owner_node = node(parsed, ungroup(parsed, child(parsed, sub_callee, 0u32)))
            if owner_node.kind.is(NodeKind.Name), let success(owner_name) = capture name(bytes, parsed, owner_node),
                let present(bound_local) = context.resolve(body, owner_name), let present(owner_value) = bound_local.scalar {
                let element: Pointee? = match owner_value {
                    ValueType.Array(array) => present(Pointee.Scalar(array.element)),
                    ValueType.TrackedSlice(slice_element, _) => slice_element_to_pointee(slice_element),
                    ValueType.Product(p) | ValueType.ReadProduct(p) =>
                        if let present(app) = context.declarations[p.module_index].products[p.index].application.as_view(),
                            !app.arguments.is_empty() { context.types.store.identity_pointee(app.arguments[0usize]) } else { none },
                    _ => none
                }
                if let present(pointee) = element {
                    let access = if method.as_slice() == b"as_mut_ptr" { PointerAccess.Mut } else { PointerAccess.Read }
                    return present(ValueType.DoublePointer(access, nylon_types.ThinPointer(access, pointee)))
                }
            }
        }
        if sub_callee.kind.is(NodeKind.Field) {
            if let success(present(decl)) = capture static_method_or_infer(context, mut body, sub_callee, sub_args, none),
                let present(idx) = context.declarations[decl.module_index].definition_ids[decl.index] {
                return present(ValueType.from_result(context.types.store, context.declarations[decl.module_index].functions[idx].result))
            }
            if body.product_demand.is_present() { throw unsupported(item.span) }
        }
        let (mod_i, id_node) = if sub_callee.kind.is(NodeKind.Field),
            let success(mi) = capture module_target(context, body, node(parsed, child(parsed, sub_callee, 0u32)), sub_callee.span) {
            (mi, node(parsed, child(parsed, sub_callee, 1u32)))
        } else if sub_callee.kind.is(NodeKind.Name) {
            (context.owner.module_index, sub_callee)
        } else { return none }
        if let success(sp) = capture name(bytes, parsed, id_node) {
            if let success(present(prod)) = capture constructor_target(context, mod_i, sp.as_slice().to_vec(), id_node.span),
                context.declarations[prod.module_index].products[prod.index].parameters.is_empty() {
                return present(ValueType.Product(prod))
            }
            if let success(decl) = capture function_target(context, mod_i, sp.as_slice().to_vec(), id_node.span),
                let present(idx) = context.declarations[decl.module_index].definition_ids[decl.index] {
                return present(ValueType.from_result(context.types.store, context.declarations[decl.module_index].functions[idx].result))
            }
        }
        return none
    }
    if item.kind.is(NodeKind.Integer) {
        let raw = read bytes[item.span.begin as usize..item.span.end as usize]
        return present(ValueType.Concrete(literal_suffix_scalar(raw)))
    }
    if item.kind.is(NodeKind.Repeat) || item.kind.is(NodeKind.Array) {
        let repeat = item.kind.is(NodeKind.Repeat)
        let count = if repeat {
            let count_node = node(parsed, child(parsed, item, 1u32))
            if let success(c) = capture super.super.const_array_count(context, context.owner.module_index, count_node) { c } else { return none }
        } else { (item.children.end - item.children.begin) as usize }
        if count == 0usize { return none }
        let elem = node(parsed, child(parsed, item, 0u32))
        if elem.kind.is(NodeKind.Integer) {
            let raw = read bytes[elem.span.begin as usize..elem.span.end as usize]
            let sc = literal_suffix_scalar(raw)
            return present(ValueType.Array(nylon_types.ScalarArray(sc, count)))
        }
    }
    none
}

// The scalar an integer literal names by its suffix; `i32` without one.
fn literal_suffix_scalar(read raw: [u8]): Scalar {
    let len = raw.len()
    if len >= 2usize && read raw[len - 2usize..len] == b"u8" { Scalar.U8 }
    else if len >= 2usize && read raw[len - 2usize..len] == b"i8" { Scalar.I8 }
    else if len >= 3usize && read raw[len - 3usize..len] == b"u16" { Scalar.U16 }
    else if len >= 3usize && read raw[len - 3usize..len] == b"i16" { Scalar.I16 }
    else if len >= 3usize && read raw[len - 3usize..len] == b"u32" { Scalar.U32 }
    else if len >= 3usize && read raw[len - 3usize..len] == b"u64" { Scalar.U64 }
    else if len >= 3usize && read raw[len - 3usize..len] == b"i64" { Scalar.I64 }
    else if len >= 5usize && read raw[len - 5usize..len] == b"usize" { Scalar.Usize }
    else if len >= 5usize && read raw[len - 5usize..len] == b"isize" { Scalar.Isize }
    else { Scalar.I32 }
}

// `T.(AsRef<[E]>).as_ref(value)` and `T.(Borrow<[E]>).borrow(value)` over an array or slice `T` view the
// operand as a slice, as `value.as_slice()` does (`extend<T, const N: usize> [T; N] implements AsRef<[T]>`).
fn array_view_witness_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId, arguments: SyntaxNode,
    inner: nylon_types.TypeId, read method: [u8], reachable: bool): (bool, ValueType?) throws CheckError {
    if arguments.children.end - arguments.children.begin != 1u32 { return (false, none) }
    let spelled = read method[0usize..method.len()]
    if spelled != b"as_ref" && spelled != b"borrow" { return (false, none) }
    if context.types.store.array_parts(inner).is_none() && !context.types.store.is_slice(inner) { return (false, none) }
    let parsed = read context.source.syntax
    let a0 = child(parsed, arguments, 0u32)
    let av = try expression(context, mut body, a0, reachable, false, false, none, false, false, true)
    let byte_view = present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static))
    let res = match av {
        present(ValueType.ByteArray(_)) => byte_view,
        present(ValueType.Array(a)) => if a.element.is(Scalar.U8) { byte_view } else { av },
        present(ValueType.Store(tid)) => {
            if let present((elem_tid, _)) = context.types.store.array_parts(store_unwrap_view(context, tid).0),
                let present(Scalar.U8) = store_scalar(elem_tid) { byte_view } else { av }
        },
        _ => av
    }
    body.record(id, Fact(res, present(Binding.Ext(3u8, 0u8, a0, NodeId(0u32), NodeId(0u32))), none))
    (true, res)
}
