import alloc.vec.{ List }
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement, TypeIdentity }
import super.super.super.super.{ Binding, Body, CheckError, CheckPhase, CheckReason, Context, Fact, FunctionDeclaration, FunctionId, GenericArgument, InherentOwner, NominalType, ProductDemand, Specialization, SpecializationArguments, SpecializedEffect, ValueType }
import super.super.super.super.{ call_argument, checked_fact, checked_place, child, constructor_target, declared_module, dependent_product_instance, expression, function_target, generated_constructor, has_generic_extension_member, inherent_method_declaration, loan_place, macro_reference_scope, module_target, name, node, primitive_scalar, scalar_witness_method, source_file, specialize_read_call, take_owned_place, ungroup, unsupported_reason, value_field_type, visible_at, visible_nominal }
import super.super.super.super.types.nominal_types.{ annotation_nominal, product_member }
import super.super.super.super.generics.materialization.extension_members.{ has_generic_enum_extension_member }
import super.super.super.patterns.branch_joining.{ coerce_placeholder_value }
import super.super.super.super.generics.specialization.callbacks.{ field_closure_identity }
import super.super.super.erasure.{ erased_effect, erased_method, erased_method_in, store_erased_shape }
import super.super.super.receiver_calls.sort_calls.{ check_sort_call }
import super.super.super.store_support.{ copy_payload_to_store_id, require_value_type, store_enum_id, store_generic_arg, store_index_info, store_is_text, store_product_id, store_scalar, store_unwrap_view }
import super.super.super.super.interface_solving.interfaces
import super.super.super.super.resolution.name_lookup.same_type_identity
import super.super.super.loans.{ LoanMode }
import super.super.{ DirectCallTarget }
import super.super.call_backing.{ specialized_interface_witness }
import super.super.direct_calls.{ bind_field_application, constructor_inference_argument, contextual_interface_application, delegated_witness, generic_implementation_witness, is_const_function }
import super.super.generic_application.{ require_callable_type_member }
import super.super.generic_inference.{ generic_arg_from_value, infer_generic_call }
import super.super.static_methods.{ array_view_witness_call }
import super.super.super.super.error_reporting.{ non_const_call_in_constant }

pub parent fn resolve_target_projection<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode, id: NodeId, callee: SyntaxNode, arguments: SyntaxNode, reachable: bool, expected_value: ValueType?, capturing: bool, projecting: bool): DirectCallTarget throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let scope = context.owner.module_index
    let base_id = child(parsed, callee, 0u32)
    var base = node(parsed, base_id)
    if base.kind.is(NodeKind.TypeGroup) && base.children.end - base.children.begin == 1u32 {
        base = node(parsed, child(parsed, base, 0u32))
    }
    let target = if base.kind.is(NodeKind.GenericApply) {
        // A generic enumeration base is materialized into enum_applications, not product_applications.
        if let present(enum_ref) = context.declarations[scope].enum_applications.get(base.span.begin) {
            interfaces.Target.Enumeration(*enum_ref)
        } else {
            let present(product_ref) = context.declarations[scope].product_applications.get(base.span.begin) else {
                body.product_demand = present(ProductDemand.GenericApplyProduct(scope, base_id, base.span))
                throw unsupported_reason(base.span, CheckReason.UnsupportedCallMaterialization)
            }
            interfaces.Target.Product(*product_ref)
        }
    } else if base.kind.is(NodeKind.TypeProjection) {
        let present(substitutions) = context.declarations[scope].member_substitutions.get(context.owner.index) else {
            throw unsupported_reason(base.span, CheckReason.UnsupportedCallInterfaceTarget)
        }
        let present(pt) = super.super.super.super.interface_solving.interface_conformance.pattern_matching.pattern_projection_pointee(
            context.types.store, context.sources, context.declarations, context.package_mounts, context.libraries,
            scope, substitutions, base) else { throw unsupported_reason(base.span, CheckReason.UnsupportedCallInterfaceTarget) }
        match pt {
            Pointee.Product(p) => interfaces.Target.Product(p),
            Pointee.Enumeration(e) => interfaces.Target.Enumeration(e),
            Pointee.Scalar(s) => interfaces.Target.Scalar(s),
            _ => { throw unsupported_reason(base.span, CheckReason.UnsupportedCallInterfaceTarget) }
        }
    } else if base.kind.is(NodeKind.Field) {
        let m_idx = try module_target(context, body, node(parsed, child(parsed, base, 0u32)), base.span)
        let id_node = node(parsed, child(parsed, base, 1u32))
        match try visible_nominal(context, m_idx, try name(bytes, parsed, id_node), base.span) {
            present(NominalType.Product(product)) => interfaces.Target.Product(product),
            present(NominalType.Enumeration(id)) => interfaces.Target.Enumeration(id),
            _ => throw unsupported_reason(base.span, CheckReason.UnsupportedCallInterfaceTarget)
        }
    } else if !base.kind.is(NodeKind.Name) { throw unsupported_reason(base.span, CheckReason.UnsupportedCallShape) }
    else {
    let base_bytes = read bytes[base.span.begin as usize..base.span.end as usize]
    if base_bytes == b"Self" {
        if body.required_constant || context.owner.index >= context.declarations[scope].functions.len() {
            throw unsupported_reason(base.span, CheckReason.UnsupportedCallInterfaceTarget)
        }
        let fn_params = read context.declarations[scope].functions[context.owner.index].parameters
        if fn_params.is_empty() { throw unsupported_reason(base.span, CheckReason.UnsupportedCallInterfaceTarget) }
        if let present((p, _)) = context.types.store.product_place(fn_params[0usize]) { interfaces.Target.Product(p) } else if let present((s, _)) = context.types.store.scalar_place(fn_params[0usize]) { interfaces.Target.Scalar(s) } else if let present((e, place_access)) = context.types.store.enumeration_place(fn_params[0usize]), let PointerAccess.Read = place_access { interfaces.Target.Enumeration(e) } else if let present(s) = fn_params[0usize].scalar() { interfaces.Target.Scalar(s) } else if let present(p) = context.types.store.product_of(fn_params[0usize]) { interfaces.Target.Product(p) } else if let present(e) = context.types.store.enumeration_of(fn_params[0usize]) { interfaces.Target.Enumeration(e)             } else if let present(p) = context.types.store.read_byte_product_of(fn_params[0usize]) { interfaces.Target.Product(p) } else {
            let tid = fn_params[0usize].id()
            let (inner, _, _) = store_unwrap_view(context, tid)
            if let present(p) = store_product_id(context, inner) { interfaces.Target.Product(p) }
            else if let present(s) = store_scalar(inner) { interfaces.Target.Scalar(s) }
            else if let present(e) = store_enum_id(context, inner) { interfaces.Target.Enumeration(e) }
            else { throw unsupported_reason(base.span, CheckReason.UnsupportedCallInterfaceTarget) }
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
                                throw unsupported_reason(base.span, CheckReason.UnsupportedCallMaterialization)
                            }
                        } else { interfaces.Target.Product(product) }
                    } else { interfaces.Target.Product(product) }
                },
                NominalType.Enumeration(enumeration) => interfaces.Target.Enumeration(enumeration),
                _ => throw unsupported_reason(base.span, CheckReason.UnsupportedCallInterfaceTarget)
            }
        } else { throw unsupported_reason(base.span, CheckReason.UnsupportedCallInterfaceTarget) }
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
                throw unsupported_reason(arg_node.span, CheckReason.UnsupportedCallMaterialization)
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
                            throw unsupported_reason(callee.span, CheckReason.UnsupportedCallMaterialization)
                        } else { none }
                    } else if let interfaces.Target.Product(p) = target,
                        let success(_) = capture context.declarations[contract.module_index].interfaces.read_instance(contract.index, p, callee.span) {
                        if let present(d) = context.declarations[p.module_index].inherent_methods.get((0u8, p.index, method.as_slice().to_vec())),
                            let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                            present(FunctionId(d.module_index, fi))
                        } else if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                            context.libraries, p, method.as_slice().to_vec(), false) {
                            body.product_demand = present(ProductDemand.GenericMethod(p, method.as_slice().to_vec(), callee.span))
                            throw unsupported_reason(callee.span, CheckReason.UnsupportedCallMaterialization)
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
                    let success(present(NominalType.Interface(contract))) = capture annotation_nominal(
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
    let resolved_target = if let present(fn_id) = selected_target { fn_id }
    else if method.as_slice() == b"clone" && arguments.children.end - arguments.children.begin == 1u32 {
        // Derive qualifies field calls so an inherent clone cannot stand in for the interface.
        if annotation.kind.is(NodeKind.TypeName) &&
            read bytes[annotation.span.begin as usize..annotation.span.end as usize] == b"core.clone.Clone" {
            let (contract, supplied) = try contextual_interface_application(context, annotation)
            let _ = try context.declarations[contract.module_index].interfaces.select(contract.index, target, take supplied, method, callee.span)
        }
        let clone_fn = if let interfaces.Target.Product(p) = target {
            if let present(d) = context.declarations[p.module_index].inherent_methods.get((0u8, p.index, b"clone".to_vec())),
                let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
                present(FunctionId(d.module_index, fi))
            } else if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                context.libraries, p, b"clone".to_vec(), false) {
                body.product_demand = present(ProductDemand.GenericMethod(p, b"clone".to_vec(), callee.span))
                throw unsupported_reason(callee.span, CheckReason.UnsupportedCallMaterialization)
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
    DirectCallTarget.Resolved(resolved_target)
}

pub parent fn resolve_target_generic_field<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode, id: NodeId, callee: SyntaxNode, arguments: SyntaxNode, reachable: bool, expected_value: ValueType?, capturing: bool, projecting: bool): DirectCallTarget throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let scope = context.owner.module_index
    let base_id = child(parsed, callee, 0u32)
    let base_node = node(parsed, base_id)
    let member = node(parsed, child(parsed, callee, 1u32))
    // A generic enumeration base (`Choice<i32>.make()`) is materialized into enum_applications.
    let method_owner = if let present(enum_ref) = context.declarations[scope].enum_applications.get(base_node.span.begin) {
        InherentOwner.Enumeration(*enum_ref)
    } else {
        let present(product_ref) = context.declarations[scope].product_applications.get(base_node.span.begin) else {
            body.product_demand = present(ProductDemand.GenericApplyProduct(scope, base_id, base_node.span))
            throw unsupported_reason(base_node.span, CheckReason.UnsupportedCallMaterialization)
        }
        InherentOwner.Product(*product_ref)
    }
    let present(method) = try inherent_method_declaration(context, method_owner, member, false) else {
        let method_name = try name(bytes, parsed, member)
        if let InherentOwner.Product(product) = method_owner {
            if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                context.libraries, product, method_name, false) {
                body.product_demand = present(ProductDemand.GenericMethod(product, take method_name, callee.span))
                throw unsupported_reason(callee.span, CheckReason.UnsupportedCallMaterialization)
            }
        } else if let InherentOwner.Enumeration(enumeration) = method_owner {
            if has_generic_enum_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
                context.libraries, enumeration, method_name) {
                body.product_demand = present(ProductDemand.GenericEnumMethod(enumeration, take method_name, callee.span))
                throw unsupported_reason(callee.span, CheckReason.UnsupportedCallMaterialization)
            }
        }
        throw unsupported_reason(callee.span, CheckReason.UnsupportedCallMethod)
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
        throw unsupported_reason(callee.span, CheckReason.UnsupportedCallMethod)
    }
    if body.required_constant && !is_const_function(context, method) {
        throw CheckError(CheckPhase.Constant, callee.span, "only const functions can be called in a constant expression")
    }
    DirectCallTarget.Resolved(FunctionId(method.module_index, index))
}

pub parent fn resolve_target_static_method<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode, id: NodeId, callee: SyntaxNode, arguments: SyntaxNode, reachable: bool, expected_value: ValueType?, capturing: bool, projecting: bool, method: FunctionDeclaration): DirectCallTarget throws CheckError {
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
    DirectCallTarget.Resolved(FunctionId(method.module_index, index))
}

pub parent fn resolve_target_default<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode, id: NodeId, callee: SyntaxNode, arguments: SyntaxNode, reachable: bool, expected_value: ValueType?, capturing: bool, projecting: bool): DirectCallTarget throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let scope = context.owner.module_index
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
        throw unsupported_reason(callee.span, CheckReason.UnsupportedCallShape)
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
        super.super.super.super.all_default_parameters(context.declarations[origin.module_index].products[origin.index].parameters) {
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
            nominal = present(try super.super.super.super.resolution.name_lookup.default_product(context, mut body, origin, callee.span))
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
        throw unsupported_reason(callee.span, CheckReason.UnsupportedCallMaterialization)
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
                                throw unsupported_reason(callee.span, CheckReason.UnsupportedCallMaterialization)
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
                        let present(value) = first_value else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedCallOperand) }
                        let identity = if let ValueType.Integer(_) = value {
                            GenericArgument.Store(DataType.from_scalar(body.integers.known(value).or(Scalar.I32)).id())
                        } else {
                            let present(found) = generic_arg_from_value(context, mut body, value) else { throw unsupported_reason(callee.span, CheckReason.UnsupportedCallOperand) }
                            found
                        }
                        inferred_product = dependent_product_instance(context.declarations, target, identity)
                        if inferred_product.is_none() {
                            body.product_demand = present(ProductDemand.UnaryDefault(target, identity, callee.span))
                            throw unsupported_reason(callee.span, CheckReason.UnsupportedCallMaterialization)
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
                                    throw unsupported_reason(callee.span, CheckReason.UnsupportedCallMaterialization)
                                }
                            } else if let present(ValueType.Store(tid)) = actual,
                                let present((pt_tid, _)) = context.types.store.pointee_of(tid) {
                                let identity = store_generic_arg(context, pt_tid)
                                inferred_product = dependent_product_instance(context.declarations, target, identity)
                                if inferred_product.is_none() {
                                    body.product_demand = present(ProductDemand.UnaryDefault(target, identity, callee.span))
                                    throw unsupported_reason(callee.span, CheckReason.UnsupportedCallMaterialization)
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
                            throw unsupported_reason(callee.span, CheckReason.UnsupportedCallMaterialization)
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
                    throw unsupported_reason(callee.span, CheckReason.UnsupportedCallMaterialization)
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
                if selected == fields.len() { throw CheckError(CheckPhase.Name, raw.span, "unknown field", CheckReason.UnknownField) }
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
            if !(try super.super.super.places.product_field_visible(context, product, field_index, context.owner.module_index)) {
                throw CheckError(CheckPhase.Name, callee.span, "constructor has a private product field")
            }
            let raw_argument = child(parsed, arguments, position as u32)
            let argument = if node(parsed, raw_argument).kind.is(NodeKind.NamedArgument) &&
                node(parsed, raw_argument).children.end - node(parsed, raw_argument).children.begin == 2u32 {
                child(parsed, node(parsed, raw_argument), 1u32)
            } else { raw_argument }
            let span = node(parsed, argument).span
        if let present(view) = super.super.super.places.stored_scalar_view(context, product, field_index) {
            completes = (try call_argument(context, mut body, argument, reachable && completes, view)) && completes
            if let present(source) = body.mutable_arguments.get(argument.index),
                let super.super.super.super.MutArgument.Temporary(_) = *source {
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
            let present(place) = try checked_place(context, mut body, operand) else { throw unsupported_reason(span, CheckReason.UnsupportedCallBacking) }
            if place.borrowed_field || !place.path.root.parameter || !place.path.fields.is_empty() { throw unsupported_reason(span, CheckReason.UnsupportedCallBacking) }
            let param_idx = place.path.root.index
            if body.required_constant || context.owner.index >= context.declarations[context.owner.module_index].functions.len() {
                throw unsupported_reason(span, CheckReason.UnsupportedCallBacking)
            }
            let parameter = context.declarations[context.owner.module_index].functions[context.owner.index].parameters[param_idx]
            let present(writer_prod) = context.types.store.mut_product_place(parameter) else { throw unsupported_reason(span, CheckReason.UnsupportedCallBacking) }
            try loan_place(mut body, place, argument, operand, span, reachable && completes, LoanMode.Exclusive)
            let sink_scope = sink_id.module_index
            let present(sw_decl_idx) = context.declarations[sink_scope].names.get(b"sink_write".to_vec()) else { throw unsupported_reason(span, CheckReason.UnsupportedCallTarget) }
            let sw_decl = super.super.super.super.FunctionDeclaration(sink_scope, *sw_decl_idx)
            let err_ty = if let present(found_err) = context.declarations[sink_scope].type_names.get(b"Error".to_vec()),
                let NominalType.Product(ep) = *found_err {
                present(context.types.store.product_data(ep))
            } else { none }
            body.record(argument, Fact(present(ValueType.Product(sink_id)), none, none))
            body.specializations.push(Specialization(argument, sw_decl,
                SpecializationArguments.Explicit(alloc.vec.from_array([GenericArgument.Store(context.types.store.product_data(writer_prod).id())]),
                    present(DataType.from_scalar(Scalar.Unit)), err_ty, none, none),
                SpecializedEffect.ErasedWriteSink(sink_id, param_idx)))
            let present(common) = backing.common(SliceBacking.Parameter(param_idx)) else { throw unsupported_reason(span, CheckReason.UnsupportedCallBacking) }
            backing = common
            continue
        }
        if let present((target, _, PointerAccess.Mut)) = context.types.store.field_region_product_of(field.field_type) {
            completes = (try call_argument(context, mut body, argument, reachable && completes,
                context.types.store.place(Pointee.Product(target), PointerAccess.Mut))) && completes
            var operand = ungroup(parsed, argument)
            let outer = node(parsed, operand)
            if outer.kind.is(NodeKind.Unary) { operand = ungroup(parsed, child(parsed, outer, 0u32)) }
            let present(place) = try checked_place(context, mut body, operand) else { throw unsupported_reason(span, CheckReason.UnsupportedCallBacking) }
            if place.borrowed_field { throw unsupported_reason(span, CheckReason.UnsupportedCallBacking) }
            let origin = if place.path.root.parameter {
                if body.required_constant || context.owner.index >= context.declarations[context.owner.module_index].functions.len() {
                    throw unsupported_reason(span, CheckReason.UnsupportedCallBacking)
                }
                let parameter = context.declarations[context.owner.module_index].functions[context.owner.index].parameters[place.path.root.index]
                let present(_) = context.types.store.mut_product_place(parameter) else { throw unsupported_reason(span, CheckReason.UnsupportedCallBacking) }
                SliceBacking.Parameter(place.path.root.index)
            } else {
                SliceBacking.Anonymous
            }
            let present(common) = backing.common(origin) else { throw unsupported_reason(span, CheckReason.UnsupportedCallBacking) }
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
                let present(source) = body.mutable_arguments.get(argument.index), let super.super.super.super.MutArgument.Temporary(_) = *source {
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
                let present(common) = backing.common(origin) else { throw unsupported_reason(span, CheckReason.UnsupportedCallBacking) }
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
                    let present(common) = backing.common(origin) else { throw unsupported_reason(span, CheckReason.UnsupportedCallBacking) }
                    backing = common
                } else if let ValueType.Product(found) = value, found.is(nested) {
                    // An owned regional value (a specialized by-value parameter) carries no named backing.
                    let present(common) = backing.common(SliceBacking.Anonymous) else { throw unsupported_reason(span, CheckReason.UnsupportedCallBacking) }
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
                    let present((element, _)) = expected.slice() else { throw unsupported_reason(span, CheckReason.UnsupportedCallOperand) }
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
        throw non_const_call_in_constant(item.span)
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
        throw CheckError(CheckPhase.Feature, callee.span, "native generic calls require explicit scalar type arguments",
            super.super.super.super.CheckReason.UnsupportedFeature)
    }
    DirectCallTarget.Resolved(FunctionId(declaration.module_index, index))
}


