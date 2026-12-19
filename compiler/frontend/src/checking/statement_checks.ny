import alloc.hash_map.Set
import alloc.vec.List
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, EffectPayload, OutcomeType, Pointee, PointerAccess, Scalar, SliceBacking, SliceElement }
import super.super.{ Binding, Body, CheckError, CheckPhase, CheckReason, ConstantType, ReportedError, Context, Fact, FunctionId, GenericArgument, IndirectEffect, Local, NominalType, ProductDemand, SourceFile, SpecializedEffect, ValueType, annotation_nominal, cell_result_match, checked_fact, checked_place, child, constant_target, constructor_field, consuming_operand, declared_module, expression, finish_expression, function_target, has_generic_extension_member, module_target, name, node, operator_span, optional_cell_deref, place_key, receiver_loan_initializer, require_cell_result_source, require_type, scalar_array_annotation, signature_type, source_file, tagged_expression, ungroup }
import super.super.syntax_access.unsupported_reason
import super.super.interface_solving.interfaces
import super.patterns.store_patterns.{ bind_copy_tuple_pattern, is_mut_borrow_expr, pattern_variant }
import super.patterns.variant_matching.{ bind_variant_payload, optional_pattern }
import super.patterns.branch_joining.{ coerce_placeholder_value }
import super.loans.{ LoanMode, PlacePath, PlaceRoot }
import super.places.{ loan_place, safe_view_operand, static_aggregate_target }
import super.value_checks.is_immutable_static_decl
import super.body_checking.export_body_detail
import super.receiver_calls.deref_support.{ require_index_deref_mut }
import super.super.assembly
import super.erasure.{ erased_argument, store_erased_shape }
import super.store_support.{ is_mutable_slice_value, require_value_type, store_deref_info, store_enum_id, store_index_info, store_is_bytes, store_product_id, store_scalar, store_to_data_type, store_tuple_components, store_unify, store_unwrap_view, store_value_type, value_is_non_scalar, value_is_owned, value_scalar }

fn assembly_accepts_value<region r>(read context: Context<region r>, mut body: Body, class: assembly.RegisterClass, value: ValueType, span: Span): Unit throws CheckError {
    match value {
        ValueType.DoublePointer(_, _) | ValueType.ByteSlicePointer(_) => {
            if let assembly.RegisterClass.GeneralByte = class {
                throw CheckError(CheckPhase.Assembly, span, "operand type is not supported by the native assembly register class")
            }
        },
        ValueType.Concrete(scalar) => {
            if !class.accepts_scalar(scalar) {
                throw CheckError(CheckPhase.Assembly, span, "operand type is not supported by the native assembly register class")
            }
        },
        ValueType.Integer(_) => {
            if let present(scalar) = body.integers.known(value) {
                if !class.accepts_scalar(scalar) {
                    throw CheckError(CheckPhase.Assembly, span, "operand type is not supported by the native assembly register class")
                }
            } else {
                let default_scalar = if let assembly.RegisterClass.GeneralByte = class { Scalar.U8 } else { Scalar.I32 }
                try require_type(context.types.store, mut body, present(value), ValueType.Concrete(default_scalar), span)
            }
        },
        ValueType.Store(tid) => {
            if context.types.store.is_pointer(tid) {
                if let assembly.RegisterClass.GeneralByte = class {
                    throw CheckError(CheckPhase.Assembly, span, "operand type is not supported by the native assembly register class")
                }
            } else if let present(scalar) = store_scalar(tid) {
                if !class.accepts_scalar(scalar) {
                    throw CheckError(CheckPhase.Assembly, span, "operand type is not supported by the native assembly register class")
                }
            } else {
                throw CheckError(CheckPhase.Assembly, span, "operand type is not supported by the native assembly register class")
            }
        },
        _ => {
            throw CheckError(CheckPhase.Assembly, span, "operand type is not supported by the native assembly register class")
        }
    }
}

internal fn statement_expression<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    id: NodeId, reachable: bool, byte_view: bool, expected_value: ValueType?): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    var binding: Binding? = none
    let scalar = match item.kind {
        NodeKind.Unsafe => {
            let outer = body.unsafe_context
            body.unsafe_context = true
            let value = try expression(context, mut body, child(parsed, item, 0), reachable, byte_view, false, expected_value)
            body.unsafe_context = outer
            value
        },
        NodeKind.Assembly => {
            if !body.unsafe_context {
                throw CheckError(CheckPhase.Unsafe, item.span, "operation requires an unsafe block or unsafe function")
            }
            if body.required_constant { throw unsupported_reason(item.span, CheckReason.UnsupportedRequiredConstant) }
            if context.owner.index >= context.declarations[context.owner.module_index].functions.len() {
                throw unsupported_reason(item.span, CheckReason.UnsupportedStatementOwner)
            }
            let owner_declaration = context.declarations[context.owner.module_index].functions[context.owner.index].declaration
            let features = super.super.declaration.source_items.function_target_features(
                context.source.bytes.as_slice(), context.source.syntax, node(context.source.syntax, owner_declaration))
            let spec = try assembly.describe_checked(context.source, item, features, context.types.store.target())
            var destinations = Set<usize>()
            for out_idx in 0usize..spec.outputs.len() {
                let output_id = spec.outputs[out_idx].0
                let class = spec.output_classes[out_idx]
                let place = node(parsed, output_id)
                if place.kind.is(NodeKind.AssemblyDiscard) { continue }
                let place_inner = node(parsed, ungroup(parsed, output_id))
                if place_inner.kind.is(NodeKind.Name) {
                    let identifier = try name(bytes, parsed, place_inner)
                    let present(destination) = context.resolve(body, identifier) else {
                        throw CheckError(CheckPhase.Name, place.span, "unresolved assembly output")
                    }
                    let (is_param, slot) = match destination.binding {
                        Binding.Local(s) => (false, s),
                        Binding.Parameter(s) => (true, s),
                        _ => { throw unsupported_reason(place.span, CheckReason.Assembly) }
                    }
                    let empty = [0usize; 0]
                    if !destination.writable { throw CheckError(CheckPhase.Type, place.span, "assembly output requires a writable local") }
                    if !is_param && !destinations.insert(slot) {
                        throw CheckError(CheckPhase.Type, place.span, "assembly outputs require distinct local destinations")
                    }
                    let present(output) = destination.scalar else { throw unsupported_reason(place.span, CheckReason.Assembly) }
                    try assembly_accepts_value(context, mut body, class, output, item.span)
                    body.record(output_id, Fact(present(output), present(destination.binding), none))
                } else if let present(checked) = try checked_place(context, mut body, output_id) {
                    if checked.read_only || !checked.target.writable {
                        throw CheckError(CheckPhase.Type, place.span, "assembly output requires a writable place")
                    }
                    let present(output) = checked.target.scalar else { throw unsupported_reason(place.span, CheckReason.Assembly) }
                    try assembly_accepts_value(context, mut body, class, output, item.span)
                    body.record(output_id, Fact(present(output), present(checked.target.binding), none))
                } else {
                    let value = try expression(context, mut body, output_id, reachable)
                    if let present(output) = value {
                        try assembly_accepts_value(context, mut body, class, output, item.span)
                    }
                }
            }
            var completes = true
            for in_idx in 0usize..spec.inputs.len() {
                let input = spec.inputs[in_idx].0
                let class = spec.input_classes[in_idx]
                let value = try expression(context, mut body, input, reachable && completes)
                if let present(value) = value {
                    try assembly_accepts_value(context, mut body, class, value, item.span)
                } else { completes = false }
            }
            for const_id in spec.constants.as_slice() {
                // A runtime local is not a required constant, as the seed's constant evaluator reports.
                let const_inner = node(parsed, ungroup(parsed, const_id))
                if const_inner.kind.is(NodeKind.Name), let success(local_name) = take capture name(bytes, parsed, const_inner),
                    context.resolve(body, local_name).is_present() {
                    throw CheckError(CheckPhase.Type, const_inner.span, "unsupported operation in required constant integer/scalar expression")
                }
                let outer_const = body.required_constant
                body.required_constant = true
                let value = try expression(context, mut body, const_id, reachable && completes)
                body.required_constant = outer_const
                if let present(value) = value {
                    if let ValueType.Integer(_) = value {
                        let resolved = body.integers.known(value).or(Scalar.I32)
                        try require_type(context.types.store, mut body, present(value), ValueType.Concrete(resolved), node(parsed, const_id).span)
                    } else if value_is_non_scalar(context, value) {
                        throw CheckError(CheckPhase.Type, node(parsed, const_id).span, "assembly const operand requires a scalar constant")
                    }
                } else { completes = false }
            }
            for sym_id in spec.symbols.as_slice() {
                let sym_node = node(parsed, ungroup(parsed, sym_id))
                if sym_node.kind.is(NodeKind.Field) {
                    let scope = try module_target(context, body, node(parsed, child(parsed, sym_node, 0u32)), sym_node.span)
                    let member = node(parsed, child(parsed, sym_node, 1u32))
                    let spelling = try name(bytes, parsed, member)
                    if (try constant_target(context, scope, spelling, sym_node.span)).is_none() {
                        let _ = try function_target(context, scope, spelling, sym_node.span)
                    }
                } else if sym_node.kind.is(NodeKind.Name) {
                    let spelling = try name(bytes, parsed, sym_node)
                    if (try constant_target(context, context.owner.module_index, spelling, sym_node.span)).is_none() {
                        let _ = try function_target(context, context.owner.module_index, spelling, sym_node.span)
                    }
                } else {
                    throw CheckError(CheckPhase.Name, sym_node.span, "assembly sym requires a resolved function or static symbol")
                }
            }
            if completes && !spec.noreturn && !spec.naked { present(ValueType.Concrete(Scalar.Unit)) } else { none }
        },
        NodeKind.Assign => { return try check_assignment(context, mut body, item, id, reachable, byte_view) },
        NodeKind.Return => {
            if body.required_constant { throw unsupported_reason(item.span, CheckReason.UnsupportedRequiredConstant) }
            if context.owner.index >= context.declarations[context.owner.module_index].functions.len() {
                throw unsupported_reason(item.span, CheckReason.UnsupportedStatementOwner)
            }
            let signature = read context.declarations[context.owner.module_index].functions[context.owner.index]
            if node(parsed, signature.declaration).kind.is(NodeKind.Constructor) {
                if item.children.begin != item.children.end {
                    throw CheckError(CheckPhase.Type, item.span, "a constructor cannot return a value")
                }
                body.record(id, Fact(none, none, none))
                return none
            }
            let expected = context.declared_result()
            let cell_source = if let present(source) = signature.result_source,
                let present((_, cell_access)) = context.types.store.optional_cell_of(signature.parameters[source]),
                let PointerAccess.Read = cell_access { present(source) } else { none }
            let outer_match = body.cell_return_match
            let actual = if item.children.begin == item.children.end {
                present(ValueType.Concrete(Scalar.Unit))
            } else {
                let operand = child(parsed, item, 0u32)
                if cell_source.is_present() { body.cell_return_match = cell_result_match(parsed, operand) }
                let ret_hint = if body.inferring_result { none } else { present(ValueType.from_result(context.types.store, expected)) }
                try expression(context, mut body, operand, reachable, context.types.store.is_static_bytes_data(expected),
                    false, ret_hint)
            }
            // While the result is being inferred the declared one is only a placeholder.
            if body.inferring_result && !body.checking_closure {
                if item.children.begin != item.children.end && body.inferred_return.is_none() { body.inferred_return = actual }
                body.cell_return_match = outer_match
                return none
            }
            if reachable && body.loop_isolation.is_none() && !body.inferring_result {
                if item.children.begin != item.children.end && !body.checking_closure {
                    try check_returned_borrows(context, body, child(parsed, item, 0u32), item.span)
                }
                let ret_expected = ValueType.from_result(context.types.store, expected)
                let ret_rewritten = if item.children.begin != item.children.end {
                    coerce_placeholder_value(context, mut body, child(parsed, item, 0u32), actual, ret_expected)
                } else { false }
                if !ret_rewritten { try require_value_type(context, mut body, actual, ret_expected, item.span) }
                if actual.is_present() {
                    if let present((_, place_access)) = context.types.store.product_place(expected), let PointerAccess.Read = place_access,
                        context.types.store.scalar_place(expected).is_none() && context.types.store.read_byte_product_of(expected).is_none() {
                        if let present(source) = cell_source {
                            try require_cell_result_source(parsed, body, child(parsed, item, 0u32), source)
                        }
                    }
                }
            }
            body.cell_return_match = outer_match
            none
        },
        NodeKind.Throw | NodeKind.Success | NodeKind.Failure | NodeKind.Present | NodeKind.None =>
            try tagged_expression(context, mut body, item, reachable, expected_value),
        NodeKind.Capture => {
            var operand = child(parsed, item, 0u32)
            while node(parsed, operand).kind.is(NodeKind.Group) {
                operand = child(parsed, node(parsed, operand), 0u32)
            }
            if node(parsed, operand).kind.is(NodeKind.Block) || node(parsed, operand).kind.is(NodeKind.Unsafe) {
                let outer = body.propagating
                let previous = body.effect
                let outer_unsafe = body.unsafe_context
                body.propagating = true
                body.effect = none
                let result = if node(parsed, operand).kind.is(NodeKind.Unsafe) {
                    body.unsafe_context = true
                    let inner = child(parsed, node(parsed, operand), 0u32)
                    let inner_res = try expression(context, mut body, inner, reachable)
                    body.record(operand, Fact(inner_res, none, none))
                    inner_res
                } else {
                    try expression(context, mut body, operand, reachable)
                }
                let captured_err = body.effect
                body.propagating = outer
                body.effect = previous
                body.unsafe_context = outer_unsafe
                let ok_p = match result {
                    present(ValueType.Concrete(s)) => EffectPayload.Value(nylon_types.CopyPayload.Scalar(s)),
                    present(ValueType.Product(p)) => EffectPayload.Value(nylon_types.CopyPayload.Product(p)),
                    present(ValueType.Enumeration(e)) => EffectPayload.Value(nylon_types.CopyPayload.Enumeration(e)),
                    present(ValueType.Optional(cp)) => cp.as_effect(true),
                    present(ValueType.Store(tid)) => if let present(ep) = context.types.store.effect_payload(DataType.Store(tid)) { ep } else { EffectPayload.Value(nylon_types.CopyPayload.Store(tid)) },
                    _ => EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.Unit))
                }
                let err_p = if let present(e) = captured_err, let present(p) = context.types.store.effect_payload(e) { p } else { EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.Unit)) }
                let outcome = present(ValueType.Outcome(OutcomeType(ok_p, err_p)))
                body.record(id, Fact(outcome, none, none))
                return outcome
            }
            if !node(parsed, operand).kind.is(NodeKind.Call) {
                let _ = try expression(context, mut body, child(parsed, item, 0u32), reachable)
                throw CheckError(CheckPhase.Effects, item.span, "try/capture requires a typed throwing expression")
            }
            let outer = body.propagating
            let previous = body.effect
            body.propagating = true
            body.effect = none
            let result = try expression(context, mut body, child(parsed, item, 0u32), reachable, false, false, none, true)
            let propagated = body.effect
            body.propagating = outer
            body.effect = previous
            if let present(effect) = propagated {
                if outer { try body.add_effect(effect, item.span) }
            }
            let present(call) = body.expressions[operand.index as usize - body.first] else { throw unsupported_reason(item.span, CheckReason.UnsupportedCaptureCall) }
            let captures = if let present(Binding.CaptureCall(_, _, _) | Binding.IndirectCall(IndirectEffect.Capture)) = call.binding {
                true
            } else if !body.specializations.is_empty() {
                let pending = read body.specializations[body.specializations.len() - 1usize]
                if let SpecializedEffect.Capture(_) = pending.effect { pending.call.index == operand.index }
                else { false }
            } else { false }
            if !captures {
                throw CheckError(CheckPhase.Effects, item.span, "try/capture requires a typed throwing expression")
            }
            result
        },
        NodeKind.Try => {
            let outer = body.propagating
            let previous = body.effect
            body.propagating = true
            body.effect = none
            let result = try expression(context, mut body, child(parsed, item, 0u32), reachable, byte_view, false, expected_value)
            let caught = body.effect
            if let present(effect) = caught {
                let declared = context.declared_error()
                if let present(error) = declared,
                    error.is(effect) || store_unify(context, mut body, ValueType.from_data(context.types.store, effect), ValueType.from_data(context.types.store, error)) {} else {
                    throw CheckError(CheckPhase.Effects, item.span, "propagated error must match the declared throws type")
                }
                body.propagating = outer
                body.effect = previous
                if outer { try body.add_effect(effect, item.span) }
                result
            } else if let present(ValueType.Outcome(outcome)) = result {
                let effect = context.types.store.effect_value_type(outcome.err)
                let declared = context.declared_error()
                if let present(error) = declared,
                    error.is(effect) || store_unify(context, mut body, ValueType.from_data(context.types.store, effect), ValueType.from_data(context.types.store, error)) {} else {
                    throw CheckError(CheckPhase.Effects, item.span, "propagated error must match the declared throws type")
                }
                body.propagating = outer
                body.effect = previous
                if outer { try body.add_effect(effect, item.span) }
                binding = present(Binding.UnwrapOutcome)
                present(ValueType.from_data(context.types.store, context.types.store.effect_value_type(outcome.ok)))
            } else if let present(ValueType.Store(tid)) = result,
                let present((ok_tid, err_tid)) = context.types.store.outcome_parts(tid) {
                let effect = store_to_data_type(context, err_tid)
                let declared = context.declared_error()
                if let present(error) = declared,
                    error.is(effect) || store_unify(context, mut body, ValueType.from_data(context.types.store, effect), ValueType.from_data(context.types.store, error)) {} else {
                    throw CheckError(CheckPhase.Effects, item.span, "propagated error must match the declared throws type")
                }
                body.propagating = outer
                body.effect = previous
                if outer { try body.add_effect(effect, item.span) }
                binding = present(Binding.UnwrapOutcome)
                present(store_value_type(context, ok_tid))
            } else {
                body.propagating = outer
                body.effect = previous
                throw CheckError(CheckPhase.Effects, item.span, "try/capture requires a typed throwing expression")
            }
        },
        NodeKind.Await => {
            if !body.asynchronous {
                throw CheckError(CheckPhase.Type, item.span, "`await` is only valid inside an async function body")
            }
            let operand = child(parsed, item, 0u32)
            let actual = try consuming_operand(context, mut body, operand, reachable, none)
            let fut_opt = match actual {
                present(ValueType.Product(p)) => present(p),
                present(ValueType.Store(tid)) => store_product_id(context, tid),
                _ => none
            }
            let present(fut_id) = fut_opt else {
                throw CheckError(CheckPhase.Type, node(parsed, operand).span, "await requires a Future value")
            }
            let target: (FunctionId, DataType)? = if let present(info) = context.declarations[fut_id.module_index].coroutines.get(fut_id.index) {
                present((info.0, info.2))
            } else if let present(method) = context.declarations[fut_id.module_index].inherent_methods.get((0u8, fut_id.index, b"poll".to_vec())),
                let present(fn_idx) = context.declarations[method.module_index].definition_ids[method.index] {
                let poll_fn = FunctionId(method.module_index, fn_idx)
                let sig = read context.declarations[method.module_index].functions[fn_idx]
                if (sig.parameters.len() == 1usize || sig.parameters.len() == 2usize) &&
                    sig.parameters[0usize].is(context.types.store.place(Pointee.Product(fut_id), PointerAccess.Mut)) {
                    if let present(poll_enum) = context.types.store.enumeration_of(sig.result) {
                        let enum_def = read context.declarations[poll_enum.module_index].enumerations[poll_enum.index]
                        if enum_def.variants.len() == 2usize && enum_def.variants[0usize].types.len() == 1usize &&
                            enum_def.variants[1usize].types.is_empty() {
                            present((poll_fn, enum_def.variants[0usize].types[0usize]))
                        } else { none }
                    } else if context.types.store.is_sum(sig.result.id()) {
                        let sum = read context.types.store.product(sig.result.id())
                        if sum.variants.len() == 2usize && sum.variants[0usize].fields.len() == 1usize &&
                            sum.variants[1usize].fields.is_empty() {
                            present((poll_fn, DataType.Store(sum.fields[sum.variants[0usize].fields[0usize] as usize].ty)))
                        } else { none }
                    } else { none }
                } else { none }
            } else if let present(core_root) = context.libraries.get(b"core".to_vec()),
                let present(fut_mod) = declared_module(context.sources, *core_root, b"future".to_vec()),
                let present(nominal) = context.declarations[fut_mod.index].type_names.get(b"Future".to_vec()),
                let NominalType.Interface(contract) = *nominal,
                let success(poll_fn) = capture context.declarations[contract.module_index].interfaces.select(
                    contract.index, interfaces.Target.Product(fut_id), List<Pointee>(), b"poll".to_vec(), item.span) {
                let sig = read context.declarations[poll_fn.module_index].functions[poll_fn.index]
                if sig.parameters.len() == 1usize || sig.parameters.len() == 2usize {
                    if let present(poll_enum) = context.types.store.enumeration_of(sig.result) {
                        let enum_def = read context.declarations[poll_enum.module_index].enumerations[poll_enum.index]
                        if enum_def.variants.len() == 2usize && enum_def.variants[0usize].types.len() == 1usize &&
                            enum_def.variants[1usize].types.is_empty() {
                            present((poll_fn, enum_def.variants[0usize].types[0usize]))
                        } else { none }
                    } else if context.types.store.is_sum(sig.result.id()) {
                        let sum = read context.types.store.product(sig.result.id())
                        if sum.variants.len() == 2usize && sum.variants[0usize].fields.len() == 1usize &&
                            sum.variants[1usize].fields.is_empty() {
                            present((poll_fn, DataType.Store(sum.fields[sum.variants[0usize].fields[0usize] as usize].ty)))
                        } else { none }
                    } else { none }
                } else { none }
            } else {
                if has_generic_extension_member(context.types.store, context.sources, context.declarations,
                    context.package_mounts, context.libraries, fut_id, b"poll".to_vec(), false) {
                    body.product_demand = present(ProductDemand.GenericMethod(fut_id, b"poll".to_vec(), item.span))
                }
                none
            }
            let present((poll_fn, output_ty)) = target else { throw unsupported_reason(item.span, CheckReason.UnsupportedAwaitTarget) }
            if let present(akind) = context.declarations[context.owner.module_index].async_functions.get(context.owner.index),
                let super.super.AsyncKind.Poll(self_coro, _, _, _, _) = *akind,
                self_coro.is(fut_id) {
                throw CheckError(CheckPhase.Type, node(parsed, operand).span, "recursive async future cycle")
            }
            binding = present(Binding.Await(poll_fn, fut_id))
            present(ValueType.from_data(context.types.store, output_ty))
        },
        _ => { throw unsupported_reason(item.span, CheckReason.UnsupportedStatement) }
    }
    finish_expression(mut body, id, scalar, binding, byte_view)
}


// A local view has its own loan identity even when its storage is shared
// with its parent. Reborrowing suspends access through the parent only.
fn bind_scalar_alias<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    pattern: SyntaxNode, initializer: NodeId, slot: usize, reachable: bool): bool throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let view = node(parsed, initializer)
    let transfer = view.kind.is(NodeKind.Name)
    if !transfer && !view.kind.is(NodeKind.Unary) { return false }
    let access = if transfer { b"" } else {
        let op = try operator_span(parsed, view)
        read bytes[op.begin as usize..op.end as usize]
    }
    if !transfer && access != b"mut" && access != b"read" { return false }
    let operand = if transfer { initializer } else { ungroup(parsed, child(parsed, view, 0u32)) }
    let place = node(parsed, operand)
    let reborrow = place.kind.is(NodeKind.Unary)
    let base = if reborrow {
        let deref = try operator_span(parsed, place)
        if read bytes[deref.begin as usize..deref.end as usize] != b"*" { return false }
        ungroup(parsed, child(parsed, place, 0u32))
    } else { operand }
    let root = node(parsed, base)
    let entry = if root.kind.is(NodeKind.Name) {
        let present(found) = context.resolve(body, try name(bytes, parsed, root)) else { return false }
        found
    } else if !transfer && !reborrow && root.kind.is(NodeKind.Field) {
        let present(place) = try checked_place(context, mut body, base) else { return false }
        let present(ValueType.Concrete(_)) = place.target.scalar else { return false }
        let mode = if access == b"mut" { LoanMode.Exclusive } else { LoanMode.Shared }
        try loan_place(mut body, place, initializer, base, root.span, reachable, mode, false)
        if !place.path.root.parameter { let _ = body.addressed_locals.insert(place.path.root.index + 0usize) }
        place.target
    } else { return false }
    let present(ValueType.Integer(_) | ValueType.Concrete(_)) = entry.scalar else { return false }
    let exclusive = if transfer { entry.writable } else { access == b"mut" }
    let mode = if exclusive { LoanMode.Exclusive } else { LoanMode.Shared }
    if root.kind.is(NodeKind.Name) {
        let lender = match entry.binding {
            Binding.Local(index) => if reborrow || transfer { return false } else { index },
            Binding.MutableAlias(index) => if reborrow || transfer { index } else { return false },
            _ => { return false }
        }
        if exclusive && !entry.writable {
            throw CheckError(CheckPhase.Ownership, place.span, "mut view requires a mutable place")
        }
        if transfer {
            if exclusive { let _ = body.taken_places.insert((false, lender)) }
            let transfer_binding = if exclusive { Binding.TakeLocal(lender) } else { Binding.MutableAlias(lender) }
            body.record(initializer, Fact(entry.scalar, present(transfer_binding), none))
        } else {
            let _ = body.addressed_locals.insert(lender + 0usize)
            body.record(base, Fact(entry.scalar, present(Binding.Local(lender)), none))
            if reborrow { body.record(operand, Fact(entry.scalar, none, none)) }
        }
    }
    if !transfer {
        let ty = if exclusive, let present(ValueType.Concrete(s)) = entry.scalar {
            present(ValueType.ScalarView(s, true))
        } else { entry.scalar }
        body.record(initializer, Fact(ty, present(Binding.BorrowReceiver(base)), none))
    }
    let identifier = try name(bytes, parsed, pattern)
    body.bind_local(take identifier, Local(entry.scalar, Binding.MutableAlias(slot), exclusive))
    body.record(id, Fact(present(ValueType.Concrete(Scalar.Unit)), present(Binding.Local(slot)), none))
    true
}

// A binding annotation in a specialized generic body may name the body's type parameters
// (`let empty: T? = none`), which signature resolution alone cannot see.
fn binding_annotation_type<region r>(read context: Context<region r>, syntax: SyntaxNode): DataType throws CheckError {
    let resolved = capture signature_type(context.types.store, context.sources, context.declarations, context.layouts, context.mounts,
        context.libraries, context.owner.module_index, syntax, true, false, false, true)
    match resolved {
        success(v) => v,
        failure(error) => {
            let has_generic_context = !context.type_arguments.is_empty() ||
                context.declarations[context.owner.module_index].member_substitutions.contains_key(context.owner.index)
            var generic_ty: DataType? = none
            if has_generic_context,
                let success(GenericArgument.Store(tid)) = capture super.super.generics.specialization.call_arguments.generic_call_argument(context, syntax) {
                let candidate = ValueType.from_data(context.types.store, DataType.Store(tid))
                let bogus_fallback = syntax.kind.is(NodeKind.TypeApply) &&
                    if let ValueType.Concrete(Scalar.U8) = candidate { true } else { false }
                if !bogus_fallback { generic_ty = present(DataType.Store(tid)) }
            }
            if let present(found) = generic_ty {
                found
            } else {
                throw error
            }
        }
    }
}

internal fn check_binding<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode, id: NodeId,
    reachable: bool, byte_view: bool, expected_value: ValueType?): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    var binding: Binding? = none
    let scalar = {
        let pattern_id = child(parsed, item, 0u32)
        let pattern = node(parsed, pattern_id)
        let count = item.children.end - item.children.begin
        let op = try operator_span(parsed, item)
        let writable = read bytes[op.begin as usize..op.end as usize] == b"var"
        let has_else = count >= 3u32 && node(parsed, child(parsed, item, count - 1u32)).kind.is(NodeKind.LetElse)
        // An extern "C" function keeps the C calling convention, so it cannot initialize a native callable.
        if !has_else && count == 3u32 && pattern.kind.is(NodeKind.Name) {
            let annotation = node(parsed, child(parsed, item, 1u32))
            let initializer = node(parsed, child(parsed, item, 2u32))
            let begin = annotation.span.begin as usize
            var native = (annotation.span.end as usize) < begin + 6usize ||
                read bytes[begin..begin + 6usize] != b"extern"
            if annotation.kind.is(NodeKind.TypeCallable) {
                for position in annotation.children.begin..annotation.children.end {
                    let part = node(parsed, parsed.children[position as usize])
                    if !part.kind.is(NodeKind.TypeModifier) && !part.kind.is(NodeKind.Modifier) { break }
                    if let present(operation) = part.operation {
                        let token = parsed.tokens[operation as usize].span
                        if read bytes[token.begin as usize..token.end as usize] == b"extern" { native = false; break }
                    }
                }
            }
            if annotation.kind.is(NodeKind.TypeCallable) && initializer.kind.is(NodeKind.Name) && native {
                let identifier = try name(bytes, parsed, initializer)
                let module_index = context.owner.module_index
                if context.declarations[module_index].names.contains_key(identifier),
                    let success(declaration) = capture function_target(context, module_index, identifier, initializer.span),
                    let present(index) = context.declarations[declaration.module_index].definition_ids[declaration.index] {
                    if context.declarations[declaration.module_index].functions[index].c_symbol.is_present() {
                        throw CheckError(CheckPhase.Type, item.span, "expected fn, found extern \"C\" fn")
                    }
                    if !context.declarations[module_index].callable_types.contains_key(annotation.span.begin) {
                        let acount = annotation.children.end - annotation.children.begin
                        let off = if acount > 0u32 && (node(parsed, child(parsed, annotation, 0u32)).kind.is(NodeKind.TypeModifier) ||
                            node(parsed, child(parsed, annotation, 0u32)).kind.is(NodeKind.Modifier)) { 1u32 } else { 0u32 }
                        if acount >= off + 2u32 {
                            let list = node(parsed, child(parsed, annotation, off))
                            let fn_sig = read context.declarations[declaration.module_index].functions[index]
                            var pos = 0usize
                            while (list.children.begin + (pos as u32)) < list.children.end && pos < fn_sig.parameters.len() {
                                let p = node(parsed, parsed.children[(list.children.begin + pos as u32) as usize])
                                if p.kind.is(NodeKind.TypeParameter), let present(op_tok) = p.operation {
                                    let op_span = parsed.tokens[op_tok as usize].span
                                    let mode = read bytes[op_span.begin as usize..op_span.end as usize]
                                    let fn_param = fn_sig.parameters[pos]
                                    if mode == b"read", let present(sc) = fn_param.scalar() {
                                        let msg = match sc {
                                            Scalar.I32 => "expected fn(read i32), found fn(i32)",
                                            Scalar.I64 => "expected fn(read i64), found fn(i64)",
                                            Scalar.U8 => "expected fn(read u8), found fn(u8)",
                                            Scalar.U32 => "expected fn(read u32), found fn(u32)",
                                            Scalar.U64 => "expected fn(read u64), found fn(u64)",
                                            Scalar.Usize => "expected fn(read usize), found fn(usize)",
                                            Scalar.Bool => "expected fn(read bool), found fn(bool)",
                                            _ => "expected fn(read ...), found fn"
                                        }
                                        throw CheckError(CheckPhase.Type, item.span, msg)
                                    }
                                    if mode == b"mut", let present(sc) = fn_param.scalar() {
                                        let msg = match sc {
                                            Scalar.I32 => "expected fn(mut i32), found fn(i32)",
                                            Scalar.I64 => "expected fn(mut i64), found fn(i64)",
                                            Scalar.U8 => "expected fn(mut u8), found fn(u8)",
                                            Scalar.U32 => "expected fn(mut u32), found fn(u32)",
                                            Scalar.U64 => "expected fn(mut u64), found fn(u64)",
                                            Scalar.Usize => "expected fn(mut usize), found fn(usize)",
                                            Scalar.Bool => "expected fn(mut bool), found fn(bool)",
                                            _ => "expected fn(mut ...), found fn"
                                        }
                                        throw CheckError(CheckPhase.Type, item.span, msg)
                                    }
                                    if (mode == b"read" || mode == b"mut") &&
                                        (context.types.store.product_of(fn_param).is_present() ||
                                        context.types.store.enumeration_of(fn_param).is_present()) {
                                        throw CheckError(CheckPhase.Type, item.span, "expected fn with borrowed parameter, found by-value fn")
                                    }
                                }
                                pos += 1usize
                            }
                        }
                    }
                }
            }
        }
        if !has_else && count == 2u32 && pattern.kind.is(NodeKind.Name) {
            let second = node(parsed, child(parsed, item, 1u32))
            if second.kind.is(NodeKind.TypeName) || second.kind.is(NodeKind.TypeApply) ||
                second.kind.is(NodeKind.TypeTuple) || second.kind.is(NodeKind.TypeOptional) ||
                second.kind.is(NodeKind.TypePointer) || second.kind.is(NodeKind.TypeArray) ||
                second.kind.is(NodeKind.TypeSlice) || second.kind.is(NodeKind.TypeBorrow) ||
                second.kind.is(NodeKind.TypeOutcome) || second.kind.is(NodeKind.TypeSources) ||
                second.kind.is(NodeKind.TypeErased) || second.kind.is(NodeKind.TypeOpaque) ||
                second.kind.is(NodeKind.TypeCallable) || second.kind.is(NodeKind.TypeOwner) ||
                second.kind.is(NodeKind.TypePinned) || second.kind.is(NodeKind.TypeGroup) ||
                second.kind.is(NodeKind.TypeProjection) || second.kind.is(NodeKind.TypeEffect) {
                let resolved_sig = capture signature_type(context.types.store, context.sources, context.declarations, context.layouts,
                    context.mounts, context.libraries, context.owner.module_index, second, true, false, false, true)
                let decl_ty = match resolved_sig {
                    success(v) => present(ValueType.from_data(context.types.store, v)),
                    failure(error) => {
                        if second.kind.is(NodeKind.TypeApply), second.children.end > second.children.begin {
                            let base = node(parsed, child(parsed, second, 0u32))
                            if base.kind.is(NodeKind.TypeName),
                                let success(none) = capture annotation_nominal(context.sources, context.declarations,
                                    context.mounts, context.libraries, context.owner.module_index, base) {
                                throw CheckError(CheckPhase.Name, base.span, "unresolved or inaccessible type")
                            }
                        }
                        let has_generic_context = !context.type_arguments.is_empty() ||
                            context.declarations[context.owner.module_index].member_substitutions.contains_key(context.owner.index)
                        var generic_ty: ValueType? = none
                        if has_generic_context,
                            let success(GenericArgument.Store(tid)) = capture super.super.generics.specialization.call_arguments.generic_call_argument(context, second) {
                            let candidate = ValueType.from_data(context.types.store, DataType.Store(tid))
                            let bogus_fallback = second.kind.is(NodeKind.TypeApply) &&
                                if let ValueType.Concrete(Scalar.U8) = candidate { true } else { false }
                            if !bogus_fallback { generic_ty = present(candidate) }
                        }
                        if generic_ty.is_present() {
                            generic_ty
                        } else {
                            throw error
                        }
                    }
                }
                let idx = body.local_count
                body.local_count += 1usize
                if !value_is_owned(context, decl_ty) { let _ = body.addressed_locals.insert(idx + 0usize) }
                // Every delayed-initialization binding needs read/write tracking and definite-init CFG checks.
                let _ = body.taken_places.insert((false, idx + 0usize))
                if !writable { let _ = body.delayed_locals.insert(idx + 0usize) }
                body.bind_local(try name(bytes, parsed, pattern), Local(decl_ty, Binding.Local(idx), writable))
                body.record(pattern_id, Fact(decl_ty, present(Binding.Local(idx)), none))
                let unit = present(ValueType.Concrete(Scalar.Unit))
                body.record(id, Fact(unit, present(Binding.Local(idx)), none))
                return unit
            }
        }
        if has_else {
            if count < 3u32 || count > 4u32 { throw unsupported_reason(item.span, CheckReason.UnsupportedBindingShape) }
            let else_node = node(parsed, child(parsed, item, count - 1u32))
            let else_block = child(parsed, else_node, 0u32)
            let initializer = child(parsed, item, count - 2u32)
            let annotation = if count == 4u32 {
                let syntax = node(parsed, child(parsed, item, 1u32))
                let value = try binding_annotation_type(context, syntax)
                present(ValueType.from_data(context.types.store, value))
            } else { none }
            let view = if let present(expected) = annotation { expected.is_byte_view() } else { false }
            let let_else_projecting = node(parsed, ungroup(parsed, initializer)).kind.is(NodeKind.Field)
            let actual = try expression(context, mut body, initializer, reachable, view, false, annotation, false, false, let_else_projecting)
            let scalar = if let present(expected) = annotation {
                try require_value_type(context, mut body, actual, expected, item.span)
                present(expected)
            } else { actual }
            let fallback = try expression(context, mut body, else_block, reachable && actual.is_present())
            if fallback.is_present() {
                throw CheckError(CheckPhase.Type, node(parsed, else_block).span, "let-else fallback must diverge")
            }
            if let present(value) = scalar {
                match value {
                    ValueType.Optional(payload) => {
                        let arity = pattern.children.end - pattern.children.begin
                        if !pattern.kind.is(NodeKind.PatternVariant) || arity == 0u32 { throw unsupported_reason(pattern.span, CheckReason.UnsupportedPatternShape) }
                        let tag = node(parsed, child(parsed, pattern, 0u32)).span
                        let alternate = try optional_pattern(read bytes[tag.begin as usize..tag.end as usize], arity, pattern.span)
                        let pay_dt = if let_else_projecting, let nylon_types.CopyPayload.Product(p) = payload,
                            !context.declarations[p.module_index].products[p.index].copyable {
                            context.types.store.place(Pointee.Product(p), PointerAccess.Read)
                        } else { context.types.store.copy_value_type(payload) }
                        let index = if !alternate {
                            try bind_variant_payload(context, mut body, pattern, pay_dt, true,
                                writable || is_mut_borrow_expr(bytes, parsed, initializer))
                        } else { none }
                        body.record(pattern_id, Fact(none, present(Binding.TaggedPattern(alternate, index)), none))
                    },
                    ValueType.ByteSlicePointer(_) => {
                        let arity = pattern.children.end - pattern.children.begin
                        if !pattern.kind.is(NodeKind.PatternVariant) || arity == 0u32 { throw unsupported_reason(pattern.span, CheckReason.UnsupportedPatternShape) }
                        let tag = node(parsed, child(parsed, pattern, 0u32)).span
                        let alternate = try optional_pattern(read bytes[tag.begin as usize..tag.end as usize], arity, pattern.span)
                        let index = if !alternate {
                            try bind_variant_payload(context, mut body, pattern, context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic(), true, writable)
                        } else { none }
                        body.record(pattern_id, Fact(none, present(Binding.TaggedPattern(alternate, index)), none))
                    },
                    ValueType.Outcome(outcome) => {
                        let arity = pattern.children.end - pattern.children.begin
                        if !pattern.kind.is(NodeKind.PatternVariant) || arity != 2u32 { throw unsupported_reason(pattern.span, CheckReason.UnsupportedPatternShape) }
                        let tag = node(parsed, child(parsed, pattern, 0u32)).span
                        let spelling = read bytes[tag.begin as usize..tag.end as usize]
                        if spelling != b"success" && spelling != b"failure" { throw unsupported_reason(pattern.span, CheckReason.UnsupportedPatternShape) }
                        let alternate = spelling == b"failure"
                        let ty = if alternate { context.types.store.effect_value_type(outcome.err) } else { context.types.store.effect_value_type(outcome.ok) }
                        let index = try bind_variant_payload(context, mut body, pattern, ty, true, writable)
                        body.record(pattern_id, Fact(none, present(Binding.TaggedPattern(alternate, index)), none))
                    },
                    ValueType.Enumeration(owner) => {
                        let enum_read_payload = let_else_projecting && !context.declarations[owner.module_index].enumerations[owner.index].copyable
                        if pattern.kind.is(NodeKind.PatternOr) {
                            for pi in pattern.children.begin..pattern.children.end {
                                let _ = try pattern_variant(context, mut body, parsed.children[pi as usize], owner, true, enum_read_payload, pi == pattern.children.begin)
                            }
                        } else {
                            let _ = try pattern_variant(context, mut body, pattern_id, owner, true, enum_read_payload)
                        }
                    },
                    ValueType.Store(tid) => {
                        let store = read context.types.store
                        if let present(payload_tid) = store.optional_payload(tid) {
                            let arity = pattern.children.end - pattern.children.begin
                            if !pattern.kind.is(NodeKind.PatternVariant) || arity == 0u32 { throw unsupported_reason(pattern.span, CheckReason.UnsupportedPatternShape) }
                            let tag = node(parsed, child(parsed, pattern, 0u32)).span
                            let alternate = try optional_pattern(read bytes[tag.begin as usize..tag.end as usize], arity, pattern.span)
                            let index = if !alternate {
                                try bind_variant_payload(context, mut body, pattern, store_to_data_type(context, payload_tid), true,
                                    writable || is_mut_borrow_expr(bytes, parsed, initializer))
                            } else { none }
                            body.record(pattern_id, Fact(none, present(Binding.TaggedPattern(alternate, index)), none))
                        } else if let present((ok_tid, err_tid)) = store.outcome_parts(tid) {
                            let arity = pattern.children.end - pattern.children.begin
                            if !pattern.kind.is(NodeKind.PatternVariant) || arity != 2u32 { throw unsupported_reason(pattern.span, CheckReason.UnsupportedPatternShape) }
                            let tag = node(parsed, child(parsed, pattern, 0u32)).span
                            let spelling = read bytes[tag.begin as usize..tag.end as usize]
                            if spelling != b"success" && spelling != b"failure" { throw unsupported_reason(pattern.span, CheckReason.UnsupportedPatternShape) }
                            let alternate = spelling == b"failure"
                            let ty = store_to_data_type(context, if alternate { err_tid } else { ok_tid })
                            let index = try bind_variant_payload(context, mut body, pattern, ty, true, writable)
                            body.record(pattern_id, Fact(none, present(Binding.TaggedPattern(alternate, index)), none))
                        } else if let present(owner) = store_enum_id(context, tid) {
                            let enum_read_payload = let_else_projecting && !context.declarations[owner.module_index].enumerations[owner.index].copyable
                            if pattern.kind.is(NodeKind.PatternOr) {
                                for pi in pattern.children.begin..pattern.children.end {
                                    let _ = try pattern_variant(context, mut body, parsed.children[pi as usize], owner, true, enum_read_payload, pi == pattern.children.begin)
                                }
                            } else {
                                let _ = try pattern_variant(context, mut body, pattern_id, owner, true, enum_read_payload)
                            }
                        } else if store.is_sum(tid) {
                            let arity = pattern.children.end - pattern.children.begin
                            if !pattern.kind.is(NodeKind.PatternVariant) || arity == 0u32 { throw unsupported_reason(pattern.span, CheckReason.UnsupportedPatternShape) }
                            let tag_node = node(parsed, child(parsed, pattern, 0u32))
                            let vname = try name(bytes, parsed, if tag_node.kind.is(NodeKind.Field) { node(parsed, child(parsed, tag_node, 1u32)) } else { tag_node })
                            let present((_, fields)) = super.store_support.store_enum_variant(context, tid, vname.as_slice()) else {
                                throw CheckError(CheckPhase.Name, tag_node.span, "unknown enum variant")
                            }
                            let payload_count = (arity - 1u32) as usize
                            if payload_count != fields.len() {
                                throw CheckError(CheckPhase.Type, pattern.span, "enum pattern arity does not match variant payload")
                            }
                            for fi in 0usize..fields.len() {
                                let sub_id = child(parsed, pattern, (fi + 1usize) as u32)
                                let sub = node(parsed, sub_id)
                                if sub.kind.is(NodeKind.Name) {
                                    let slot = body.local_count
                                    body.local_count += 1usize
                                    let fvt = present(store_value_type(context, fields[fi]))
                                    body.bind_local(try name(bytes, parsed, sub), Local(fvt, Binding.Local(slot), writable))
                                    body.record(sub_id, Fact(fvt, present(Binding.Local(slot)), none))
                                } else if !sub.kind.is(NodeKind.PatternWildcard) {
                                    throw unsupported_reason(sub.span, CheckReason.UnsupportedPatternPayload)
                                }
                            }
                        } else { throw unsupported_reason(pattern.span, CheckReason.UnsupportedPatternType) }
                    },
                    ValueType.Product(product) => {
                        // A refutable tuple pattern over a copyable tuple: lowering tests the
                        // components as a nested pattern whose miss runs the else block.
                        if !pattern.kind.is(NodeKind.PatternTuple) { throw unsupported_reason(pattern.span, CheckReason.UnsupportedPatternShape) }
                        if writable || value_is_owned(context, present(value)) { throw unsupported_reason(pattern.span, CheckReason.UnsupportedPatternBinding) }
                        let header = read context.declarations[product.module_index].products[product.index]
                        if !header.members.kind.is(NodeKind.TypeTuple) && !header.members.kind.is(NodeKind.Tuple) {
                            throw CheckError(CheckPhase.Type, pattern.span, "tuple pattern requires a tuple value")
                        }
                        try bind_copy_tuple_pattern(context, mut body, pattern_id, product, true)
                    },
                    _ => { throw unsupported_reason(pattern.span, CheckReason.UnsupportedPatternType) }
                }
                binding = present(Binding.LetElse)
            }
            let result = if actual.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            body.record(id, Fact(result, binding, none))
            return result
        }
        let wildcard = pattern.kind.is(NodeKind.PatternWildcard)
        let tuple = pattern.kind.is(NodeKind.PatternTuple)
        if pattern.kind.is(NodeKind.PatternVariant) || pattern.kind.is(NodeKind.PatternLiteral) ||
            pattern.kind.is(NodeKind.PatternRange) {
            throw CheckError(CheckPhase.Type, pattern.span, "refutable pattern requires 'else' branch")
        }
        if pattern.kind.is(NodeKind.PatternArray) {
            for pos in pattern.children.begin..pattern.children.end {
                let elem = node(parsed, parsed.children[pos as usize])
                let bind_opt = if elem.kind.is(NodeKind.Name) {
                    present(elem)
                } else if elem.kind.is(NodeKind.PatternAt) && elem.children.end > elem.children.begin {
                    let head = node(parsed, child(parsed, elem, 0u32))
                    if head.kind.is(NodeKind.Name) { present(head) } else { none }
                } else { none }
                if let present(bnode) = bind_opt {
                    let bname = try name(bytes, parsed, bnode)
                    for prev_pos in pattern.children.begin..pos {
                        let pelem = node(parsed, parsed.children[prev_pos as usize])
                        let pbind_opt = if pelem.kind.is(NodeKind.Name) {
                            present(pelem)
                        } else if pelem.kind.is(NodeKind.PatternAt) && pelem.children.end > pelem.children.begin {
                            let phead = node(parsed, child(parsed, pelem, 0u32))
                            if phead.kind.is(NodeKind.Name) { present(phead) } else { none }
                        } else { none }
                        if let present(pnode) = pbind_opt {
                            let pname = try name(bytes, parsed, pnode)
                            if pname.as_slice() == bname.as_slice() {
                                throw CheckError(CheckPhase.Name, bnode.span, "duplicate pattern binding")
                            }
                        }
                    }
                }
            }
            throw unsupported_reason(pattern.span, CheckReason.UnsupportedPatternShape)
        }
        if !wildcard && !tuple && !pattern.kind.is(NodeKind.Name) { throw unsupported_reason(pattern.span, CheckReason.UnsupportedPatternShape) }
        if tuple && writable { throw unsupported_reason(pattern.span, CheckReason.UnsupportedPatternBinding) }
        if count < 2u32 || count > 3u32 { throw unsupported_reason(item.span, CheckReason.UnsupportedBindingShape) }
        let initializer = child(parsed, item, count - 1u32)
        if count == 3u32 {
            let syntax = node(parsed, child(parsed, item, 1u32))
            if syntax.kind.is(NodeKind.TypeBorrow) && syntax.span.end - syntax.span.begin >= 3u32 &&
                read bytes[syntax.span.begin as usize..syntax.span.begin as usize + 3usize] == b"mut" {
                let init_node = node(parsed, ungroup(parsed, initializer))
                if init_node.kind.is(NodeKind.Unary) && init_node.span.end - init_node.span.begin >= 4u32 &&
                    read bytes[init_node.span.begin as usize..init_node.span.begin as usize + 4usize] == b"read" {
                    let inner = node(parsed, child(parsed, syntax, 0u32))
                    let ty_text = alloc.string.String.from_utf8_lossy(read bytes[inner.span.begin as usize..inner.span.end as usize])
                    body.detail = alloc.string.from_text("expected mut ")
                    body.detail.push_str(ty_text.as_text())
                    body.detail.push_str(", found read ")
                    body.detail.push_str(ty_text.as_text())
                    throw CheckError(CheckPhase.Type, item.span, "expected mutable view, found read view")
                }
            }
        }
        let annotation = if count == 3u32 {
            let syntax = node(parsed, child(parsed, item, 1u32))
            if syntax.kind.is(NodeKind.TypeArray) {
                match capture scalar_array_annotation(bytes, parsed, syntax) {
                    success(arr) => present(ValueType.Array(arr)),
                    failure(err) => {
                        if let CheckPhase.Limit = err.phase { throw err }
                        let elem = node(parsed, child(parsed, syntax, 0u32))
                        let extent_id = child(parsed, syntax, 1u32)
                        let extent = node(parsed, extent_id)
                        if let success(element) = capture super.super.scalar_type(bytes, elem) {
                            let arr_count = match capture super.super.const_array_count(context, context.owner.module_index, extent) {
                                success(n) => n,
                                failure(e) => {
                                    if let CheckPhase.Feature = e.phase {
                                        let evaluated = match capture super.super.declaration.constants.eval_nodes.scalar_expression(context, extent_id, Scalar.Usize) {
                                            success(v) => v,
                                            failure(se) => {
                                                if let CheckPhase.Name = se.phase {
                                                    throw se.at(extent.span)
                                                }
                                                throw se
                                            }
                                        }
                                        if evaluated > usize.MAX as u128 {
                                            throw CheckError(CheckPhase.Limit, extent.span, "array size exceeds target address space")
                                        }
                                        evaluated as usize
                                    } else { throw e }
                                }
                            }
                            let arr = nylon_types.ScalarArray(element, arr_count)
                            if arr.hosted_layout().is_none() {
                                throw CheckError(CheckPhase.Limit, syntax.span, "array size exceeds target address space")
                            }
                            present(ValueType.Array(arr))
                        } else {
                            let resolved = try signature_type(context.types.store, context.sources, context.declarations, context.layouts, context.mounts,
                                context.libraries, context.owner.module_index, elem, true, false, false, true)
                            let present(found) = context.types.store.slice_element_from_data(resolved) else { throw unsupported_reason(syntax.span, CheckReason.UnsupportedSliceElement) }
                            // A byte element stays `Scalar(u8)`: `TrackedSlice(Byte, Anonymous)` is the plain `read [u8]` view, which accepts arrays.
                            let se = if let SliceElement.Byte = found { SliceElement.Scalar(Scalar.U8) } else { found }
                            present(ValueType.TrackedSlice(se, SliceBacking.Anonymous))
                        }
                    }
                }
            } else {
                let value = try binding_annotation_type(context, syntax)
                if let present(product) = context.types.store.product_of(value),
                    context.layouts[product.module_index][product.index].region_field.is_present() {
                    var backing = SliceBacking.Anonymous
                    if syntax.kind.is(NodeKind.TypeApply) {
                        let arguments = node(parsed, child(parsed, syntax, 1u32))
                        for position in arguments.children.begin..arguments.children.end {
                            let argument = node(parsed, parsed.children[position as usize])
                            if argument.kind.is(NodeKind.TypeRegionArgument) {
                                let origin = node(parsed, child(parsed, argument, 0u32))
                                if read bytes[origin.span.begin as usize..origin.span.end as usize] != b"static" {
                                    throw unsupported_reason(origin.span, CheckReason.UnsupportedRegionOrigin)
                                }
                                backing = SliceBacking.Static
                            }
                        }
                    }
                    present(ValueType.RegionProduct(product, backing))
                } else { present(ValueType.from_data(context.types.store, value)) }
            }
        } else { none }
        let index = body.local_count
        if !wildcard && !tuple { body.local_count += 1usize }
        if !wildcard && !tuple && count == 2u32 && pattern.kind.is(NodeKind.Name),
            try bind_scalar_alias(context, mut body, id, pattern, initializer, index, reachable) {
            return present(ValueType.Concrete(Scalar.Unit))
        }
        let view = if let present(expected) = annotation { expected.is_byte_view() } else { false }
        let ignored = if wildcard { try checked_place(context, mut body, initializer) } else { none }
        let discard_place = if let present(place) = ignored.as_view() {
            !(if let present(ValueType.Outcome(_)) = place.target.scalar { true } else { false })
        } else { false }
        let actual = if discard_place, let present(place) = take ignored {
            binding = present(Binding.DiscardPlace)
            place.target.scalar
        } else if let present(ValueType.Erased(shape)) = annotation {
            if try erased_argument(context, mut body, initializer, reachable, shape, present(item.span)) { annotation } else { none }
        } else if let present(ValueType.Store(tid)) = annotation,
            let present(shape) = store_erased_shape(context, tid) {
            if try erased_argument(context, mut body, initializer, reachable, shape, present(item.span)) { annotation } else { none }
        } else {
            if let present(ValueType.Callable(contract)) = annotation {
                let init_node = node(parsed, ungroup(parsed, initializer))
                if init_node.kind.is(NodeKind.Name) {
                    let ident = try name(bytes, parsed, init_node)
                    if context.declarations[context.owner.module_index].names.contains_key(ident),
                        let success(decl) = capture function_target(context, context.owner.module_index, ident, init_node.span),
                        let present(fidx) = context.declarations[decl.module_index].definition_ids[decl.index] {
                        let fsig = read context.declarations[decl.module_index].functions[fidx]
                        let exp_sig = read context.declarations[0usize].callables[contract]
                        if fsig.unsafe_call && !exp_sig.unsafe_call {
                            throw CheckError(CheckPhase.Type, item.span, "expected fn, found unsafe fn")
                        }
                        let fsrc = source_file(context.sources, decl.module_index)
                        let fdecl = node(fsrc.syntax, context.declarations[decl.module_index].function_headers[decl.index].declaration)
                        var fi = 0u32
                        let fc = fdecl.children.end - fdecl.children.begin
                        while fi < fc {
                            let fattr = node(fsrc.syntax, child(fsrc.syntax, fdecl, fi))
                            if !fattr.kind.is(NodeKind.Attribute) { break }
                            let fid = node(fsrc.syntax, child(fsrc.syntax, fattr, 0u32))
                            let fsp = try name(fsrc.bytes.as_slice(), fsrc.syntax, fid)
                            if fsp.as_slice() == b"target_feature" {
                                throw CheckError(CheckPhase.Type, item.span, "expected unsafe fn without target_feature, found unsafe fn")
                            }
                            fi += 1u32
                        }
                    }
                }
            }
            let init_unwrapped = node(parsed, ungroup(parsed, initializer))
            let unborrowed_range_index = !has_else && annotation.is_none() &&
                init_unwrapped.kind.is(NodeKind.Index) &&
                node(parsed, child(parsed, init_unwrapped, 1u32)).kind.is(NodeKind.Range)
            if unborrowed_range_index {
                match capture expression(context, mut body, initializer, reachable, view, false, annotation) {
                    success(v) => v,
                    failure(err) => {
                        if err.reason.is(super.super.CheckReason.UnsizedValue) {
                            throw err.at(item.span)
                        }
                        throw err
                    }
                }
            } else {
                try expression(context, mut body, initializer, reachable, view, false, annotation)
            }
        }
        if let present(ValueType.Closure(closure)) = actual {
            if let present(ValueType.Callable(_)) = annotation {
                throw CheckError(CheckPhase.Type, item.span, "expected fn(), found capturing closure")
            }
        }
        let inject_callable = if let present(ValueType.Optional(nylon_types.CopyPayload.Callable(contract))) = annotation,
            let present(ValueType.Callable(found)) = actual, found == contract { present(contract) } else { none }
        let scalar = if let present(expected) = annotation {
            if inject_callable.is_none() && !coerce_placeholder_value(context, mut body, initializer, actual, expected) {
                try require_value_type(context, mut body, actual, expected, item.span)
            }
            if let ValueType.RegionProduct(_, _) = expected,
                let present(ValueType.RegionProduct(_, _)) = actual { actual } else { present(expected) }
        } else { actual }
        if tuple {
            if let present(value) = scalar {
                if let ValueType.ReadProduct(_) = value { throw unsupported_reason(pattern.span, CheckReason.UnsupportedPatternType) }
                let prev_locals = body.local_count
                match value {
                    ValueType.Product(product) => {
                        try bind_copy_tuple_pattern(context, mut body, pattern_id, product)
                    },
                    ValueType.Store(tid) => {
                        if let present(product) = store_product_id(context, tid) {
                            try bind_copy_tuple_pattern(context, mut body, pattern_id, product)
                        } else if let present(elems) = store_tuple_components(context, tid) {
                            let arity = (pattern.children.end - pattern.children.begin) as usize
                            if arity != elems.len() {
                                throw CheckError(CheckPhase.Type, pattern.span, "tuple pattern length does not match the tuple type")
                            }
                            for ti in 0usize..arity {
                                let sub_id = child(parsed, pattern, ti as u32)
                                let sub = node(parsed, sub_id)
                                if sub.kind.is(NodeKind.Name) {
                                    let slot = body.local_count
                                    body.local_count += 1usize
                                    let evt = present(store_value_type(context, elems[ti]))
                                    body.bind_local(try name(bytes, parsed, sub), Local(evt, Binding.Local(slot), false))
                                    body.record(sub_id, Fact(evt, present(Binding.Local(slot)), none))
                                } else if !sub.kind.is(NodeKind.PatternWildcard) {
                                    throw unsupported_reason(sub.span, CheckReason.UnsupportedPatternPayload)
                                }
                            }
                        } else {
                            throw CheckError(CheckPhase.Type, pattern.span, "tuple pattern requires a tuple value")
                        }
                    },
                    _ => {
                        throw CheckError(CheckPhase.Type, pattern.span, "tuple pattern requires a tuple value")
                    }
                }
                if try safe_view_operand(context, body, initializer) {
                    for slot in prev_locals..body.local_count {
                        let _ = body.safe_view_locals.insert(slot + 0usize)
                    }
                }
                binding = present(Binding.TuplePattern)
            }
            let result = if actual.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            body.record(id, Fact(result, binding, none))
            return result
        }
        if reachable && !wildcard && !tuple {
            try check_viewed_move(context, body, initializer, scalar)
        }
        let local_type = if let present(ValueType.MutReceiverResult(product)) = scalar {
            let loan_local = index
            let _ = body.receiver_loan_locals.insert(loan_local)
            present(ValueType.Product(product))
        } else { scalar }
        if let present(ValueType.MutReceiverResult(_)) = scalar {}
        else if let present(ValueType.Array(_)) = scalar {
            if !wildcard {
                let addressed = index
                let _ = body.addressed_locals.insert(addressed)
            }
        } else if writable, let present(actual) = scalar {
            if let ValueType.Product(_) | ValueType.ReadProduct(_) | ValueType.RegionProduct(_, _) = actual {
                if !wildcard {
                    let addressed = index
                    let _ = body.addressed_locals.insert(addressed)
                }
            } else if let ValueType.Optional(_) | ValueType.Enumeration(_) | ValueType.Outcome(_) = actual {
            } else if let ValueType.DoublePointer(_, _) | ValueType.ByteSlicePointer(_) | ValueType.Text(SliceBacking.Anonymous) | ValueType.Text(SliceBacking.Static) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) | ValueType.TrackedSlice(SliceElement.Product(_), SliceBacking.Anonymous) | ValueType.TrackedSlice(_, _) | ValueType.MutableBytes(_) = actual {
            } else if let ValueType.Closure(_) = actual {}
            else if let ValueType.Store(tid) = actual {
                if !wildcard && (context.types.store.is_product(tid) || context.types.store.is_array(tid)) {
                    let addressed = index
                    let _ = body.addressed_locals.insert(addressed)
                }
            }
            else if value_is_non_scalar(context, actual) || value_is_owned(context, scalar) { throw unsupported_reason(item.span, CheckReason.UnsupportedBindingValue) }
        }
        if !wildcard {
            let identifier = try name(bytes, parsed, pattern)
            var init_cursor = initializer
            loop {
                let cn = node(parsed, init_cursor)
                if cn.kind.is(NodeKind.Unsafe) || cn.kind.is(NodeKind.Group) {
                    if cn.children.end > cn.children.begin { init_cursor = child(parsed, cn, 0u32); continue }
                } else if cn.kind.is(NodeKind.Block) && cn.children.end - cn.children.begin == 1u32 {
                    init_cursor = child(parsed, cn, 0u32); continue
                }
                break
            }
            let is_mut_deref = if let present(ifct) = checked_fact(body, init_cursor),
                let present(Binding.Ext(26u8, 1u8, _, _, _)) = ifct.binding { true } else { false }
            let is_mut_ref = {
                let ic = node(parsed, init_cursor)
                ic.kind.is(NodeKind.Unary) && ic.span.end - ic.span.begin >= 3u32 &&
                    read bytes[ic.span.begin as usize..ic.span.begin as usize + 3usize] == b"mut"
            }
            let is_read_ref = {
                let ic = node(parsed, init_cursor)
                ic.kind.is(NodeKind.Unary) && ic.span.end - ic.span.begin >= 4u32 &&
                    read bytes[ic.span.begin as usize..ic.span.begin as usize + 4usize] == b"read"
            }
            let is_mut_borrow = is_mut_borrow_expr(bytes, parsed, init_cursor)
            var local_binding = Binding.Local(index)
            if is_mut_ref, let present(ValueType.Integer(_) | ValueType.Concrete(_)) = local_type,
                let present(place) = checked_fact(body, child(parsed, node(parsed, init_cursor), 0u32)),
                let present(Binding.Local(source)) = place.binding {
                local_binding = Binding.MutableAlias(source)
            }
            if let present(lt) = local_type, is_mutable_slice_value(context, body, init_cursor, lt) {
                let _ = body.mut_slice_locals.insert(index + 0usize)
            }
            // `let view: mut [T] = mut values[..]` views a writable array as a mutable slice.
            if is_mut_ref, let present(ValueType.TrackedSlice(_, _)) = local_type, !body.mut_slice_locals.contains(index) {
                var lender = ungroup(parsed, child(parsed, node(parsed, init_cursor), 0u32))
                if node(parsed, lender).kind.is(NodeKind.Index) {
                    lender = ungroup(parsed, child(parsed, node(parsed, lender), 0u32))
                }
                if let present(place) = try checked_place(context, mut body, lender),
                    place.target.writable && !place.read_only,
                    let present(ValueType.Array(_)) = place.target.scalar {
                    let _ = body.mut_slice_locals.insert(index + 0usize)
                }
            }
            let declared_safe_view = if count == 3u32 {
                var ann = node(parsed, child(parsed, item, 1u32))
                while ann.kind.is(NodeKind.TypeSources) || ann.kind.is(NodeKind.TypeGroup) {
                    if ann.children.begin == ann.children.end { break }
                    ann = node(parsed, child(parsed, ann, 0u32))
                }
                ann.kind.is(NodeKind.TypeBorrow)
            } else { false }
            if declared_safe_view || is_mut_ref || is_read_ref || (try safe_view_operand(context, body, init_cursor)) {
                let _ = body.safe_view_locals.insert(index + 0usize)
            }
            body.bind_local(take identifier, Local(local_type, local_binding, writable || is_mut_deref || is_mut_ref || is_mut_borrow))
            binding = if let present(contract) = inject_callable {
                present(Binding.OptionalCallableLocal(index, contract))
            } else { present(Binding.Local(index)) }
        }
        if actual.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
    }
    finish_expression(mut body, id, scalar, binding, byte_view)
}

fn check_assignment<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode, id: NodeId,
    reachable: bool, byte_view: bool): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    var binding: Binding? = none
    let scalar = {
        let operator = try operator_span(parsed, item)
        let spelling = read bytes[operator.begin as usize..operator.end as usize]
        let simple = spelling == b"="
        if !simple && spelling != b"+=" && spelling != b"-=" && spelling != b"*=" &&
            spelling != b"/=" && spelling != b"%=" && spelling != b"|=" &&
            spelling != b"&=" && spelling != b"^=" && spelling != b"<<=" && spelling != b">>=" { throw unsupported_reason(operator, CheckReason.UnsupportedAssignmentOperator) }
        let lhs = child(parsed, item, 0)
        let rhs = child(parsed, item, 1)
        let target = node(parsed, ungroup(parsed, lhs))
        if let present((source, payload)) = try optional_cell_deref(context, body, lhs, body.unsafe_context) {
            if !simple { throw unsupported_reason(operator, CheckReason.UnsupportedCompoundAssignment) }
            let expected = ValueType.Optional(nylon_types.CopyPayload.Product(payload))
            let actual = try expression(context, mut body, rhs, reachable, false, false, present(expected))
            try require_value_type(context, mut body, actual, expected, target.span)
            let result = if actual.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            body.record(id, Fact(result, present(Binding.ReplaceOptionalCell(source, payload)), none))
            return result
        }
        if let present((product, member, expected)) = try constructor_field(context, body, target) {
            if !simple { throw unsupported_reason(operator, CheckReason.UnsupportedCompoundAssignment) }
            let actual = try expression(context, mut body, rhs, reachable, false, false, present(expected))
            try require_value_type(context, mut body, actual, expected, target.span)
            let result = if actual.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            body.record(id, Fact(result, present(Binding.InitializeResultField(product, member)), none))
            return result
        }
        var target = node(parsed, lhs)
        while target.kind.is(NodeKind.Group) { target = node(parsed, child(parsed, target, 0u32)) }
        if target.kind.is(NodeKind.Unary) {
            let u_op = try operator_span(parsed, target)
            if read bytes[u_op.begin as usize..u_op.end as usize] == b"*" {
                let ptr_id = child(parsed, target, 0u32)
                if node(parsed, ptr_id).kind.is(NodeKind.Name),
                    let present(borrowed) = context.resolve(body, try name(bytes, parsed, node(parsed, ptr_id))),
                    let Binding.MutableAlias(source) = borrowed.binding, let present(ty) = borrowed.scalar {
                    if !borrowed.writable { throw CheckError(CheckPhase.Ownership, target.span, "cannot write through a read parameter") }
                    let empty = [0usize; 0]
                    let actual = try expression(context, mut body, rhs, reachable, false, false, present(ty))
                    try require_value_type(context, mut body, actual, ty, node(parsed, rhs).span)
                    body.record(ptr_id, Fact(borrowed.scalar, present(Binding.Local(source)), none))
                    body.record(lhs, Fact(borrowed.scalar, present(borrowed.binding), none))
                    let result = if actual.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
                    return finish_expression(mut body, id, result, present(Binding.Local(source)), byte_view)
                }
                if !body.unsafe_context {
                    let unwrapped = node(parsed, ungroup(parsed, ptr_id))
                    if unwrapped.kind.is(NodeKind.Name),
                        let success(sp) = take capture name(bytes, parsed, unwrapped),
                        let present(resolved) = context.resolve(body, sp),
                        let present(ValueType.ReadProduct(_) | ValueType.ReadByteProduct(_)) = resolved.scalar {
                        throw CheckError(CheckPhase.Ownership, u_op, "cannot write through a read parameter")
                    }
                }
                let pv = try expression(context, mut body, ptr_id, reachable, false, false, none, false, false, true)
                // Keep a mutable scalar result as a place for the store. Ordinary
                // value contexts load it immediately after the call.
                let call_id = ungroup(parsed, ptr_id)
                if let present(fact) = checked_fact(body, call_id),
                    let present(Binding.Function(fn_id) | Binding.ValueReceiverCall(fn_id)) = fact.binding {
                    let result = context.declarations[fn_id.module_index].functions[fn_id.index].result
                    if let present((_, access)) = context.types.store.scalar_place(result), let PointerAccess.Read = access {
                        throw CheckError(CheckPhase.Ownership, u_op, "cannot write through a read parameter")
                    }
                    if let present(scalar) = context.types.store.mut_scalar_place(result) {
                        body.record(call_id, Fact(present(ValueType.ScalarView(scalar, true)), fact.binding, none))
                    }
                }
                let is_raw_ptr = match pv {
                    present(ValueType.DoublePointer(_, _) | ValueType.ByteSlicePointer(_)) => true,
                    present(ValueType.Store(tid)) => context.types.store.is_pointer(tid),
                    _ => false
                }
                if is_raw_ptr && !body.unsafe_context && !(try super.places.safe_view_operand(context, body, ptr_id)) {
                    throw CheckError(CheckPhase.Unsafe, u_op, "operation requires an unsafe block or unsafe function")
                }
                let expected_rhs: ValueType? = if let present(p_actual) = pv {
                    match p_actual {
                        ValueType.DoublePointer(acc, inner) => {
                            if let PointerAccess.Read = acc {
                                throw CheckError(CheckPhase.Type, node(parsed, ptr_id).span, "invalid primitive operation or operand types")
                            }
                            present(ValueType.Store(context.types.store.thin_pointer_id(inner)))
                        },
                        ValueType.ByteSlicePointer(acc) => {
                            if let PointerAccess.Read = acc {
                                throw CheckError(CheckPhase.Type, node(parsed, ptr_id).span, "invalid primitive operation or operand types")
                            }
                            present(ValueType.Concrete(Scalar.U8))
                        },
                        ValueType.MutReceiverResult(p) => present(ValueType.Product(p)),
                        ValueType.MutableBytes(_) => present(ValueType.Concrete(Scalar.U8)),
                        ValueType.ReadProduct(_) => throw CheckError(CheckPhase.Type, node(parsed, ptr_id).span, "cannot write through a read parameter"),
                        ValueType.ScalarView(sc, mutable) => {
                            if !mutable {
                                throw CheckError(CheckPhase.Ownership, target.span, "cannot write through a read parameter")
                            }
                            present(ValueType.Concrete(sc))
                        },
                        ValueType.Store(tid) => {
                            if let present((pointee, _, is_mut)) = store_deref_info(context, tid) {
                                if !is_mut {
                                    throw CheckError(CheckPhase.Ownership, target.span, "cannot write through a read parameter")
                                }
                                present(store_value_type(context, pointee))
                            } else { present(ValueType.Store(tid)) }
                        },
                        other => {
                            if let present(place) = try checked_place(context, mut body, ptr_id), place.read_only {
                                throw CheckError(CheckPhase.Ownership, target.span, "cannot write through a read parameter")
                            }
                            present(other)
                        }
                    }
                } else { none }
                let rv = try expression(context, mut body, rhs, reachable && pv.is_present(), false, false, expected_rhs, false, false, true)
                if let present(exp_r) = expected_rhs {
                    try require_value_type(context, mut body, rv, exp_r, node(parsed, rhs).span)
                    if !simple {
                        let present(scalar) = value_scalar(context, mut body, exp_r) else { throw unsupported_reason(operator, CheckReason.UnsupportedCompoundAssignment) }
                        if scalar.is(Scalar.Unit) || scalar.is(Scalar.Bool) {
                            throw CheckError(CheckPhase.Type, item.span, "operator is not available for this scalar type")
                        }
                    }
                }
                let res = if rv.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
                body.record(id, Fact(res, present(Binding.Ext(6u8, 0u8, ptr_id, rhs, NodeId(0u32))), none))
                return res
            }
        }
        if target.kind.is(NodeKind.Index) {
            let base = child(parsed, target, 0u32)
            var root_base = base
            while node(parsed, root_base).kind.is(NodeKind.Index) || node(parsed, root_base).kind.is(NodeKind.Field) ||
                node(parsed, root_base).kind.is(NodeKind.Group) {
                root_base = child(parsed, node(parsed, root_base), 0u32)
            }
            let place_opt = try checked_place(context, mut body, root_base)
            let deref_root = place_opt.is_none() && {
                let rn = node(parsed, ungroup(parsed, root_base))
                rn.kind.is(NodeKind.Unary) && {
                    let rop = try operator_span(parsed, rn)
                    read bytes[rop.begin as usize..rop.end as usize] == b"*"
                }
            }
            if place_opt.is_none() && !deref_root { throw unsupported_reason(target.span, CheckReason.UnsupportedAssignmentTarget) }
            let base_val = if let present(place) = place_opt.as_view(), root_base.index == base.index { place.target.scalar }
                else { try expression(context, mut body, base, reachable, false, false, none, false, false, true) }
            let can_write_field_slice = if let present(place) = place_opt.as_view() {
                node(parsed, ungroup(parsed, base)).kind.is(NodeKind.Field) && place.path.root.parameter &&
                    place.target.writable && !place.read_only
            } else { false }
            let indexed = match base_val {
                present(ValueType.Array(_)) => Binding.ArrayIndex(true),
                present(ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(PointerAccess.Mut)) => Binding.MutableSliceIndex,
                present(ValueType.Product(prod) | ValueType.ReadProduct(prod)) => {
                    let h = read context.declarations[prod.module_index].products[prod.index]
                    if let present(app) = h.application.as_view(), !app.arguments.is_empty(),
                        let oname = context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice(),
                        oname == b"List" || oname == b"Deque" {
                        Binding.ListIndex(prod)
                    } else {
                        try require_index_deref_mut(context, prod, target.span)
                        throw unsupported_reason(target.span, CheckReason.UnsupportedIndexedAssignment)
                    }
                },
                present(ValueType.RegionProduct(prod, _)) => {
                    try require_index_deref_mut(context, prod, target.span)
                    throw unsupported_reason(target.span, CheckReason.UnsupportedIndexedAssignment)
                },
                present(ValueType.TrackedSlice(SliceElement.Byte, _) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)) =>
                    if can_write_field_slice { Binding.MutableSliceIndex }
                    else { throw CheckError(CheckPhase.Ownership, target.span, "cannot write through a read slice") },
                present(ValueType.TrackedSlice(SliceElement.Product(_), SliceBacking.Anonymous)) => throw unsupported_reason(target.span, CheckReason.UnsupportedIndexedAssignment),
                present(ValueType.TrackedSlice(_, _)) => Binding.ArrayIndex(true),
                present(ValueType.Store(tid)) => {
                    if let present((_, _, writable)) = store_index_info(context, tid) {
                        if !writable && !can_write_field_slice {
                            throw CheckError(CheckPhase.Ownership, target.span, "cannot write through a read slice")
                        }
                        if store_is_bytes(context, tid) { Binding.MutableSliceIndex } else { Binding.ArrayIndex(true) }
                    } else if let present(prod) = store_product_id(context, tid) {
                        let h = read context.declarations[prod.module_index].products[prod.index]
                        if let present(app) = h.application.as_view(), !app.arguments.is_empty(),
                            let oname = context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice(),
                            oname == b"List" || oname == b"Deque" {
                            Binding.ListIndex(prod)
                        } else { throw unsupported_reason(target.span, CheckReason.UnsupportedIndexedAssignment) }
                    } else { throw unsupported_reason(target.span, CheckReason.UnsupportedIndexedAssignment) }
                },
                _ => throw unsupported_reason(target.span, CheckReason.UnsupportedIndexedAssignment)
            }
            let expected = try expression(context, mut body, lhs, reachable)
            let actual = try expression(context, mut body, rhs, reachable && expected.is_present(), false, false,
                if simple { expected } else { none })
            if let present(place) = place_opt.as_view() {
                if place.read_only { throw CheckError(CheckPhase.Ownership, target.span, "cannot write through a read parameter") }
                // A `let` binding of a mutable slice (`list.as_mut_slice()`, `mut values[..]`) writes through its view.
                let is_mut_slice = if let Binding.MutableSliceIndex = indexed { true }
                    else if root_base.index == base.index, !place.path.root.parameter, let present(ValueType.TrackedSlice(_, _)) = base_val {
                        body.mut_slice_locals.contains(place.path.root.index)
                    } else { false }
                if !place.target.writable && !is_mut_slice {
                    throw CheckError(CheckPhase.Type, target.span, "cannot assign immutable binding more than once", CheckReason.ImmutableReassignment)
                }
            }
            if let present(ty) = expected {
                try require_value_type(context, mut body, actual, ty, item.span)
                if !simple, let present(scalar) = value_scalar(context, mut body, ty), scalar.integer_width() == 0u32 {
                    throw CheckError(CheckPhase.Type, item.span, "operator is not available for this scalar type")
                }
            }
            let result = if actual.is_present() && expected.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            body.record(id, Fact(result, present(indexed), none))
            return result
        }
        let present(place) = try checked_place(context, mut body, lhs) else {
            if target.kind.is(NodeKind.Field) {
                if let present(mutable) = try static_aggregate_target(context, body, lhs) {
                    if !mutable {
                        throw CheckError(CheckPhase.Ownership, target.span, "cannot write to immutable static storage", CheckReason.ImmutableStaticWrite)
                    }
                    if !body.unsafe_context {
                        throw CheckError(CheckPhase.Unsafe, target.span, "operation requires an unsafe block or unsafe function")
                    }
                    let expected = try expression(context, mut body, lhs, reachable, false, false, none, false, false, true)
                    let actual = try expression(context, mut body, rhs, reachable && expected.is_present(), false, false,
                        if simple { expected } else { none })
                    if let present(ty) = expected { try require_value_type(context, mut body, actual, ty, item.span) }
                    let binding = if let present(fact) = checked_fact(body, ungroup(parsed, lhs)) { fact.binding } else { none }
                    let result = if actual.is_present() && expected.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
                    body.record(id, Fact(result, binding, none))
                    return result
                }
                let expected = try expression(context, mut body, lhs, reachable, false, false, none, false, false, true)
                let actual = try expression(context, mut body, rhs, reachable && expected.is_present(), false, false,
                    if simple { expected } else { none })
                if let present(ty) = expected { try require_value_type(context, mut body, actual, ty, item.span) }
                let res = if actual.is_present() && expected.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
                body.record(id, Fact(res, none, none))
                return res
            }
            if target.kind.is(NodeKind.Name) {
                if let present(index) = try constant_target(context, context.owner.module_index,
                    try name(bytes, parsed, target), target.span) {
                    let constant = context.constants[index]
                    if constant.mutable, let ConstantType.StaticProduct(_, _, slot) = constant.ty {
                        if !body.unsafe_context {
                            throw CheckError(CheckPhase.Unsafe, target.span, "operation requires an unsafe block or unsafe function")
                        }
                        let present(storage) = slot else { throw unsupported_reason(target.span, CheckReason.UnsupportedStaticStorage) }
                        let expected = try super.value_checks.deferred_constant_type(context, constant, target.span)
                        let actual = try expression(context, mut body, rhs, reachable, false, false, if simple { present(expected) } else { none })
                        try require_value_type(context, mut body, actual, expected, item.span)
                        let result = if actual.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
                        body.record(lhs, Fact(present(expected), present(Binding.StaticAggregate(storage)), none))
                        body.record(id, Fact(result, present(Binding.StaticAggregate(storage)), none))
                        return result
                    }
                    if let ConstantType.StaticScalar(scalar, slot) = constant.ty {
                        if !constant.mutable || is_immutable_static_decl(context, constant) {
                            throw CheckError(CheckPhase.Ownership, target.span, "cannot write to immutable static storage", CheckReason.ImmutableStaticWrite)
                        }
                        if !body.unsafe_context {
                            throw CheckError(CheckPhase.Unsafe, target.span, "operation requires an unsafe block or unsafe function")
                        }
                        let expected = ValueType.Concrete(scalar)
                        let actual = try expression(context, mut body, rhs, reachable, false, false,
                            if simple { present(expected) } else { none })
                        try require_value_type(context, mut body, actual, expected, item.span)
                        if !simple && scalar.integer_width() == 0u32 {
                            throw CheckError(CheckPhase.Type, item.span, "operator is not available for this scalar type")
                        }
                        let res = if actual.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
                        body.record(id, Fact(res, present(Binding.StaticScalar(slot)), none))
                        return res
                    }
                    if let ConstantType.StaticAtomic(_, _) | ConstantType.StaticOptionalCell(_, _) = constant.ty {
                        throw CheckError(CheckPhase.Ownership, target.span, "cannot write to immutable static storage", CheckReason.ImmutableStaticWrite)
                    }
                    throw CheckError(CheckPhase.Type, target.span, "cannot assign immutable binding")
                }
                throw CheckError(CheckPhase.Name, target.span, "unresolved value", CheckReason.UnresolvedValue)
            }
            throw unsupported_reason(target.span, CheckReason.UnsupportedAssignmentTarget)
        }
        let found = place.target
        if simple, let Binding.LoadField(owner, member) | Binding.Project(owner, member) | Binding.ProjectPlace(owner, member) = found.binding,
            let present(view) = super.places.stored_scalar_view(context, owner, member),
            let present((scalar, access)) = context.types.store.scalar_place(view),
            let input = node(parsed, ungroup(parsed, rhs)), input.kind.is(NodeKind.Unary),
            let op = try operator_span(parsed, input),
            let word = read bytes[op.begin as usize..op.end as usize], word == b"read" || word == b"mut" {
            if !found.writable || place.read_only { throw CheckError(CheckPhase.Ownership, target.span, "cannot write through a read parameter") }
            let mode = if let PointerAccess.Mut = access { LoanMode.Exclusive } else { LoanMode.Shared }
            let operand = ungroup(parsed, child(parsed, input, 0u32))
            let present(source) = try checked_place(context, mut body, operand) else {
                throw CheckError(CheckPhase.Ownership, input.span, "a stored view requires a stable backing place")
            }
            if let LoanMode.Exclusive = mode, word != b"mut" || !source.target.writable {
                throw CheckError(CheckPhase.Ownership, input.span, "mut view requires a mutable place")
            }
            try require_value_type(context, mut body, source.target.scalar, ValueType.Concrete(scalar), input.span)
            if !source.path.root.parameter { let _ = body.addressed_locals.insert(source.path.root.index + 0usize) }
            body.record(rhs, Fact(present(ValueType.from_result(context.types.store, view)), present(Binding.BorrowReceiver(operand)), none))
            return finish_expression(mut body, id, present(ValueType.Concrete(Scalar.Unit)), present(found.binding), byte_view)
        }
        let actual = try expression(context, mut body, rhs, reachable, false, false,
            if simple { found.scalar } else { none })
        if place.read_only && !(simple && place.view_field) {
            if simple && !place.path.root.parameter && place.path.fields.is_empty() && !found.writable &&
                !body.delayed_locals.contains(place.path.root.index) {
                throw CheckError(CheckPhase.Type, item.span, "cannot assign immutable binding more than once", CheckReason.ImmutableReassignment)
            }
            throw CheckError(CheckPhase.Ownership, target.span, "cannot write through a read parameter")
        }
        // `a op= b` on a product selects its core.ops compound-assignment overload, called with `mut a`.
        var assign_overload: FunctionId? = none
        if let present(expected) = found.scalar {
            var handled_nominal_assign = false
            if !simple && value_is_non_scalar(context, expected) {
                let lhs_prod = match expected {
                    ValueType.Product(p) => present(p),
                    ValueType.Store(tid) => store_product_id(context, store_unwrap_view(context, tid).0),
                    _ => none
                }
                if let present(prod) = lhs_prod,
                    let present(core_root) = context.libraries.get(b"core".to_vec()),
                    let present(ops_mod) = declared_module(context.sources, *core_root, b"ops".to_vec()) {
                    let (iface_name, method_name) = if spelling == b"+=" { (b"AddAssign".to_vec(), b"add_assign".to_vec()) }
                        else if spelling == b"-=" { (b"SubAssign".to_vec(), b"sub_assign".to_vec()) }
                        else if spelling == b"*=" { (b"MulAssign".to_vec(), b"mul_assign".to_vec()) }
                        else if spelling == b"/=" { (b"DivAssign".to_vec(), b"div_assign".to_vec()) }
                        else if spelling == b"%=" { (b"RemAssign".to_vec(), b"rem_assign".to_vec()) }
                        else if spelling == b"&=" { (b"BitAndAssign".to_vec(), b"bitand_assign".to_vec()) }
                        else if spelling == b"|=" { (b"BitOrAssign".to_vec(), b"bitor_assign".to_vec()) }
                        else if spelling == b"^=" { (b"BitXorAssign".to_vec(), b"bitxor_assign".to_vec()) }
                        else if spelling == b"<<=" { (b"ShlAssign".to_vec(), b"shl_assign".to_vec()) }
                        else { (b"ShrAssign".to_vec(), b"shr_assign".to_vec()) }
                    if let present(nominal) = context.declarations[ops_mod.index].type_names.get(iface_name),
                        let NominalType.Interface(contract) = *nominal {
                        var rhs_args = List<Pointee>()
                        if let present(av) = actual {
                            if let present(sc) = value_scalar(context, mut body, av) {
                                rhs_args.push(Pointee.Scalar(sc))
                            } else if let ValueType.Product(rp) | ValueType.ReadProduct(rp) = av {
                                rhs_args.push(Pointee.Product(rp))
                            } else if let ValueType.Store(rtid) = av {
                                let (rinner, _, _) = store_unwrap_view(context, rtid)
                                if let present(rp) = store_product_id(context, rinner) {
                                    rhs_args.push(Pointee.Product(rp))
                                } else if let present(sc) = store_scalar(rinner) {
                                    rhs_args.push(Pointee.Scalar(sc))
                                } else {
                                    rhs_args.push(Pointee.Store(rinner))
                                }
                            }
                        }
                        let selected = match capture context.declarations[contract.module_index].interfaces.select(
                            contract.index, interfaces.Target.Product(prod), take rhs_args, method_name, operator) {
                            success(fn_id) => present(fn_id),
                            failure(_) => match capture context.declarations[contract.module_index].interfaces.select(
                                contract.index, interfaces.Target.Product(prod), List<Pointee>(), method_name, operator) {
                                success(fn_id) => present(fn_id),
                                failure(_) => none
                            }
                        }
                        if let present(fn_id) = selected {
                            let sig = read context.declarations[fn_id.module_index].functions[fn_id.index]
                            if sig.parameters.len() == 2usize {
                                let rhs_expected = ValueType.from_data(context.types.store, sig.parameters[1usize])
                                try require_value_type(context, mut body, actual, rhs_expected, item.span)
                                handled_nominal_assign = true
                                assign_overload = present(fn_id)
                            }
                        }
                    }
                }
            }
            if !handled_nominal_assign {
                let check_expected = if let ValueType.Text(SliceBacking.Static) = expected, !place.path.fields.is_empty(),
                    let present(av) = actual, av.is_text() {
                    ValueType.Text(SliceBacking.Anonymous)
                } else { expected }
                if !coerce_placeholder_value(context, mut body, rhs, actual, check_expected) {
                    try require_value_type(context, mut body, actual, check_expected, item.span)
                }
                if !simple {
                    if value_is_non_scalar(context, expected) { throw unsupported_reason(operator, CheckReason.UnsupportedCompoundAssignment) }
                    if let present(scalar) = value_scalar(context, mut body, expected), scalar.integer_width() == 0u32 {
                        throw CheckError(CheckPhase.Type, item.span, "operator is not available for this scalar type")
                    }
                }
            }
        } else if actual.is_present() {
            throw CheckError(CheckPhase.Type, item.span, "assignment requires a value of type Never")
        }
        let delayed_init = simple && !place.path.root.parameter && body.delayed_locals.contains(place.path.root.index)
        if !found.writable && !delayed_init && !(simple && place.view_field) {
            throw CheckError(CheckPhase.Type, item.span, "cannot assign immutable binding more than once", CheckReason.ImmutableReassignment)
        }
        if simple && place.path.fields.is_empty(), let Binding.Local(slot) = found.binding {
            if let present(av) = actual, is_mutable_slice_value(context, body, rhs, av) {
                let _ = body.mut_slice_locals.insert(slot + 0usize)
            } else if body.mut_slice_locals.contains(slot) {
                let _ = body.mut_slice_locals.remove(slot)
            }
        }
        if let present(fn_id) = assign_overload {
            try loan_place(mut body, place, lhs, lhs, target.span, reachable, LoanMode.Exclusive)
            binding = present(Binding.EnumComparison(fn_id))
        } else {
            binding = present(found.binding)
        }
        if actual.is_present() && found.scalar.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
    }
    finish_expression(mut body, id, scalar, binding, byte_view)
}

fn check_returned_borrows<region r>(read context: Context<region r>, read body: Body,
    value: NodeId, span: Span): Unit throws CheckError {
    let parsed = read context.source.syntax
    let at = ungroup(parsed, value)
    let present(fact) = checked_fact(body, at) else { return }
    let present(Binding.Construct(product)) = fact.binding else { return }
    if context.layouts[product.module_index][product.index].region_field.is_none() { return }
    var pending = alloc.vec.from_array([at])
    while let present(next) = pending.pop() {
        let current = ungroup(parsed, next)
        if try super.calls.call_backing.borrows_local(context, body, current) {
            throw CheckError(CheckPhase.Region, span,
                "view region or invariant payload does not satisfy its declared relationship")
        }
        let item = node(parsed, current)
        if !item.kind.is(NodeKind.Call) && !item.kind.is(NodeKind.Arguments) && !item.kind.is(NodeKind.Present) { continue }
        for pos in item.children.begin..item.children.end {
            let part = parsed.children[pos as usize]
            pending.push(part)
        }
    }
}

// An owned value cannot be moved out through a view of it.
fn check_viewed_move<region r>(read context: Context<region r>, read body: Body, initializer: NodeId,
    value: ValueType?): Unit throws CheckError {
    if !value_is_owned(context, value) { return }
    let parsed = read context.source.syntax
    let outer = node(parsed, ungroup(parsed, initializer))
    if !outer.kind.is(NodeKind.Unary) { return }
    let op = try operator_span(parsed, outer)
    if read context.source.bytes.as_slice()[op.begin as usize..op.end as usize] != b"*" { return }
    let operand = ungroup(parsed, child(parsed, outer, 0u32))
    let present(fact) = checked_fact(body, operand) else { return }
    let aliased = if let present(Binding.MutableAlias(_)) = fact.binding { true } else { false }
    let safe_view = try super.places.safe_view_operand(context, body, operand)
    let viewed = match fact.scalar {
        present(ValueType.ReadProduct(_) | ValueType.MutReceiverResult(_)) => true,
        present(ValueType.Store(tid)) => context.types.store.is_view(tid),
        _ => false
    }
    if aliased || safe_view || viewed {
        throw CheckError(CheckPhase.Ownership, outer.span, "cannot move out of a viewed place")
    }
}

// Checks one statement of a function's own body block. An error that leaves nothing to retry (no
// product or closure is demanded) and that a later statement cannot depend on is recorded with its
// detail, and the statement is taken as Unit so the following statements are still checked.
fn recovered_statement<region r>(read context: Context<region r>, mut body: Body, id: NodeId, reachable: bool,
    byte_view: bool, expected_value: ValueType?): ValueType? throws CheckError {
    let shadows = body.shadows.len()
    let loops = body.loops.len()
    let isolation = body.loop_isolation
    let unsafe_context = body.unsafe_context
    let propagating = body.propagating
    let scoped_capture = body.scoped_slice_capture
    let asynchronous = body.asynchronous
    match take capture expression(context, mut body, id, reachable, byte_view, false, expected_value) {
        success(found) => found,
        failure(error) => {
            let phase_recoverable = match error.phase {
                CheckPhase.Type | CheckPhase.Name | CheckPhase.Unsafe | CheckPhase.Region => true,
                _ => false
            }
            if !phase_recoverable || body.product_demand.is_present() || body.closure_demand.is_present() { throw error }
            body.restore_scope(shadows)
            body.loops.truncate(loops)
            body.loop_isolation = isolation
            body.unsafe_context = unsafe_context
            body.propagating = propagating
            body.scoped_slice_capture = scoped_capture
            body.asynchronous = asynchronous
            body.checking_closure = false
            var text = alloc.string.from_text("")
            export_body_detail(context, mut body, error, mut text)
            body.detail = alloc.string.from_text("")
            body.mismatch = none
            body.recovered.push(ReportedError(error, take text))
            present(ValueType.Concrete(Scalar.Unit))
        }
    }
}

internal fn check_block<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode, id: NodeId,
    reachable: bool, byte_view: bool, expected_value: ValueType?): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    // Only the function's own body block (the checked root) goes on past a failed statement.
    let recovering = body.recovering && !body.required_constant && !body.checking_closure &&
        id.index as usize + 1usize == body.first + body.expressions.len()
    let scalar = {
        let mark = body.shadows.len()
        let outer_initializer = body.receiver_loan_initializer
        var result = present(ValueType.Concrete(Scalar.Unit))
        for index in item.children.begin..item.children.end {
            let id = parsed.children[index as usize]
            let statement = node(parsed, id)
            body.receiver_loan_initializer = try receiver_loan_initializer(bytes, parsed, statement)
            let semicolon = statement.semicolon
            let tail = !semicolon && index + 1u32 == item.children.end
            // A statement that binds a name is not skipped: later statements would miss the name. The
            // tail gives the block's value, and an error there ends the body anyway.
            let binds = statement.kind.is(NodeKind.Binding) &&
                !node(parsed, child(parsed, statement, 0u32)).kind.is(NodeKind.PatternWildcard)
            let scalar = if recovering && !binds && !tail {
                try recovered_statement(context, mut body, id, reachable && result.is_present(), false, none)
            } else {
                try expression(context, mut body, id, reachable && result.is_present(),
                    byte_view && tail, false, if tail { expected_value } else { none })
            }
            if result.is_present() {
                result = if scalar.is_present() && semicolon { present(ValueType.Concrete(Scalar.Unit)) } else { scalar }
            }
        }
        body.receiver_loan_initializer = outer_initializer
        body.restore_scope(mark)
        result
    }
    finish_expression(mut body, id, scalar, none, byte_view)
}
