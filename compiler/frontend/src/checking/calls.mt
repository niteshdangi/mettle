import alloc.vec.List
import mettle_foundation.Span
import mettle_syntax.{ NodeId, NodeKind, SyntaxNode }
import mettle_types.{ DataType, EffectPayload, FieldType, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement, TypeIdentity }
import super.super.{ ArrayOperand, Binding, Body, CheckError, CheckPhase, Context, Fact, FunctionId, GenericArgument, GenericType, InherentOwner, IndirectEffect, NominalType, ProductDemand, Specialization, SpecializationArguments, SpecializedEffect, ValueType }
import super.super.{ byte_pointer_intrinsic, call_argument, caller_location, check_pointer_method, checked_fact, checked_place, checked_type_identity, child, constructor_target, consuming_operand, declared_module, dependent_product_instance, expression, finish_expression, format_argument, function_target, generated_constructor, generic_type_argument, has_generic_extension_member, inherent_method_declaration, inside_module, intrinsic_path, loan_place, macro_reference_scope, module_target, name, named_type_identity, node, object_layout, operator_span, owned_product_value, pointer_method, primitive_scalar, product_pointee, readonly_array, record_read_wrappers, ref_cell_new_root, ref_cell_payload, require_call_safety, require_type, signature_type, source_file, specialize_call, specialize_read_call, specialize_typed_call, static_method_path, take_owned_place, thin_pointee, thin_pointer_access, type_query, type_query_annotation, ungroup, unshadowed_core, unsupported, value_field_type, visible_at, visible_nominal }
import super.super.interface_solving.interface_conformance.interface_application
import super.super.types.nominal_types.product_member
import super.patterns.coerce_placeholder_value
import super.receiver_calls.{ ReceiverCall, check_receiver_call, check_sort_call }
import super.super.interface_solving.interfaces
import super.loans.LoanMode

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
    let expected_payload = if let present(ValueType.Product(cell)) = expected, cell.module_index == core,
        ref_cell_payload(context.declarations, context.layouts, cell).is_present() {
        let fields = read context.layouts[core][cell.index].fields
        present(try value_field_type(fields[1usize].field_type, span))
    } else { none }
    let actual = try consuming_operand(context, mut body, argument, reachable, expected_payload)
    let present(value) = actual else {
        body.record(id, Fact(none, none, none))
        return true
    }
    if let present(ty) = expected_payload { try require_type(mut body, actual, ty, span) }
    let payload = match value {
        ValueType.Product(product) => Pointee.Product(product),
        ValueType.Enumeration(enumeration) => Pointee.Enumeration(enumeration),
        ValueType.Concrete(scalar) => Pointee.Scalar(scalar),
        ValueType.Integer(_) => {
            let scalar = body.integers.known(value).or(Scalar.I32)
            try require_type(mut body, actual, ValueType.Concrete(scalar), span)
            Pointee.Scalar(scalar)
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
    let indirect = if body.required_constant { false }
        else if callee.kind.is(NodeKind.Name), let present(found) = context.resolve(body, try name(bytes, parsed, callee)) {
            if let present(ValueType.Callable(_)) = found.scalar { true } else { false }
        } else { callee.kind.is(NodeKind.Group) }
    if indirect {
        let target = try expression(context, mut body, callee_id, reachable)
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
        var mode = IndirectEffect.Plain
        var value = if let present(o) = signature.outcome { ValueType.Outcome(o) } else { ValueType.Concrete(signature.result) }
        if let present(error) = signature.error {
            if capturing {
                value = ValueType.Outcome(OutcomeType(EffectPayload.Scalar(signature.result), error.as_effect()))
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
            try require_type(mut body, value, required, node(parsed, argument).span)
        }
        body.record(id, Fact(value, present(Binding.BlackBox(argument)), none))
        return value
    }
    if !body.required_constant && callee.kind.is(NodeKind.GenericApply) {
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
                try product_pointee(context.sources, context.declarations, context.mounts, context.libraries,
                    context.owner.module_index, none, annotation)
            }
            if !thin_pointee(target, context.layouts) { throw unsupported(annotation.span) }
            let result = present(ValueType.Pointer(mettle_types.ThinPointer(access, target)))
            body.record(id, Fact(result, present(Binding.NullPointer), none))
            return result
        }
    }
    if !body.required_constant && try byte_pointer_intrinsic(context, mut body, id, callee, path, arguments, reachable, expected_value, byte_view) {
        return checked_fact(body, id).or_panic().scalar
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
    if callee.kind.is(NodeKind.Field) {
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

fn check_direct_call<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    id: NodeId, callee: SyntaxNode, path: SyntaxNode, arguments: SyntaxNode, instance: FunctionId?,
    value_receiver: bool, reachable: bool, mark: usize, byte_view: bool, expected_value: ValueType?,
    capturing: bool, projecting: bool, scoped_argument: bool): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    if body.required_constant && !callee.kind.is(NodeKind.GenericApply) {
        throw CheckError(CheckPhase.Feature, item.span, "unsupported expression in native required constant")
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
    if callee.kind.is(NodeKind.Field) && !body.required_constant {
        let member_node = node(parsed, child(parsed, callee, 1u32))
        let base_node = node(parsed, child(parsed, callee, 0u32))
        let member_sp = read bytes[member_node.span.begin as usize..member_node.span.end as usize]
        if base_node.kind.is(NodeKind.Name) && member_sp == b"from_utf8_lossy" &&
            arguments.children.end - arguments.children.begin == 1u32 {
            let base_sp = read bytes[base_node.span.begin as usize..base_node.span.end as usize]
            if base_sp == b"String" {
                let arg = try expression(context, mut body, child(parsed, arguments, 0u32), reachable, true)
                if let present(alloc_root) = context.libraries.get(b"alloc".to_vec()),
                    let present(str_mod) = declared_module(context.sources, *alloc_root, b"string".to_vec()) {
                    if let present(fd) = context.declarations[str_mod.index].names.get(b"from_utf8_lossy".to_vec()),
                        let present(fi) = context.declarations[str_mod.index].definition_ids[*fd] {
                        let target = FunctionId(str_mod.index, fi)
                        let sig = read context.declarations[str_mod.index].functions[fi]
                        let res = if arg.is_present() { present(ValueType.from_result(sig.result)) } else { none }
                        body.record(id, Fact(res, present(Binding.Function(target)), none))
                        return res
                    }
                    if let present(found_str) = context.declarations[str_mod.index].type_names.get(b"String".to_vec()),
                        let NominalType.Product(str_origin) = *found_str {
                        var resolved = str_origin
                        for pi in 0usize..context.declarations[str_mod.index].products.len() {
                            if let present(app) = context.declarations[str_mod.index].products[pi].application.as_view(),
                                app.origin.is(str_origin) {
                                resolved = ProductId(str_mod.index, pi)
                                break
                            }
                        }
                        let res = if arg.is_present() { present(ValueType.Product(resolved)) } else { none }
                        body.record(id, Fact(res, none, none))
                        return res
                    }
                }
            }
        }
        if base_node.kind.is(NodeKind.Name) && (member_sp == b"from_be" || member_sp == b"from_le") &&
            arguments.children.end - arguments.children.begin == 1u32 {
            let base_sp = read bytes[base_node.span.begin as usize..base_node.span.end as usize]
            if let present(sc) = primitive_scalar(base_sp), sc.integer_width() != 0u32 {
                let arg_id = child(parsed, arguments, 0u32)
                let arg = try expression(context, mut body, arg_id, reachable)
                let res = if arg.is_present() { present(ValueType.Concrete(sc)) } else { none }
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
                let arg = try expression(context, mut body, arg_id, reachable)
                let res = if arg.is_present() {
                    present(ValueType.Concrete(if base_sp == b"f32" { Scalar.F32 } else { Scalar.F64 }))
                } else { none }
                body.record(id, Fact(res, present(Binding.Ext(29u8, 0u8, arg_id, NodeId(0u32), NodeId(0u32))), none))
                return res
            }
        }
        if member_sp == b"from_array" && arguments.children.end - arguments.children.begin == 1u32 {
            let arg_id = child(parsed, arguments, 0u32)
            let arg_node = node(parsed, arg_id)
            let arg_val = try expression(context, mut body, arg_id, reachable)
            if let present(alloc_root) = context.libraries.get(b"alloc".to_vec()),
                let present(vec_mod) = declared_module(context.sources, *alloc_root, b"vec".to_vec()),
                let present(found_list) = context.declarations[vec_mod.index].type_names.get(b"List".to_vec()),
                let NominalType.Product(list_origin) = *found_list {
                let elem_arg = match arg_val {
                    present(ValueType.Array(a)) => present(GenericArgument.Named(Pointee.Scalar(a.element))),
                    present(ValueType.BorrowedProducts(p)) => present(GenericArgument.Named(Pointee.Product(p))),
                    present(ValueType.TrackedSlice(SliceElement.Enumeration(e), _)) => present(GenericArgument.Named(Pointee.Enumeration(e))),
                    present(ValueType.TrackedSlice(SliceElement.Scalar(s), _)) => present(GenericArgument.Named(Pointee.Scalar(s))),
                    present(ValueType.TrackedSlice(SliceElement.Product(p), _)) => present(GenericArgument.Named(Pointee.Product(p))),
                    present(ValueType.TrackedSlice(SliceElement.Optional(cp), _)) => match cp {
                        mettle_types.CopyPayload.Scalar(s) => present(GenericArgument.Optional(Pointee.Scalar(s))),
                        mettle_types.CopyPayload.Product(p) | mettle_types.CopyPayload.ReadProduct(p) => present(GenericArgument.Optional(Pointee.Product(p))),
                        mettle_types.CopyPayload.Enumeration(e) | mettle_types.CopyPayload.ReadEnumeration(e) => present(GenericArgument.Optional(Pointee.Enumeration(e))),
                        mettle_types.CopyPayload.Text | mettle_types.CopyPayload.Callable(_) => none
                    },
                    present(ValueType.StaticBytes) => present(GenericArgument.Named(Pointee.Scalar(Scalar.U8))),
                    _ => if arg_node.kind.is(NodeKind.Array) && arg_node.children.end > arg_node.children.begin {
                        let first_id = parsed.children[arg_node.children.begin as usize]
                        if let present(fact) = checked_fact(body, first_id) {
                            match fact.scalar {
                                present(ValueType.Concrete(s)) => present(GenericArgument.Named(Pointee.Scalar(s))),
                                present(ValueType.Product(p)) => present(GenericArgument.Named(Pointee.Product(p))),
                                present(ValueType.Enumeration(e)) => present(GenericArgument.Named(Pointee.Enumeration(e))),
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
                DataType.Product(p) | DataType.ProductPlace(p) | DataType.ReadProductPlace(p) | DataType.ReadByteProduct(p) =>
                    interfaces.Target.Product(p),
                DataType.Scalar(s) | DataType.ScalarPlace(s) | DataType.ReadScalarPlace(s) =>
                    interfaces.Target.Scalar(s),
                DataType.Enumeration(e) | DataType.ReadEnumPlace(e) =>
                    interfaces.Target.Enumeration(e),
                _ => throw unsupported(base.span)
            }
        } else if let present(subs) = context.declarations[scope].member_substitutions.get(context.owner.index),
            let present(ident) = subs.get(base_bytes.to_vec()) {
            match *ident {
                TypeIdentity.Named(Pointee.Product(p)) => interfaces.Target.Product(p),
                TypeIdentity.Named(Pointee.Scalar(s)) => interfaces.Target.Scalar(s),
                TypeIdentity.Named(Pointee.Enumeration(e)) => interfaces.Target.Enumeration(e),
                _ => {
                    var arg_vals = List<ValueType?>()
                    var completes = true
                    for ai in arguments.children.begin..arguments.children.end {
                        let av = try expression(context, mut body, parsed.children[ai as usize], reachable && completes, false, false, none, false, false, true)
                        completes = completes && av.is_present()
                        arg_vals.push(av)
                    }
                    let m_sp = try name(bytes, parsed, node(parsed, child(parsed, callee, 2u32)))
                    let res = if !completes { none }
                        else if m_sp.as_slice() == b"eq" || m_sp.as_slice() == b"ne" { present(ValueType.Concrete(Scalar.Bool)) }
                        else if (m_sp.as_slice() == b"key_view" || m_sp.as_slice() == b"clone") && !arg_vals.is_empty() { arg_vals[0usize] }
                        else { present(ValueType.Concrete(Scalar.Unit)) }
                    let bnd = if (m_sp.as_slice() == b"eq" || m_sp.as_slice() == b"ne") && arguments.children.end - arguments.children.begin == 2u32 {
                        let eq_flag = if m_sp.as_slice() == b"eq" { 1u8 } else { 0u8 }
                        present(Binding.Ext(24u8, eq_flag, child(parsed, arguments, 0u32), child(parsed, arguments, 1u32), NodeId(0u32)))
                    } else if (m_sp.as_slice() == b"key_view" || m_sp.as_slice() == b"clone") && arguments.children.end - arguments.children.begin == 1u32 {
                        present(Binding.Ext(3u8, 0u8, child(parsed, arguments, 0u32), NodeId(0u32), NodeId(0u32)))
                    } else { present(Binding.Ext(20u8, 0u8, NodeId(0u32), NodeId(0u32), NodeId(0u32))) }
                    if body.propagating, let present(decl_err) = context.declared_error() {
                        try body.add_effect(decl_err, item.span)
                    }
                    body.record(id, Fact(res, bnd, none))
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
            match context.type_arguments[ti] {
                GenericArgument.Named(Pointee.Product(p)) => interfaces.Target.Product(p),
                GenericArgument.Named(Pointee.Scalar(s)) => interfaces.Target.Scalar(s),
                GenericArgument.Named(Pointee.Enumeration(e)) => interfaces.Target.Enumeration(e),
                _ => {
                    let m_sp = try name(bytes, parsed, node(parsed, child(parsed, callee, 2u32)))
                    var arg_vals = List<ValueType?>()
                    var completes = true
                    for ai in arguments.children.begin..arguments.children.end {
                        let av = try expression(context, mut body, parsed.children[ai as usize], reachable && completes, false, false, none, false, false, true)
                        completes = completes && av.is_present()
                        arg_vals.push(av)
                    }
                    let res = if !completes { none }
                        else if m_sp.as_slice() == b"eq" || m_sp.as_slice() == b"ne" { present(ValueType.Concrete(Scalar.Bool)) }
                        else if (m_sp.as_slice() == b"key_view" || m_sp.as_slice() == b"clone") && !arg_vals.is_empty() { arg_vals[0usize] }
                        else { present(ValueType.Concrete(Scalar.Unit)) }
                    let bnd = if (m_sp.as_slice() == b"eq" || m_sp.as_slice() == b"ne") && arguments.children.end - arguments.children.begin == 2u32 {
                        let eq_flag = if m_sp.as_slice() == b"eq" { 1u8 } else { 0u8 }
                        present(Binding.Ext(24u8, eq_flag, child(parsed, arguments, 0u32), child(parsed, arguments, 1u32), NodeId(0u32)))
                    } else if (m_sp.as_slice() == b"key_view" || m_sp.as_slice() == b"clone") && arguments.children.end - arguments.children.begin == 1u32 {
                        present(Binding.Ext(3u8, 0u8, child(parsed, arguments, 0u32), NodeId(0u32), NodeId(0u32)))
                    } else { present(Binding.Ext(20u8, 0u8, NodeId(0u32), NodeId(0u32), NodeId(0u32))) }
                    if body.propagating, let present(decl_err) = context.declared_error() {
                        try body.add_effect(decl_err, item.span)
                    }
                    body.record(id, Fact(res, bnd, none))
                    return DirectCallTarget.Checked(res)
                }
            }
        } else if let present(scalar) = primitive_scalar(base_bytes) {
            interfaces.Target.Scalar(scalar)
        } else if let present(NominalType.Product(product)) = try visible_nominal(context, scope,
            try name(bytes, parsed, base), base.span) {
            interfaces.Target.Product(product)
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
        else if method.as_slice() == b"key_view" && arguments.children.end - arguments.children.begin == 1u32 {
            let a0 = child(parsed, arguments, 0u32)
            let av = try expression(context, mut body, a0, reachable, false, false, none, false, false, true)
            body.record(id, Fact(av, present(Binding.Ext(15u8, 4u8, a0, NodeId(0u32), NodeId(0u32))), none))
            return DirectCallTarget.Checked(av)
        } else if (method.as_slice() == b"eq" || method.as_slice() == b"ne") && arguments.children.end - arguments.children.begin == 2u32 {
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
            throw unsupported(callee.span)
        }
        FunctionId(method.module_index, index)
    } else if let present(method) = try static_method_path(context, body, callee) {
        let present(index) = context.declarations[method.module_index].definition_ids[method.index] else {
            throw CheckError(CheckPhase.Feature, callee.span, "native generic methods require explicit type arguments")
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
        let nominal = if body.required_constant { none }
            else { try constructor_target(context, module_index, identifier, callee.span) }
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
                        if annotation.kind.is(NodeKind.TypePointer) {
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
                                }
                            }
                        }
                    }
                    if a0n.kind.is(NodeKind.Name),
                        let success(a0sp) = take capture name(bytes, parsed, a0n),
                        let present(a0res) = context.resolve(body, a0sp),
                        let present(ValueType.Product(p) | ValueType.ReadProduct(p)) = a0res.scalar {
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
        let construction = if inferred_product.is_present() { inferred_product } else { nominal }
        if custom.is_none(), let present(product) = try generated_constructor(context, construction, callee.span, expected_value) {
            let state = read context.layouts[product.module_index][product.index]
            let fields = read state.fields
            var backing = SliceBacking.Static
            if arguments.children.end - arguments.children.begin != fields.len() as u32 {
                throw CheckError(CheckPhase.Type, item.span, "constructor argument count does not match its fields")
            }
            let accessible = inside_module(context.sources, context.owner.module_index, product.module_index)
            var completes = true
            for field_index in 0usize..fields.len() {
                let field = read fields[field_index]
                if !accessible && !field.exported {
                    throw CheckError(CheckPhase.Name, callee.span, "constructor has a private product field")
                }
                let argument = child(parsed, arguments, field_index as u32)
                let span = node(parsed, argument).span
            if let FieldType.ErasedMutWrite(sink_id, _) = field.field_type {
                var operand = ungroup(parsed, argument)
                let outer = node(parsed, operand)
                if outer.kind.is(NodeKind.Unary) { operand = ungroup(parsed, child(parsed, outer, 0u32)) }
                let present(place) = try checked_place(context, mut body, operand) else { throw unsupported(span) }
                if place.borrowed_field || !place.path.root.parameter || !place.path.fields.is_empty() { throw unsupported(span) }
                let param_idx = place.path.root.index
                let parameter = context.declarations[context.owner.module_index].functions[context.owner.index].parameters[param_idx]
                let DataType.ProductPlace(writer_prod) = parameter else { throw unsupported(span) }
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
            if let FieldType.RegionMutProduct(target, _) = field.field_type {
                completes = (try call_argument(context, mut body, argument, reachable && completes,
                    DataType.ProductPlace(target))) && completes
                var operand = ungroup(parsed, argument)
                let outer = node(parsed, operand)
                if outer.kind.is(NodeKind.Unary) { operand = ungroup(parsed, child(parsed, outer, 0u32)) }
                let present(place) = try checked_place(context, mut body, operand) else { throw unsupported(span) }
                if place.borrowed_field || !place.path.root.parameter { throw unsupported(span) }
                let parameter = context.declarations[context.owner.module_index].functions[context.owner.index].parameters[place.path.root.index]
                let DataType.ProductPlace(_) = parameter else { throw unsupported(span) }
                let present(common) = backing.common(SliceBacking.Parameter(place.path.root.index)) else { throw unsupported(span) }
                backing = common
                continue
            }
            if let FieldType.RegionReadProduct(target, _) = field.field_type {
                completes = (try call_argument(context, mut body, argument, reachable && completes,
                    DataType.ReadProductPlace(target))) && completes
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
                let actual = if owner.interface_defaults.contains_key(context.owner.index) &&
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
                if state.region_field.is_present(), let FieldType.RegionSlice(_, _) = field.field_type {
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
                } else if let FieldType.RegionText(_) = field.field_type {
                    if let present(value) = actual {
                        let origin = match value {
                            ValueType.StaticText => SliceBacking.Static,
                            ValueType.NamedText(source) => SliceBacking.Parameter(source),
                            ValueType.BorrowedText => SliceBacking.Anonymous,
                            _ => throw CheckError(CheckPhase.Type, span, "expected a readonly text view")
                        }
                        let present(common) = backing.common(origin) else {
                            throw CheckError(CheckPhase.Region, span, "regional product fields require compatible backing storage")
                        }
                        backing = common
                    }
                } else if !coerce_placeholder_value(context, mut body, argument, actual, expected) {
                    try require_type(mut body, actual, expected, span)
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
        if callee.kind.is(NodeKind.Name) && identifier.as_slice() == b"stable_sort_by" &&
            arguments.children.end - arguments.children.begin == 2u32 {
            let a0 = child(parsed, arguments, 0u32)
            let a1 = child(parsed, arguments, 1u32)
            let av = try expression(context, mut body, a0, reachable, false, false, none, false, false, true)
            let cl_node = node(parsed, ungroup(parsed, a1))
            if av.is_present(), cl_node.kind.is(NodeKind.Closure) {
                var known_elem: Pointee? = if let present(actual_s) = av, let present((se, _)) = actual_s.slice() {
                    match se {
                        SliceElement.Byte => present(Pointee.Scalar(Scalar.U8)),
                        SliceElement.Scalar(s) => present(Pointee.Scalar(s)),
                        SliceElement.Product(p) => present(Pointee.Product(p)),
                        SliceElement.Enumeration(e) => present(Pointee.Enumeration(e)),
                        _ => none
                    }
                } else { none }
                if known_elem.is_none(), let present(subs) = context.declarations[context.owner.module_index].member_substitutions.get(context.owner.index),
                    cl_node.children.end - cl_node.children.begin == 3u32 {
                    let cl_in = node(parsed, child(parsed, cl_node, 0u32))
                    if cl_in.children.end > cl_in.children.begin {
                        let p0 = node(parsed, child(parsed, cl_in, 0u32))
                        if p0.children.end - p0.children.begin == 2u32 {
                            let ann0 = node(parsed, child(parsed, p0, 1u32))
                            let ann_sp = read bytes[ann0.span.begin as usize..ann0.span.end as usize]
                            if let present(found_sub) = subs.get(ann_sp.to_vec()),
                                let TypeIdentity.Named(Pointee.Scalar(sc)) = *found_sub {
                                known_elem = present(Pointee.Scalar(sc))
                            }
                        }
                    }
                }
                if known_elem.is_present() {
                    let res = try check_sort_call(context, mut body, id, a1, known_elem, none, false, reachable)
                    return DirectCallTarget.Checked(res)
                }
            }
            let res = if av.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            body.record(id, Fact(res, none, none))
            return DirectCallTarget.Checked(res)
        }
        let declaration = if let present(target) = custom { target }
            else { try function_target(context, module_index, identifier, callee.span) }
        let present(index) = context.declarations[declaration.module_index].definition_ids[declaration.index] else {
            let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
            if let present(signature) = header.generics.as_view(), signature.implicit_read, !body.required_constant {
                let value = try specialize_read_call(context, mut body, NodeId(id.index), declaration, signature,
                    arguments, reachable, mark, capturing)
                body.record(id, Fact(value, none, none))
                return DirectCallTarget.Checked(value)
            }
            if let present(signature) = header.generics.as_view(), !body.required_constant {
                for parameter in signature.parameters.as_slice() {
                    let infer = match (parameter, signature.result) {
                        (GenericType.Parameter(_) | GenericType.ReadParameter(_) | GenericType.MutParameter(_) |
                            GenericType.Outcome(_, _) | GenericType.DirectCallback(_, _) | GenericType.RefCellParameter(_, _) |
                            GenericType.PointerParameter(_, _) | GenericType.DependentProduct(_, _) | GenericType.MutDependentProduct(_, _), _) => true,
                        _ => false
                    }
                    if infer {
                        let value = try specialize_typed_call(context, mut body, NodeId(id.index), declaration,
                            signature, none, arguments, reachable, mark, capturing, projecting, expected_value)
                        body.record(id, Fact(value, none, none))
                        return DirectCallTarget.Checked(value)
                    }
                }
            }
            throw CheckError(CheckPhase.Feature, callee.span, "native generic calls require explicit scalar type arguments")
        }
        FunctionId(declaration.module_index, index)
    }
    DirectCallTarget.Resolved(target)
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
    if definition_scope.is_present() {
        throw CheckError(CheckPhase.Feature, path.span, "unsupported definition-site macro reference")
    }
    if let present((root, identity)) = take try type_query(context, path), unshadowed_core(context, body, root) {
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
            (ValueType.StaticText, Binding.TypeName(target))
        }
        let result = present(value)
        body.record(id, Fact(result, present(binding), none))
        return result
    }
    if let present(bits) = try object_layout(context, body, callee, arguments) {
        if arguments.children.end - arguments.children.begin == 1u32 {
            let _ = try expression(context, mut body, child(parsed, arguments, 0u32), reachable, false, false, none, false, false, true)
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
    if body.required_constant {
        throw CheckError(CheckPhase.Feature, callee.span, "unsupported expression in native required constant")
    }
    let types = node(parsed, child(parsed, callee, 1u32))
    let generic_product_origin = {
        let scope = context.owner.module_index
        var m_idx = scope
        var id_node = path
        var ok = true
        if path.kind.is(NodeKind.Field) {
            match capture module_target(context, body, node(parsed, child(parsed, path, 0u32)), path.span) {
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
        let scope = context.owner.module_index
        let expected_matching = if let present(ValueType.Product(ep)) = expected_value,
            let present(app) = context.declarations[ep.module_index].products[ep.index].application.as_view(),
            app.origin.is(origin) { present(ep) } else { none }
        let product = if let present(ep) = expected_matching { ep } else {
            let present(product_ref) = context.declarations[scope].product_applications.get(callee.span.begin) else {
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
                try require_type(mut body, actual, expected, node(parsed, arg).span)
            }
            completes = completes && actual.is_present()
        }
        let result = if completes { present(ValueType.Product(product)) } else { none }
        body.record(id, Fact(result, present(Binding.Construct(product)), none))
        return result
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
    let result_source = signature.result_source
    let source = if method && (result_source.is_none() || result_source == present(0usize)) {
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

fn check_direct_arguments<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    target: FunctionId, arguments: SyntaxNode, first: usize, value_receiver: bool, reachable: bool,
    mark: usize, capturing: bool, scoped_argument: bool, span: Span, callee_span: Span): (ValueType?, Binding) throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let signature = read context.declarations[target.module_index].functions[target.index]
    let mutable_result = if signature.result_source.is_present(), let DataType.ProductPlace(_) = signature.result {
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
    let supplied = (arguments.children.end - arguments.children.begin) as usize + first
    let required = if let present(defaults) = signature.defaults { defaults.first_parameter } else { signature.parameters.len() }
    if supplied < required || (!variadic && supplied > signature.parameters.len()) {
        throw CheckError(CheckPhase.Type, span, "function argument count does not match its parameters")
    }
    var completes = true
    var format_slot = 0usize
    let target_params = read context.declarations[target.module_index].parameters[context.declarations[target.module_index].parameter_owners[target.index]]
    for index in first..supplied {
        let argument = child(parsed, arguments, (index - first) as u32)
        let span = node(parsed, argument).span
        let param_index = if node(parsed, argument).kind.is(NodeKind.NamedArgument) {
            let nnode = node(parsed, child(parsed, node(parsed, argument), 0u32))
            if let present(slot) = target_params.get(try name(bytes, parsed, nnode)) { *slot } else { index }
        } else { index }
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
                try require_type(mut body, actual, expected, node(parsed, element).span)
                evaluated = evaluated && actual.is_present()
            }
            let tracked = if scoped {
                let backing = SliceBacking.Temporary(literal.index)
                let DataType.RegionProduct(descriptor, _) = result_type else { throw unsupported(span) }
                result_type = DataType.RegionProduct(descriptor, backing)
                ValueType.TrackedSlice(SliceElement.Product(product), backing)
            } else { ValueType.BorrowedProducts(product) }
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
        completes = (try call_argument(context, mut body, argument, reachable && completes, parameter, scoped_bytes)) && completes
        if parameter.is_receiver_borrow() && result_type.region_parameter() == present(param_index) {
            let backing = try read_argument_backing(context, body, argument, span)
            let present(resolved) = result_type.with_backing(backing) else { throw unsupported(span) }
            result_type = resolved
        }
    }
    if reachable && completes { try body.exclusive_loans.check_activation(mark, callee_span) }
    body.exclusive_loans.release_to(mark)
    if mutable_result && reachable && completes {
        let argument = node(parsed, ungroup(parsed, child(parsed, arguments, 0u32)))
        if !argument.kind.is(NodeKind.Unary) { throw unsupported(argument.span) }
        let access = try operator_span(parsed, argument)
        if read bytes[access.begin as usize..access.end as usize] != b"mut" { throw unsupported(access) }
        let operand = ungroup(parsed, child(parsed, argument, 0u32))
        let present(place) = try checked_place(context, mut body, operand) else { throw unsupported(argument.span) }
        if !place.path.fields.is_empty() || (!place.path.root.parameter && body.receiver_loan_locals.contains(place.path.root.index)) {
            throw unsupported(argument.span)
        }
        try loan_place(mut body, place, operand, operand, argument.span, reachable, LoanMode.Exclusive, false)
    }
    let binding = if let present(error) = signature.error {
        if capturing {
            let ok = if let present(p) = signature.result.effect_payload() { p }
                else if signature.result.is_scalar(Scalar.Never) { EffectPayload.Scalar(Scalar.Never) }
                else { throw unsupported(span) }
            let err = if let present(p) = error.effect_payload() { p }
                else { throw unsupported(span) }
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
        var res_val = if is_ctor, let DataType.ProductPlace(_) = result_type {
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
