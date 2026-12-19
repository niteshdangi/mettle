import alloc.hash_map.{ Map }
import alloc.vec.{ List, with_capacity }
import nylon_foundation.{ Span }
import nylon_syntax.{ NodeKind, SyntaxNode }
import nylon_types.{ Pointee, PointerAccess, Scalar, SliceBacking, TypeIdentity }
import super.super.super.{ CheckError, CheckPhase, CheckReason, Context, GenericArgument, NominalType, GenericMoves, GenericSignature, GenericType, child, name, node, ProductDemand, source_file, unsupported_reason }
import super.super.super.types.nominal_types.{ annotation_nominal, product_pointee }
import super.super.super.declaration.declaration_syntax.{ contains_generic_parameter, generic_parameter, required_parameter_count }
import super.super.super.resolution.name_lookup.{ function_target, static_method_declaration, visible_nominal }
import super.super.super.resolution.intrinsics.{ core_ptr_fn, intrinsic_root, macro_reference_scope, type_query, unshadowed_core_module }
import super.super.obligations.{ generic_obligations, has_resolved_obligations, require_abstract_interface, require_concrete_bounds }
import super.super.specialization.call_arguments.{ checked_type_identity, generic_call_argument, type_query_annotation }
import super.super.specialization.type_helpers.{ require_generic_bounds }
import super.super.materialization.extension_members.{ has_generic_extension_member }
import super.super.super.checking.body_checking.{ expression }
import super.super.super.checking.store_support.{ scalar_to_store }
import super.body_checks.{ all_marker_obligations, require_generic_marker_bounds }
import super.body_helpers.{ constant_argument, generic_region, generic_type_argument, require_call_safety, require_generic_type }
import super.generic_values.{ check_generic_value, generic_capture_payload, remap_generic_type }
import super.signatures.{ gt_is_never, gt_scalar }
import nylon_types.{ DataType, ProductId, SliceElement }
import super.super.super.interface_solving.{ interfaces }
import super.super.super.{ CallbackOutput, FunctionDeclaration, InherentOwner, primitive_scalar }
import super.super.super.types.nominal_types.{ inherited_read_contract, product_member }
import super.super.super.resolution.name_lookup.{ constructor_target, declared_module, generated_constructor, inherent_method_declaration, inside_module, module_path_target, ref_cell_new_root }
import super.super.super.resolution.intrinsics.{ operator_span }
import super.super.obligations.{ check_generic_mut_method }
import super.super.super.checking.places.{ ungroup }
import super.super.super.checking.receiver_calls.receiver_entry.{ partition_predicate }
import super.body_helpers.{ check_effect_target, check_plain_target, dependent_constructor_field, dependent_product_parts, generic_list_element, generic_sequence_measure }
import super.generic_projection.{ check_concrete_plain_method, check_generic_projection, check_generic_variant, check_generic_view_method, check_local_effect_method, generic_enum_owner, generic_optional_method, generic_place_root }
import super.generic_statements.{ unbounded_address_operand }
import super.generic_values.{ check_generic_copy_fields }
import super.signatures.{ gt_any_product, gt_array, gt_enum, gt_is_bytes, gt_is_text, gt_mut_product, gt_product, gt_read_product, gt_slice_element }


pub parent fn check_generic_call<region r>(read context: Context<region r>, read signature: GenericSignature,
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
                throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericTypeArgument)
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
        let GenericType.Store(atid) = actual else { throw unsupported_reason(node(parsed, operand).span, CheckReason.UnsupportedGenericTypeArgument) }
        let present(slot) = context.types.store.generic_param_slot(atid) else { throw unsupported_reason(node(parsed, operand).span, CheckReason.UnsupportedGenericTypeArgument) }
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
                    if member.as_slice() != b"len" { throw unsupported_reason(method.span, CheckReason.UnsupportedGenericMethod) }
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
        throw unsupported_reason(span, CheckReason.UnsupportedGenericCapture)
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
            let present(_) = gt_enum(context.types.store, actual) else { throw unsupported_reason(base.span, CheckReason.UnsupportedGenericMethod) }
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
            let present(root) = try generic_place_root(context, signature, parameters, moved, base) else { throw unsupported_reason(base.span, CheckReason.UnsupportedGenericMethod) }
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
                if args.children.begin != args.children.end { throw unsupported_reason(args.span, CheckReason.UnsupportedGenericArgument) }
                let present(element) = generic_list_element(context, received) else { throw unsupported_reason(base.span, CheckReason.UnsupportedGenericSliceArgument) }
                if let GenericType.BorrowedProduct(_, origin) = received {
                    if let SliceElement.Byte = element { return GenericType.BorrowedBytes(origin) }
                    throw unsupported_reason(base.span, CheckReason.UnsupportedGenericSliceArgument)
                }
                if gt_read_product(context.types.store, received).is_none() { throw unsupported_reason(base.span, CheckReason.UnsupportedGenericSliceArgument) }
                if let SliceElement.Byte = element {
                    return GenericType.Store(context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic().id())
                }
                return GenericType.Store(context.types.store.find_backing_view(SliceBacking.Anonymous, element).or_panic().id())
            }
            let present(se) = gt_slice_element(context.types.store, received) else { throw unsupported_reason(base.span, CheckReason.UnsupportedGenericSliceArgument) }
            let (pointee, parameter_type) = match se {
                SliceElement.Byte => (Pointee.Scalar(Scalar.U8), GenericType.Store(scalar_to_store(Scalar.U8))),
                SliceElement.Scalar(scalar) => (Pointee.Scalar(scalar), GenericType.Store(scalar_to_store(scalar))),
                SliceElement.Product(product) => (Pointee.Product(product), GenericType.Store(context.types.store.place(Pointee.Product(product), PointerAccess.Read).id())),
                SliceElement.Enumeration(id) => (Pointee.Enumeration(id), GenericType.Store(context.types.store.enumeration_data(id).id())),
                _ => { throw unsupported_reason(base.span, CheckReason.UnsupportedGenericSliceArgument) }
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
            if capturing.is_present() { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericCapture) }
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
            if args.children.begin != args.children.end { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericArgument) }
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
            let present(root) = root else { throw unsupported_reason(base.span, CheckReason.UnsupportedGenericMethod) }
            return try check_generic_view_method(context, mut moved, value, root, method)
        }
        let spelling = try name(bytes, parsed, base)
        if let present(index) = moved.find_local(spelling.as_slice()) {
            let root = signature.parameters.len() + index
            let value = moved.locals[index].value
            try moved.require_live_view(value, moved.slots.len(), base.span)
            if moved.slots[root] { throw CheckError(CheckPhase.Ownership, base.span, "generic binding has already been moved", CheckReason.MovedBinding) }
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
                if capturing.is_present() { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericCapture) }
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
            let present(owner) = gt_any_product(context.types.store, value) else { throw unsupported_reason(base.span, CheckReason.UnsupportedGenericMethod) }
            if let present(at) = capturing {
                if args.children.begin != args.children.end { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericArgument) }
                return try check_local_effect_method(context, mut moved, index, owner, method, at)
            }
            let writable = moved.locals[index].writable
            if let present(result) = try check_concrete_plain_method(context, signature, parameters, mut moved,
                present(root), value, writable, owner, method, args) {
                return result
            }
            if args.children.begin != args.children.end { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericArgument) }
            return try check_generic_view_method(context, mut moved, value, root, method)
        }
        let present(slot) = parameters.get(spelling) else { throw unsupported_reason(base.span, CheckReason.UnsupportedGenericMethod) }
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
            if capturing.is_present() { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericCapture) }
            if let present(owner) = gt_any_product(context.types.store, input),
                !gt_mut_product(context.types.store, input).is_present(),
                let present(result) = try check_concrete_plain_method(context, signature, parameters, mut moved,
                    present(*slot), input, false, owner, method, args) { return result }
            if args.children.begin != args.children.end { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericArgument) }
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
                throw unsupported_reason(node(parsed, operand).span, CheckReason.UnsupportedGenericArgument)
            }
            let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false,
                false, present(scalar))
            try require_generic_type(context.types.store, actual, GenericType.Store(scalar_to_store(scalar)), node(parsed, operand).span)
        }
        if let present(scalar) = result.scalar() { return GenericType.Store(scalar_to_store(scalar)) }
        if contract.borrows_receiver() {
            let root = *slot
            let product = if let present((id, place_access)) = context.types.store.product_place(result), let PointerAccess.Read = place_access { id } else if let present(id) = context.types.store.read_byte_product_of(result) { id } else { throw unsupported_reason(method.span, CheckReason.UnsupportedGenericResult) }
            let origin = moved.borrow_origin(root)
            return GenericType.BorrowedProduct(product, origin)
        }
        if projecting {
            if let present((product, place_access)) = context.types.store.product_place(result), let PointerAccess.Read = place_access { return GenericType.Store(context.types.store.place(Pointee.Product(product), PointerAccess.Read).id()) } else if let present(product) = context.types.store.read_byte_product_of(result) { return GenericType.Store(context.types.store.place(Pointee.Product(product), PointerAccess.Read).id()) }
        }
        throw unsupported_reason(item.span, CheckReason.UnsupportedGenericResult)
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
            throw unsupported_reason(application.span, CheckReason.UnsupportedGenericCallable)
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
                macro_reference_scope(source, application.span.begin).is_present() { throw unsupported_reason(application.span, CheckReason.UnsupportedGenericCall) }
            let actual = node(parsed, ungroup(parsed, child(parsed, args, 0u32)))
            if !actual.kind.is(NodeKind.Unary) { throw unsupported_reason(actual.span, CheckReason.UnsupportedGenericArgument) }
            let access = try operator_span(parsed, actual)
            if read bytes[access.begin as usize..access.end as usize] != b"mut" { throw unsupported_reason(access, CheckReason.UnsupportedGenericArgument) }
            let operand = node(parsed, ungroup(parsed, child(parsed, actual, 0u32)))
            if !operand.kind.is(NodeKind.Name) { throw unsupported_reason(operand.span, CheckReason.UnsupportedGenericArgument) }
            let binding = try name(bytes, parsed, operand)
            if moved.find_local(binding.as_slice()).is_present() { throw unsupported_reason(operand.span, CheckReason.UnsupportedGenericArgument) }
            let present(slot) = parameters.get(binding) else { throw unsupported_reason(operand.span, CheckReason.UnsupportedGenericArgument) }
            let present(product) = gt_mut_product(context.types.store, signature.parameters[*slot]) else {
                throw CheckError(CheckPhase.Ownership, operand.span, "mut view requires a mutable place")
            }
            let target = try function_target(context, context.owner.module_index, spelling, application.span)
            let owner = read context.declarations[target.module_index]
            let present(index) = owner.definition_ids[target.index] else { throw unsupported_reason(application.span, CheckReason.UnsupportedGenericCall) }
            let function = read owner.functions[index]
            try require_call_safety(function.unsafe_call, moved.unsafe_context, item.span)
            if function.error.is_present() {
                throw CheckError(CheckPhase.Effects, item.span, "throwing call requires try or capture")
            }
            if function.parameters.len() != 1usize ||
                !function.parameters[0usize].is(context.types.store.place(Pointee.Product(product), PointerAccess.Mut)) {
                throw CheckError(CheckPhase.Type, actual.span, "argument does not match the parameter type")
            }
            let present(result) = function.result.scalar() else { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericResult) }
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
    if !application.kind.is(NodeKind.GenericApply) { throw unsupported_reason(application.span, CheckReason.UnsupportedGenericCall) }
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
        if !owner.kind.is(NodeKind.Name) { throw unsupported_reason(owner.span, CheckReason.UnsupportedGenericCall) }
        let spelling = try name(bytes, parsed, owner)
        if moved.find_local(spelling.as_slice()).is_present() || parameters.contains_key(spelling) {
            throw unsupported_reason(owner.span, CheckReason.UnsupportedGenericCallable)
        }
        for parameter in signature.names.as_slice() {
            if parameter.as_slice() == spelling.as_slice() { throw unsupported_reason(owner.span, CheckReason.UnsupportedGenericCallable) }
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
            throw unsupported_reason(callee.span, CheckReason.UnsupportedGenericMethod)
        }
        method
    } else {
        if !callee.kind.is(NodeKind.Name) { throw unsupported_reason(callee.span, CheckReason.UnsupportedGenericCall) }
        let spelling = try name(bytes, parsed, callee)
        if moved.find_local(spelling.as_slice()).is_present() || parameters.contains_key(spelling) {
            throw unsupported_reason(callee.span, CheckReason.UnsupportedGenericCallable)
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
            throw unsupported_reason(application.span, CheckReason.GenericProductDemand)
        }
        try function_target(context, scope, spelling, callee.span)
    }
    let header = read context.declarations[target.module_index].function_headers[target.index]
    let present(called) = header.generics.as_view() else {
        throw CheckError(CheckPhase.Type, callee.span, "function does not take type arguments")
    }
    if called.implicit_read { throw unsupported_reason(application.span, CheckReason.UnsupportedGenericCall) }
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
        if argument.children.end - argument.children.begin != 1u32 { throw unsupported_reason(argument.span, CheckReason.UnsupportedGenericTypeArgument) }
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
        if bound.callback.is_present() { throw unsupported_reason(argument.span, CheckReason.UnsupportedGenericTypeArgument) }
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
                context.libraries, context.owner.module_index, head) else { throw unsupported_reason(argument.span, CheckReason.UnsupportedGenericTypeArgument) }
            match nominal {
                NominalType.Product(origin) => {
                    arguments.push(GenericType.Store(context.types.store.product_data(origin).id()))
                },
                NominalType.Enumeration(origin) => {
                    arguments.push(GenericType.Store(context.types.store.enumeration_data(origin).id()))
                },
                _ => { throw unsupported_reason(argument.span, CheckReason.UnsupportedGenericTypeArgument) }
            }
            unchanged = false
        } else {
            let concrete = try generic_call_argument(context, argument)
            try require_concrete_bounds(context, bound, concrete, argument.span)
            let GenericArgument.Store(tid) = concrete else { throw unsupported_reason(argument.span, CheckReason.UnsupportedGenericTypeArgument) }
            let present(ty) = context.types.store.identity_pointee(TypeIdentity.Store(tid)) else { throw unsupported_reason(argument.span, CheckReason.UnsupportedGenericTypeArgument) }
            arguments.push(match ty {
                Pointee.Scalar(scalar) => GenericType.Store(scalar_to_store(scalar)),
                Pointee.Product(product) => GenericType.Store(context.types.store.product_data(product).id()),
                Pointee.Enumeration(id) => GenericType.Store(context.types.store.enumeration_data(id).id()),
                _ => { throw unsupported_reason(argument.span, CheckReason.UnsupportedGenericTypeArgument) }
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
                if !unchanged { throw unsupported_reason(types.span, CheckReason.UnsupportedGenericRemap) }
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
                if index + 1usize != supplied { throw unsupported_reason(span, CheckReason.UnsupportedGenericControlFlow) }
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
            if index + 1usize != supplied { throw unsupported_reason(span, CheckReason.UnsupportedGenericControlFlow) }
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
