import alloc.hash_map.Set
import mettle_foundation.Span
import mettle_syntax.{ NodeId, NodeKind, SyntaxNode }
import mettle_types.{ DataType, EffectPayload, OutcomeType, Pointee, PointerAccess, Scalar, SliceBacking, SliceElement }
import super.super.{ Binding, Body, CheckError, CheckPhase, ConstantType, Context, Fact, FunctionId, IndirectEffect, Local, SourceFile, SpecializedEffect, ValueType, annotation_nominal, cell_result_match, checked_fact, checked_place, child, constant_target, constructor_field, consuming_operand, expression, finish_expression, function_target, module_target, name, node, operator_span, optional_cell_deref, place_key, receiver_loan_initializer, receiver_loan_uses, require_view_result_source, require_cell_result_source, require_type, scalar_array_annotation, signature_type, source_file, tagged_expression, ungroup, unsupported }
import super.patterns.{ bind_copy_tuple_pattern, bind_variant_payload, coerce_placeholder_value, is_mut_borrow_expr, optional_pattern, pattern_variant }
import super.loans.{ LoanMode, PlacePath, PlaceRoot }
import super.places.{ loan_place, scalar_view_paths }
import super.super.assembly
import super.erasure.{ erased_argument, store_erased_shape }
import super.store_support.{ require_value_type, store_deref_info, store_enum_id, store_index_info, store_is_bytes, store_product_id, store_scalar, store_to_data_type, store_tuple_components, store_unify, store_value_type, value_is_non_scalar, value_is_owned, value_scalar }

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
            if body.required_constant { throw unsupported(item.span) }
            let spec = try assembly.describe(context.source, item)
            var destinations = Set<usize>()
            for out_idx in 0usize..spec.outputs.len() {
                let output_id = spec.outputs[out_idx].0
                let class = spec.output_classes[out_idx]
                let place = node(parsed, output_id)
                let place_inner = node(parsed, ungroup(parsed, output_id))
                if place_inner.kind.is(NodeKind.Name) {
                    let identifier = try name(bytes, parsed, place_inner)
                    let present(destination) = context.resolve(body, identifier) else {
                        throw CheckError(CheckPhase.Name, place.span, "unresolved assembly output")
                    }
                    let (is_param, slot) = match destination.binding {
                        Binding.Local(s) => (false, s),
                        Binding.Parameter(s) => (true, s),
                        _ => { throw unsupported(place.span) }
                    }
                    let empty = [0usize; 0]
                    try body.check_unloaned(PlaceRoot(is_param, slot), read empty[..], place.span, reachable)
                    if !destination.writable { throw CheckError(CheckPhase.Type, place.span, "assembly output requires a writable local") }
                    if !is_param && !destinations.insert(slot) {
                        throw CheckError(CheckPhase.Type, place.span, "assembly outputs require distinct local destinations")
                    }
                    let present(output) = destination.scalar else { throw unsupported(place.span) }
                    try assembly_accepts_value(context, mut body, class, output, item.span)
                    body.record(output_id, Fact(present(output), present(destination.binding), none))
                } else if let present(checked) = try checked_place(context, mut body, output_id) {
                    if checked.read_only || !checked.target.writable {
                        throw CheckError(CheckPhase.Type, place.span, "assembly output requires a writable place")
                    }
                    try body.check_unloaned(checked.path.root, checked.path.fields.as_slice(), place.span, reachable)
                    let present(output) = checked.target.scalar else { throw unsupported(place.span) }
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
            let return_mark = body.exclusive_loans.mark()
            let actual = if item.children.begin == item.children.end {
                present(ValueType.Concrete(Scalar.Unit))
            } else {
                let operand = child(parsed, item, 0u32)
                if cell_source.is_present() { body.cell_return_match = cell_result_match(parsed, operand) }
                let ret_hint = if body.inferring_result { none } else { present(ValueType.from_result(context.types.store, expected)) }
                try expression(context, mut body, operand, reachable, context.types.store.is_static_bytes_data(expected),
                    false, ret_hint)
            }
            if reachable && body.loop_isolation.is_none() && !body.inferring_result {
                if item.children.begin != item.children.end && !body.checking_closure {
                    try carry_result(context, mut body, child(parsed, item, 0u32), actual, return_mark, 0usize)
                    try check_returned_borrows(context, body, child(parsed, item, 0u32), item.span)
                }
                let ret_expected = ValueType.from_result(context.types.store, expected)
                let ret_rewritten = if item.children.begin != item.children.end {
                    coerce_placeholder_value(context, mut body, child(parsed, item, 0u32), actual, ret_expected)
                } else { false }
                if !ret_rewritten { try require_value_type(context, mut body, actual, ret_expected, item.span) }
                if actual.is_present() {
                    if let present((_, scalar_access)) = context.types.store.scalar_place(expected), let PointerAccess.Read = scalar_access {
                        if signature.result_source.is_present() {
                            try require_view_result_source(context, body, child(parsed, item, 0u32), signature.result_source, true)
                        }
                    } else if context.types.store.read_byte_product_of(expected).is_present() {
                        try require_view_result_source(context, body, child(parsed, item, 0u32), signature.result_source)
                    } else if let present((SliceElement.Byte, SliceBacking.Anonymous)) = context.types.store.tracked_slice_of(expected) {
                        try require_view_result_source(context, body, child(parsed, item, 0u32), signature.result_source)
                    } else if let present((_, place_access)) = context.types.store.product_place(expected), let PointerAccess.Read = place_access {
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
            if node(parsed, operand).kind.is(NodeKind.Block) {
                let outer = body.propagating
                let previous = body.effect
                body.propagating = true
                body.effect = none
                let result = try expression(context, mut body, operand, reachable)
                let captured_err = body.effect
                body.propagating = outer
                body.effect = previous
                let ok_p = match result {
                    present(ValueType.Concrete(s)) => EffectPayload.Value(mettle_types.CopyPayload.Scalar(s)),
                    present(ValueType.Product(p)) => EffectPayload.Value(mettle_types.CopyPayload.Product(p)),
                    present(ValueType.Enumeration(e)) => EffectPayload.Value(mettle_types.CopyPayload.Enumeration(e)),
                    present(ValueType.Optional(cp)) => cp.as_effect(true),
                    present(ValueType.Store(tid)) => if let present(ep) = context.types.store.effect_payload(DataType.Store(tid)) { ep } else { EffectPayload.Value(mettle_types.CopyPayload.Store(tid)) },
                    _ => EffectPayload.Value(mettle_types.CopyPayload.Scalar(Scalar.Unit))
                }
                let err_p = if let present(e) = captured_err, let present(p) = context.types.store.effect_payload(e) { p } else { EffectPayload.Value(mettle_types.CopyPayload.Scalar(Scalar.Unit)) }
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
            let present(call) = body.expressions[operand.index as usize - body.first] else { throw unsupported(item.span) }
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
            let target = if let present(info) = context.declarations[fut_id.module_index].coroutines.get(fut_id.index) {
                present(*info)
            } else if let present(method) = context.declarations[fut_id.module_index].inherent_methods.get((0u8, fut_id.index, b"poll".to_vec())),
                let present(fn_idx) = context.declarations[method.module_index].definition_ids[method.index] {
                let poll_fn = FunctionId(method.module_index, fn_idx)
                let sig = read context.declarations[method.module_index].functions[fn_idx]
                if sig.parameters.len() == 1usize, sig.parameters[0usize].is(context.types.store.place(Pointee.Product(fut_id), PointerAccess.Mut)),
                    let present(poll_enum) = context.types.store.enumeration_of(sig.result) {
                    let enum_def = read context.declarations[poll_enum.module_index].enumerations[poll_enum.index]
                    if enum_def.variants.len() == 2usize && enum_def.variants[0usize].types.len() == 1usize &&
                        enum_def.variants[1usize].types.is_empty() {
                        present((poll_fn, poll_enum, enum_def.variants[0usize].types[0usize]))
                    } else { none }
                } else { none }
            } else { none }
            let present((poll_fn, _, output_ty)) = target else { throw unsupported(item.span) }
            if let present(akind) = context.declarations[context.owner.module_index].async_functions.get(context.owner.index),
                let super.super.AsyncKind.Poll(self_coro, _, _, _, _) = *akind,
                self_coro.is(fut_id) {
                throw CheckError(CheckPhase.Type, node(parsed, operand).span, "recursive async future cycle")
            }
            binding = present(Binding.Await(poll_fn, fut_id))
            present(ValueType.from_data(context.types.store, output_ty))
        },
        _ => { throw unsupported(item.span) }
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
    let mark = body.exclusive_loans.mark()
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
            throw CheckError(CheckPhase.Ownership, root.span, "mut view requires a mutable place")
        }
        let path = PlacePath(PlaceRoot(false, lender), alloc.vec.List<usize>())
        try body.check_unloaned(path.root, path.fields.as_slice(), root.span, reachable, mode)
        if reachable {
            if !transfer { body.exclusive_loans.acquire(path, mode) }
            if transfer || reborrow { body.exclusive_loans.inherit_loans(lender) }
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
    let end = if let present(uses) = body.receiver_loan_uses.as_view(), let present(last) = uses.get(id.index),
        *last > id.index { *last } else { id.index }
    body.exclusive_loans.remember(slot, mark)
    for loan in mark..body.exclusive_loans.mark() { body.expire_loan_at(end, loan) }
    body.bind_local(take identifier, Local(entry.scalar, Binding.MutableAlias(slot), exclusive))
    body.record(id, Fact(present(ValueType.Concrete(Scalar.Unit)), present(Binding.Local(slot)), none))
    true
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
        if !has_else && count == 2u32 && pattern.kind.is(NodeKind.Name) {
            let second = node(parsed, child(parsed, item, 1u32))
            if second.kind.is(NodeKind.TypeName) || second.kind.is(NodeKind.TypeApply) ||
                second.kind.is(NodeKind.TypeTuple) || second.kind.is(NodeKind.TypeOptional) ||
                second.kind.is(NodeKind.TypePointer) || second.kind.is(NodeKind.TypeArray) {
                let resolved_sig = capture signature_type(context.types.store, context.sources, context.declarations, context.layouts,
                    context.mounts, context.libraries, context.owner.module_index, second, true, false, false, true)
                var decl_ty = match resolved_sig {
                    success(v) => present(ValueType.from_data(context.types.store, v)),
                    failure(error) => {
                        if let CheckPhase.Name = error.phase { throw error }
                        if second.kind.is(NodeKind.TypeApply), second.children.end > second.children.begin {
                            let base = node(parsed, child(parsed, second, 0u32))
                            if base.kind.is(NodeKind.TypeName),
                                let success(none) = capture annotation_nominal(context.sources, context.declarations,
                                    context.mounts, context.libraries, context.owner.module_index, base) {
                                throw CheckError(CheckPhase.Name, base.span, "unresolved or inaccessible type")
                            }
                        }
                        expected_value
                    }
                }
                if decl_ty.is_none() {
                    let sig_res = context.declarations[context.owner.module_index].functions[context.owner.index].result
                    if let present(prod) = context.types.store.product_of(sig_res) {
                        decl_ty = present(ValueType.Product(prod))
                    }
                }
                let idx = body.local_count
                body.local_count += 1usize
                if !value_is_owned(context, decl_ty) { let _ = body.addressed_locals.insert(idx + 0usize) }
                // A scalar with delayed initialization needs the same read
                // events and CFG pass as a local that can be moved.
                if let present(ValueType.Concrete(_)) = decl_ty {
                    let _ = body.taken_places.insert((false, idx))
                }
                body.bind_local(try name(bytes, parsed, pattern), Local(decl_ty, Binding.Local(idx), true))
                body.record(pattern_id, Fact(decl_ty, present(Binding.Local(idx)), none))
                let unit = present(ValueType.Concrete(Scalar.Unit))
                body.record(id, Fact(unit, present(Binding.Local(idx)), none))
                return unit
            }
        }
        if has_else {
            if count < 3u32 || count > 4u32 { throw unsupported(item.span) }
            let else_node = node(parsed, child(parsed, item, count - 1u32))
            let else_block = child(parsed, else_node, 0u32)
            let initializer = child(parsed, item, count - 2u32)
            let annotation = if count == 4u32 {
                let syntax = node(parsed, child(parsed, item, 1u32))
                let value = try signature_type(context.types.store, context.sources, context.declarations, context.layouts, context.mounts,
                    context.libraries, context.owner.module_index, syntax, true, false, false, true)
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
                        if !pattern.kind.is(NodeKind.PatternVariant) || arity == 0u32 { throw unsupported(pattern.span) }
                        let tag = node(parsed, child(parsed, pattern, 0u32)).span
                        let alternate = try optional_pattern(read bytes[tag.begin as usize..tag.end as usize], arity, pattern.span)
                        let pay_dt = if let_else_projecting, let mettle_types.CopyPayload.Product(p) = payload,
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
                        if !pattern.kind.is(NodeKind.PatternVariant) || arity == 0u32 { throw unsupported(pattern.span) }
                        let tag = node(parsed, child(parsed, pattern, 0u32)).span
                        let alternate = try optional_pattern(read bytes[tag.begin as usize..tag.end as usize], arity, pattern.span)
                        let index = if !alternate {
                            try bind_variant_payload(context, mut body, pattern, context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic(), true, writable)
                        } else { none }
                        body.record(pattern_id, Fact(none, present(Binding.TaggedPattern(alternate, index)), none))
                    },
                    ValueType.Outcome(outcome) => {
                        let arity = pattern.children.end - pattern.children.begin
                        if !pattern.kind.is(NodeKind.PatternVariant) || arity != 2u32 { throw unsupported(pattern.span) }
                        let tag = node(parsed, child(parsed, pattern, 0u32)).span
                        let spelling = read bytes[tag.begin as usize..tag.end as usize]
                        if spelling != b"success" && spelling != b"failure" { throw unsupported(pattern.span) }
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
                            if !pattern.kind.is(NodeKind.PatternVariant) || arity == 0u32 { throw unsupported(pattern.span) }
                            let tag = node(parsed, child(parsed, pattern, 0u32)).span
                            let alternate = try optional_pattern(read bytes[tag.begin as usize..tag.end as usize], arity, pattern.span)
                            let index = if !alternate {
                                try bind_variant_payload(context, mut body, pattern, store_to_data_type(context, payload_tid), true,
                                    writable || is_mut_borrow_expr(bytes, parsed, initializer))
                            } else { none }
                            body.record(pattern_id, Fact(none, present(Binding.TaggedPattern(alternate, index)), none))
                        } else if let present((ok_tid, err_tid)) = store.outcome_parts(tid) {
                            let arity = pattern.children.end - pattern.children.begin
                            if !pattern.kind.is(NodeKind.PatternVariant) || arity != 2u32 { throw unsupported(pattern.span) }
                            let tag = node(parsed, child(parsed, pattern, 0u32)).span
                            let spelling = read bytes[tag.begin as usize..tag.end as usize]
                            if spelling != b"success" && spelling != b"failure" { throw unsupported(pattern.span) }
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
                            if !pattern.kind.is(NodeKind.PatternVariant) || arity == 0u32 { throw unsupported(pattern.span) }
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
                                    throw unsupported(sub.span)
                                }
                            }
                        } else { throw unsupported(pattern.span) }
                    },
                    _ => { throw unsupported(pattern.span) }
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
            throw unsupported(pattern.span)
        }
        if !wildcard && !tuple && !pattern.kind.is(NodeKind.Name) { throw unsupported(pattern.span) }
        if tuple && writable { throw unsupported(pattern.span) }
        if count < 2u32 || count > 3u32 { throw unsupported(item.span) }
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
                                        let evaluated = match capture super.super.declaration.constants.scalar_expression(context, extent_id, Scalar.Usize) {
                                            success(v) => v,
                                            failure(se) => {
                                                if let CheckPhase.Name = se.phase {
                                                    throw CheckError(se.phase, extent.span, se.message)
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
                            let arr = mettle_types.ScalarArray(element, arr_count)
                            if arr.hosted_layout().is_none() {
                                throw CheckError(CheckPhase.Limit, syntax.span, "array size exceeds target address space")
                            }
                            present(ValueType.Array(arr))
                        } else {
                            let resolved = try signature_type(context.types.store, context.sources, context.declarations, context.layouts, context.mounts,
                                context.libraries, context.owner.module_index, elem, true, false, false, true)
                            let present(found) = context.types.store.slice_element_from_data(resolved) else { throw unsupported(syntax.span) }
                            // A byte element stays `Scalar(u8)`: `TrackedSlice(Byte, Anonymous)` is the plain `read [u8]` view, which accepts arrays.
                            let se = if let SliceElement.Byte = found { SliceElement.Scalar(Scalar.U8) } else { found }
                            present(ValueType.TrackedSlice(se, SliceBacking.Anonymous))
                        }
                    }
                }
            } else {
                let value = try signature_type(context.types.store, context.sources, context.declarations, context.layouts, context.mounts,
                    context.libraries, context.owner.module_index, syntax, true, false, false, true)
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
                                    throw unsupported(origin.span)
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
        let capture_mark = body.exclusive_loans.mark()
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
            try expression(context, mut body, initializer, reachable, view, false, annotation)
        }
        if let present(ValueType.Closure(closure)) = actual {
            if reachable && !wildcard && !tuple && body.exclusive_loans.mark() == capture_mark,
                let present(paths) = body.closure_loans.get(closure.index) {
                // Each copy needs its own last-use expiration, even if
                // the original closure binding is no longer used.
                for path in paths.as_slice() { body.exclusive_loans.acquire(path.0, path.1) }
            }
            if let present(ValueType.Callable(_)) = annotation {
                throw CheckError(CheckPhase.Type, item.span, "expected fn(), found capturing closure")
            }
            if let present(uses) = body.receiver_loan_uses.as_view(), !wildcard {
                let end = if let present(last) = uses.get(id.index) { *last } else { id.index }
                for slot in capture_mark..body.exclusive_loans.mark() {
                    body.expire_loan_at(end, slot)
                }
            }
        }
        let inject_callable = if let present(ValueType.Optional(mettle_types.CopyPayload.Callable(contract))) = annotation,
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
                if let ValueType.ReadProduct(_) = value { throw unsupported(pattern.span) }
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
                                    throw unsupported(sub.span)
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
                binding = present(Binding.TuplePattern)
            }
            let result = if actual.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            body.record(id, Fact(result, binding, none))
            return result
        }
        if reachable && !wildcard, let present(value) = scalar {
            if !writable, let present(fact) = checked_fact(body, ungroup(parsed, initializer)) {
                if let present(Binding.FunctionAddress(target)) = fact.binding {
                    let _ = body.exclusive_loans.call_targets.insert(index + 0usize, target)
                } else if let present(Binding.Local(previous)) = fact.binding,
                    let present(known) = body.exclusive_loans.call_targets.get(previous) {
                    let target = *known
                    let _ = body.exclusive_loans.call_targets.insert(index + 0usize, target)
                }
            }
            let erased = match value {
                ValueType.Erased(_) => true,
                ValueType.Store(tid) => store_erased_shape(context, tid).is_present(),
                _ => false
            }
            if erased {
                var source = initializer
                if let present(info) = body.erasures.get(initializer.index), let present(inner) = info.upcast,
                    let present(fact) = checked_fact(body, inner), let present(Binding.Local(slot)) = fact.binding {
                    if let present(previous) = body.exclusive_loans.erased_sources.get(slot) { source = *previous }
                    body.exclusive_loans.inherit_loans(slot)
                }
                let _ = body.exclusive_loans.erased_sources.insert(index + 0usize, source)
                body.exclusive_loans.remember(index, capture_mark)
                if let present(uses) = body.receiver_loan_uses.as_view() {
                    let end = if let present(last) = uses.get(id.index), *last > id.index { *last } else { id.index }
                    body.exclusive_loans.track_holder(index, capture_mark, end)
                    for loan in capture_mark..body.exclusive_loans.mark() { body.expire_loan_at(end, loan) }
                }
            }
            let product = match value {
                ValueType.Product(owner) | ValueType.RegionProduct(owner, _) => present(owner),
                ValueType.Store(tid) => store_product_id(context, tid),
                _ => none
            }
            if let ValueType.Optional(mettle_types.CopyPayload.Store(tid)) = value,
                context.types.store.is_view(tid) {
                try inherit_projection(context, mut body, initializer)
                body.exclusive_loans.remember(index, capture_mark)
                if let present(uses) = body.receiver_loan_uses.as_view() {
                    let end = if let present(last) = uses.get(id.index), *last > id.index { *last } else { id.index }
                    for loan in capture_mark..body.exclusive_loans.mark() { body.expire_loan_at(end, loan) }
                }
            }
            if let present(owner) = product {
                try inherit_projection(context, mut body, initializer)
                if body.exclusive_loans.mark() > capture_mark {
                    body.exclusive_loans.remember(index, capture_mark)
                    // Drop can read the borrowed fields even if the source
                    // contains no further explicit uses of the binding.
                    if context.declarations[owner.module_index].products[owner.index].destructor.is_none(),
                        let present(uses) = body.receiver_loan_uses.as_view() {
                        let end = if let present(last) = uses.get(id.index), *last > id.index { *last } else { id.index }
                        body.exclusive_loans.track_holder(index, capture_mark, end)
                        for loan in capture_mark..body.exclusive_loans.mark() { body.expire_loan_at(end, loan) }
                    } else {
                        let end = body.exclusive_loans.block_end
                        body.exclusive_loans.track_holder(index, capture_mark, end)
                    }
                }
            }
        }
        let declared = if reachable && !wildcard && !tuple { call_borrows(context, body, initializer) } else { none }
        var derived = if let present(borrow) = declared { present(borrow.0) } else { none }
        if derived.is_none(), let present(value) = scalar { derived = view_value(context, value) }
        if reachable && !wildcard && !tuple, let present(mode) = derived {
            let derived_mark = body.exclusive_loans.mark()
            try inherit_derived(context, mut body, initializer, mode, reachable, item.span)
            if let present(borrow) = declared, borrow.1 {
                let paths = try scalar_view_paths(context, body, initializer)
                for path in paths.as_slice() {
                    body.exclusive_loans.acquire(PlacePath(path.root, path.fields.as_slice().to_vec()), mode)
                }
            }
            if body.exclusive_loans.mark() > derived_mark {
                body.exclusive_loans.remember(index, capture_mark)
                if let present(uses) = body.receiver_loan_uses.as_view() {
                    let end = if let present(last) = uses.get(id.index), *last > id.index { *last } else { id.index }
                    for loan in derived_mark..body.exclusive_loans.mark() { body.expire_loan_at(end, loan) }
                }
            }
        }
        if reachable && !wildcard && !tuple {
            try check_viewed_move(context, body, initializer, scalar)
            if annotation.is_none() { try check_initializer_escape(context, body, initializer) }
            if let present(uses) = body.receiver_loan_uses.as_view(), let present(last) = uses.get(id.index), *last > id.index {
                try check_temporary_source(context, body, initializer)
            }
        }
        if reachable && !wildcard && !tuple {
            let selected_mark = body.exclusive_loans.mark()
            try hold_selected_borrows(context, mut body, initializer)
            if body.exclusive_loans.mark() > selected_mark {
                body.exclusive_loans.remember(index, capture_mark)
                if let present(uses) = body.receiver_loan_uses.as_view() {
                    let end = if let present(last) = uses.get(id.index), *last > id.index { *last } else { id.index }
                    for loan in selected_mark..body.exclusive_loans.mark() { body.expire_loan_at(end, loan) }
                }
            }
        }
        // `let _ =` drops an owned value at once, ending the borrows it held.
        if wildcard && reachable && !discard_place {
            for slot in capture_mark..body.exclusive_loans.mark() {
                body.exclusive_loans.release_temporary(slot)
            }
        }
        let local_type = if let present(ValueType.MutReceiverResult(product)) = scalar {
            let loan_local = index
            let _ = body.receiver_loan_locals.insert(loan_local)
            if reachable && !wildcard, let present(uses) = body.receiver_loan_uses.as_view() {
                let end = if let present(statement) = uses.get(id.index), *statement > id.index { *statement } else { id.index }
                for loan in capture_mark..body.exclusive_loans.mark() { body.expire_loan_at(end, loan) }
            }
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
            else if value_is_non_scalar(context, actual) || value_is_owned(context, scalar) { throw unsupported(item.span) }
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
            let is_mut_borrow = is_mut_borrow_expr(bytes, parsed, init_cursor)
            var local_binding = Binding.Local(index)
            if is_mut_ref, let present(ValueType.Integer(_) | ValueType.Concrete(_)) = local_type,
                let present(place) = checked_fact(body, child(parsed, node(parsed, init_cursor), 0u32)),
                let present(Binding.Local(source)) = place.binding {
                local_binding = Binding.MutableAlias(source)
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
            spelling != b"&=" && spelling != b"^=" && spelling != b"<<=" && spelling != b">>=" { throw unsupported(operator) }
        let lhs = child(parsed, item, 0)
        let rhs = child(parsed, item, 1)
        let target = node(parsed, ungroup(parsed, lhs))
        if let present((source, payload)) = try optional_cell_deref(context, body, lhs, body.unsafe_context) {
            if !simple { throw unsupported(operator) }
            let expected = ValueType.Optional(mettle_types.CopyPayload.Product(payload))
            let actual = try expression(context, mut body, rhs, reachable, false, false, present(expected))
            try require_value_type(context, mut body, actual, expected, target.span)
            let result = if actual.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            body.record(id, Fact(result, present(Binding.ReplaceOptionalCell(source, payload)), none))
            return result
        }
        if let present((product, member, expected)) = try constructor_field(context, body, target) {
            if !simple { throw unsupported(operator) }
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
                    if !borrowed.writable { throw CheckError(CheckPhase.Ownership, target.span, "cannot write through a read view") }
                    let empty = [0usize; 0]
                    try body.check_unloaned(PlaceRoot(false, source), read empty[..], target.span, reachable)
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
                        throw CheckError(CheckPhase.Ownership, u_op, "cannot write through a read view")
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
                        throw CheckError(CheckPhase.Ownership, u_op, "cannot write through a read view")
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
                        ValueType.ReadProduct(_) => throw CheckError(CheckPhase.Type, node(parsed, ptr_id).span, "cannot write through a read view"),
                        ValueType.Store(tid) => {
                            if let present((pointee, _, is_mut)) = store_deref_info(context, tid) {
                                if !is_mut {
                                    throw CheckError(CheckPhase.Ownership, target.span, "cannot write through a read view")
                                }
                                present(store_value_type(context, pointee))
                            } else { present(ValueType.Store(tid)) }
                        },
                        other => present(other)
                    }
                } else { none }
                let rv = try expression(context, mut body, rhs, reachable && pv.is_present(), false, false, expected_rhs, false, false, true)
                if let present(exp_r) = expected_rhs {
                    try require_value_type(context, mut body, rv, exp_r, node(parsed, rhs).span)
                    if !simple {
                        let present(scalar) = value_scalar(context, mut body, exp_r) else { throw unsupported(operator) }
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
            let present(place) = try checked_place(context, mut body, root_base) else { throw unsupported(target.span) }
            let base_val = if root_base.index == base.index { place.target.scalar }
                else { try expression(context, mut body, base, reachable, false, false, none, false, false, true) }
            let indexed = match base_val {
                present(ValueType.Array(_)) => Binding.ArrayIndex(true),
                present(ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(PointerAccess.Mut)) => Binding.MutableSliceIndex,
                present(ValueType.Product(prod) | ValueType.ReadProduct(prod)) => Binding.ListIndex(prod),
                present(ValueType.TrackedSlice(SliceElement.Byte, _) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)) =>
                    if node(parsed, ungroup(parsed, base)).kind.is(NodeKind.Field) && place.path.root.parameter &&
                        place.target.writable && !place.read_only { Binding.MutableSliceIndex }
                    else { throw CheckError(CheckPhase.Ownership, target.span, "cannot write through a read slice") },
                present(ValueType.TrackedSlice(SliceElement.Product(_), SliceBacking.Anonymous)) => throw unsupported(target.span),
                present(ValueType.TrackedSlice(_, _)) => Binding.ArrayIndex(true),
                present(ValueType.Store(tid)) => {
                    if let present((_, _, writable)) = store_index_info(context, tid) {
                        if !writable {
                            throw CheckError(CheckPhase.Ownership, target.span, "cannot write through a read slice")
                        }
                        if store_is_bytes(context, tid) { Binding.MutableSliceIndex } else { Binding.ArrayIndex(true) }
                    } else if let present(prod) = store_product_id(context, tid) {
                        Binding.ListIndex(prod)
                    } else { throw unsupported(target.span) }
                },
                _ => throw unsupported(target.span)
            }
            let expected = try expression(context, mut body, lhs, reachable)
            let actual = try expression(context, mut body, rhs, reachable && expected.is_present(), false, false,
                if simple { expected } else { none })
            try body.check_unloaned(place.path.root, place.path.fields.as_slice(), target.span, reachable && actual.is_present())
            if place.read_only { throw CheckError(CheckPhase.Ownership, target.span, "cannot write through a read parameter") }
            let is_mut_slice = if let Binding.MutableSliceIndex = indexed { true } else { false }
            if !place.target.writable && !is_mut_slice {
                throw CheckError(CheckPhase.Type, target.span, "cannot assign immutable binding more than once")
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
                    if let ConstantType.StaticScalar(scalar, slot) = constant.ty {
                        if !constant.mutable {
                            throw CheckError(CheckPhase.Ownership, target.span, "cannot write to immutable static storage")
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
                        throw CheckError(CheckPhase.Ownership, target.span, "cannot write to immutable static storage")
                    }
                    throw CheckError(CheckPhase.Type, target.span, "cannot assign immutable binding")
                }
                throw CheckError(CheckPhase.Name, target.span, "unresolved value")
            }
            throw unsupported(target.span)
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
            try body.check_unloaned(place.path.root, place.path.fields.as_slice(), target.span, reachable)
            if reachable {
                let key = body.exclusive_loans.field_path(place.path.fields.as_slice())
                try super.places.write_view(mut body, place.path.root, key, source.path, mode, true, input.span)
            }
            if !source.path.root.parameter { let _ = body.addressed_locals.insert(source.path.root.index + 0usize) }
            body.record(rhs, Fact(present(ValueType.from_result(context.types.store, view)), present(Binding.BorrowReceiver(operand)), none))
            return finish_expression(mut body, id, present(ValueType.Concrete(Scalar.Unit)), present(found.binding), byte_view)
        }
        let rhs_mark = body.exclusive_loans.mark()
        let actual = try expression(context, mut body, rhs, reachable, false, false,
            if simple { found.scalar } else { none })
        try body.check_unloaned(place.path.root, place.path.fields.as_slice(), target.span, reachable && actual.is_present())
        if place.read_only {
            throw CheckError(CheckPhase.Ownership, target.span, "cannot write through a read parameter")
        }
        if let present(expected) = found.scalar {
            let check_expected = if let ValueType.Text(SliceBacking.Static) = expected, !place.path.fields.is_empty(),
                let present(av) = actual, av.is_text() {
                ValueType.Text(SliceBacking.Anonymous)
            } else { expected }
            if !coerce_placeholder_value(context, mut body, rhs, actual, check_expected) {
                try require_value_type(context, mut body, actual, check_expected, item.span)
            }
            if !simple {
                if value_is_non_scalar(context, expected) { throw unsupported(operator) }
                if let present(scalar) = value_scalar(context, mut body, expected), scalar.integer_width() == 0u32 {
                    throw CheckError(CheckPhase.Type, item.span, "operator is not available for this scalar type")
                }
            }
        } else if actual.is_present() {
            throw CheckError(CheckPhase.Type, item.span, "assignment requires a value of type Never")
        }
        if !found.writable {
            throw CheckError(CheckPhase.Type, item.span, "cannot assign immutable binding more than once")
        }
        if reachable && simple, let present(ValueType.Product(_) | ValueType.RegionProduct(_, _) | ValueType.Store(_)) = actual {
            try inherit_projection(context, mut body, rhs)
            let copy_from = if !body.loops.is_empty() { try checked_place(context, mut body, ungroup(parsed, rhs)) } else { none }
            let rhs_end = body.exclusive_loans.mark()
            let incoming = body.exclusive_loans.snapshot(rhs_mark)
            var replaced = alloc.hash_map.Set<(usize, usize)>()
            for loan in incoming.as_slice() {
                if loan.holder.is_present() { continue }
                let present(suffix) = loan.field else { continue }
                let key = body.exclusive_loans.prefix_path(place.path.fields.as_slice(), suffix)
                if let present(from_place) = copy_from.as_view(), !from_place.path.root.parameter {
                    let from_key = body.exclusive_loans.prefix_path(from_place.path.fields.as_slice(), suffix)
                    let _ = body.exclusive_loans.transfers.insert((item.span.begin, place.path.root.index, key),
                        (from_place.path.root.index, from_key))
                }
                let source = body.exclusive_loans.source_path(loan)
                let first = replaced.insert((place.path.root.index, key))
                try super.places.write_view(mut body, place.path.root, key, source, loan.mode, first, item.span, false)
            }
            for slot in rhs_mark..rhs_end {
                body.exclusive_loans.release_temporary(slot)
            }
        }
        binding = present(found.binding)
        if actual.is_present() && found.scalar.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
    }
    finish_expression(mut body, id, scalar, binding, byte_view)
}

// Whether a bound value still refers to storage owned elsewhere, and if so
// whether that access is exclusive.
fn view_value<region r>(read context: Context<region r>, value: ValueType): LoanMode? {
    match value {
        ValueType.ScalarView(_, mutable) => present(if mutable { LoanMode.Exclusive } else { LoanMode.Shared }),
        ValueType.ReadProduct(_) | ValueType.ReadByteProduct(_) | ValueType.RegionProduct(_, _) | ValueType.Erased(_) | ValueType.TrackedSlice(_, _) => present(LoanMode.Shared),
        ValueType.MutReceiverResult(_) => present(LoanMode.Exclusive),
        ValueType.Store(tid) | ValueType.Optional(mettle_types.CopyPayload.Store(tid)) => {
            if let present((_, false, exclusive)) = store_deref_info(context, tid) {
                present(if exclusive { LoanMode.Exclusive } else { LoanMode.Shared })
            } else if context.types.store.is_view(tid) || store_erased_shape(context, tid).is_present() {
                present(LoanMode.Shared)
            } else { none }
        },
        _ => none
    }
}

// A declared borrow result is loaded as a plain value by the type checker, so
// the callee's signature is what says the value still refers to its sources.
internal fn call_borrows<region r>(read context: Context<region r>, read body: Body, initializer: NodeId): (LoanMode, bool)? {
    let parsed = read context.source.syntax
    let present(fact) = checked_fact(body, ungroup(parsed, initializer)) else { return none }
    let present(Binding.Function(target) | Binding.ValueReceiverCall(target) | Binding.ThrowingCall(target, _, _)) = fact.binding else { return none }
    let scope = read context.declarations[target.module_index]
    let signature = read scope.functions[target.index]
    if let present((_, access)) = context.types.store.scalar_place(signature.result) {
        return present((if let PointerAccess.Mut = access { LoanMode.Exclusive } else { LoanMode.Shared }, true))
    }
    if scope.view_sources.get(signature.declaration.index).is_present() || signature.result_source.is_present() ||
        context.types.store.region_parameter_of(signature.result).is_present() { return present((LoanMode.Shared, false)) }
    // A borrow declared inside an optional or tuple result only shows in the syntax.
    if target.module_index != context.owner.module_index { return none }
    let function = node(parsed, signature.declaration)
    for pos in function.children.begin..function.children.end {
        let part = node(parsed, parsed.children[pos as usize])
        if part.kind.is(NodeKind.Parameters) || part.kind.is(NodeKind.Block) || part.kind.is(NodeKind.Name) { continue }
        let text = read context.source.bytes.as_slice()[part.span.begin as usize..part.span.end as usize]
        var borrows = false
        var exclusive = false
        for at in 0usize..text.len() {
            if at + 6usize > text.len() { break }
            if read text[at..at + 6usize] == b" from " { borrows = true }
            if read text[at..at + 4usize] == b"mut " { exclusive = true }
        }
        if borrows { return present((if exclusive { LoanMode.Exclusive } else { LoanMode.Shared }, false)) }
    }
    none
}

// A value derived from a holder keeps the holder's sources borrowed for as
// long as the value is used, even after the holder's own last use.
fn inherit_derived<region r>(read context: Context<region r>, mut body: Body, initializer: NodeId,
    mode: LoanMode, reachable: bool, span: Span): Unit throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let operand = ungroup(parsed, initializer)
    var pending = alloc.vec.from_array([operand])
    while let present(next) = pending.pop() {
        let item = node(parsed, next)
        if item.kind.is(NodeKind.Closure) { continue }
        if item.kind.is(NodeKind.Field) {
            if item.children.end > item.children.begin {
                let base = parsed.children[item.children.begin as usize]
                pending.push(base)
            }
            continue
        }
        if item.kind.is(NodeKind.Name) {
            if let present(entry) = context.resolve(body, try name(bytes, parsed, item)),
                let Binding.Local(slot) | Binding.MutableAlias(slot) = entry.binding {
                body.exclusive_loans.inherit_loans(slot)
            }
            continue
        }
        for pos in item.children.begin..item.children.end {
            let part = parsed.children[pos as usize]
            pending.push(part)
        }
    }
    var projected = operand
    while node(parsed, projected).kind.is(NodeKind.Field) { projected = ungroup(parsed, child(parsed, node(parsed, projected), 0u32)) }
    let call = node(parsed, projected)
    if !call.kind.is(NodeKind.Call) { return }
    let callee = node(parsed, child(parsed, call, 0u32))
    if !callee.kind.is(NodeKind.Field) { return }
    let subject = ungroup(parsed, child(parsed, callee, 0u32))
    if !node(parsed, subject).kind.is(NodeKind.Name) && !node(parsed, subject).kind.is(NodeKind.Field) { return }
    let present(place) = try checked_place(context, mut body, subject) else { return }
    let root = place.path.root
    var stored_exclusive = false
    if !root.parameter {
        let empty = alloc.vec.List<usize>()
        let carried = body.exclusive_loans.projected(root.index, empty.as_slice())
        for loan in carried.as_slice() {
            if let LoanMode.Exclusive = loan.mode { stored_exclusive = true }
        }
    }
    if !stored_exclusive && body.view_arguments.get((projected.index, 0usize)).is_none() { return }
    if reachable {
        body.exclusive_loans.acquire(PlacePath(root, place.path.fields.as_slice().to_vec()), mode)
    }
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
        if try super.calls.borrows_local(context, body, current) {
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

// Names bound inside an expression or block.
fn declared_names(read source: SourceFile, root: NodeId): Set<alloc.vec.List<u8>> {
    let parsed = read source.syntax
    var declared = Set<alloc.vec.List<u8>>()
    var pending = alloc.vec.from_array([root])
    while let present(next) = pending.pop() {
        let item = node(parsed, next)
        if item.kind.is(NodeKind.Closure) { continue }
        if (item.kind.is(NodeKind.Binding) || item.kind.is(NodeKind.Condition)) && item.children.begin < item.children.end {
            let pattern = node(parsed, child(parsed, item, 0u32))
            if pattern.kind.is(NodeKind.Name),
                let present(word) = parsed.tokens[pattern.tokens.begin as usize].identifier(source.bytes.as_slice()) {
                let _ = declared.insert(word.as_slice().to_vec())
            }
        }
        for pos in item.children.begin..item.children.end {
            let part = parsed.children[pos as usize]
            pending.push(part)
        }
    }
    take declared
}

fn borrows_declared(read source: SourceFile, id: NodeId, read declared: Set<alloc.vec.List<u8>>): bool throws CheckError {
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let item = node(parsed, ungroup(parsed, id))
    if !item.kind.is(NodeKind.Unary) { return false }
    let op = try operator_span(parsed, item)
    let word = read bytes[op.begin as usize..op.end as usize]
    if word != b"mut" && word != b"read" { return false }
    let operand = node(parsed, ungroup(parsed, child(parsed, item, 0u32)))
    if !operand.kind.is(NodeKind.Name) { return false }
    let spelling = try name(bytes, parsed, operand)
    declared.contains(spelling)
}

// A block, loop or branch cannot hand out a borrow of a local it declares.
fn check_initializer_escape<region r>(read context: Context<region r>, read body: Body,
    initializer: NodeId): Unit throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let outer = node(parsed, ungroup(parsed, initializer))
    if !outer.kind.is(NodeKind.Block) && !outer.kind.is(NodeKind.Loop) && !outer.kind.is(NodeKind.While) &&
        !outer.kind.is(NodeKind.If) && !outer.kind.is(NodeKind.Match) { return }
    let declared = declared_names(context.source, ungroup(parsed, initializer))
    if declared.is_empty() { return }
    var pending = alloc.vec.from_array([ungroup(parsed, initializer)])
    while let present(next) = pending.pop() {
        let at = ungroup(parsed, next)
        let item = node(parsed, at)
        let count = item.children.end - item.children.begin
        if count == 0u32 { continue }
        if item.kind.is(NodeKind.Block) {
            let tail = parsed.children[(item.children.end - 1u32) as usize]
            pending.push(tail)
        } else if item.kind.is(NodeKind.If) {
            for pos in (item.children.begin + 1u32)..item.children.end {
                let part = parsed.children[pos as usize]
                pending.push(part)
            }
        } else if item.kind.is(NodeKind.Match) {
            for pos in (item.children.begin + 1u32)..item.children.end {
                let arm = node(parsed, parsed.children[pos as usize])
                if arm.children.begin == arm.children.end { continue }
                let part = parsed.children[(arm.children.end - 1u32) as usize]
                pending.push(part)
            }
        } else if item.kind.is(NodeKind.Loop) || item.kind.is(NodeKind.While) {
            var inner = alloc.vec.from_array([at])
            while let present(walk) = inner.pop() {
                let part = node(parsed, walk)
                if part.kind.is(NodeKind.Closure) { continue }
                if part.kind.is(NodeKind.Break), part.children.begin < part.children.end {
                    let value = parsed.children[(part.children.end - 1u32) as usize]
                    if try borrows_declared(context.source, value, declared) {
                        throw CheckError(CheckPhase.Ownership, part.span, "access or storage conflicts with a live read loan")
                    }
                }
                for pos in part.children.begin..part.children.end {
                    let nested = parsed.children[pos as usize]
                    inner.push(nested)
                }
            }
        } else if try borrows_declared(context.source, at, declared) {
            throw CheckError(CheckPhase.Ownership, item.span, "access or storage conflicts with a live read loan")
        } else if item.kind.is(NodeKind.Call) {
            let present(fact) = checked_fact(body, at) else { continue }
            let callee = node(parsed, child(parsed, item, 0u32))
            if callee.kind.is(NodeKind.Field), let present(ValueType.RegionProduct(_, _)) = fact.scalar {
                let subject = node(parsed, ungroup(parsed, child(parsed, callee, 0u32)))
                if subject.kind.is(NodeKind.Name) {
                    let spelling = try name(bytes, parsed, subject)
                    if declared.contains(spelling) {
                        throw CheckError(CheckPhase.Ownership, item.span, "access or storage conflicts with a live read loan")
                    }
                }
            }
            // A future keeps the borrows its arguments were created from.
            let present(Binding.Function(target)) = fact.binding else { continue }
            if !context.declarations[target.module_index].async_functions.contains_key(target.index) { continue }
            let arguments = node(parsed, child(parsed, item, 1u32))
            for pos in arguments.children.begin..arguments.children.end {
                if try borrows_declared(context.source, parsed.children[pos as usize], declared) {
                    throw CheckError(CheckPhase.Ownership, item.span, "access or storage conflicts with a live read loan")
                }
            }
        }
    }
}

// A constructor that stores a borrow of a block local must not also reach a
// binding that outlives the block, directly or through its destructor.
fn check_stored_escape<region r>(read context: Context<region r>, read body: Body, block: NodeId): Unit throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let item = node(parsed, block)
    let declared = declared_names(context.source, block)
    if declared.is_empty() { return }
    for index in item.children.begin..item.children.end {
        let statement = node(parsed, parsed.children[index as usize])
        if statement.children.end - statement.children.begin < 2u32 { continue }
        var outlives = false
        if statement.kind.is(NodeKind.Assign) {
            let target = node(parsed, child(parsed, statement, 0u32))
            if !target.kind.is(NodeKind.Name) { continue }
            let spelling = try name(bytes, parsed, target)
            outlives = !declared.contains(spelling)
        } else if !statement.kind.is(NodeKind.Binding) { continue }
        let value = ungroup(parsed, parsed.children[(statement.children.end - 1u32) as usize])
        let call = node(parsed, value)
        if !call.kind.is(NodeKind.Call) { continue }
        let present(fact) = checked_fact(body, value) else { continue }
        let present(Binding.Construct(product)) = fact.binding else { continue }
        let destroys = context.declarations[product.module_index].products[product.index].destructor_function.is_present()
        let arguments = node(parsed, child(parsed, call, 1u32))
        var inner = false
        var reaches_outer = false
        for pos in arguments.children.begin..arguments.children.end {
            let argument = parsed.children[pos as usize]
            if try borrows_declared(context.source, argument, declared) { inner = true; continue }
            let given = node(parsed, ungroup(parsed, argument))
            if given.kind.is(NodeKind.Unary), given.children.begin < given.children.end {
                let op = try operator_span(parsed, given)
                if read bytes[op.begin as usize..op.end as usize] == b"mut" { reaches_outer = true }
            }
        }
        if inner && (outlives || (destroys && reaches_outer)) {
            let at = Span(item.span.source, item.span.end - 1u32, item.span.end)
            throw CheckError(CheckPhase.Ownership, at, "access or storage conflicts with a live read loan")
        }
    }
}

// Borrows written in the value positions of a branch or wrapper stay live
// with the binding that receives whichever one is selected.
fn hold_selected_borrows<region r>(read context: Context<region r>, mut body: Body, initializer: NodeId): Unit throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let outer = node(parsed, ungroup(parsed, initializer))
    if !outer.kind.is(NodeKind.If) && !outer.kind.is(NodeKind.Match) && !outer.kind.is(NodeKind.Present) { return }
    var pending = alloc.vec.from_array([ungroup(parsed, initializer)])
    while let present(next) = pending.pop() {
        let at = ungroup(parsed, next)
        let item = node(parsed, at)
        let count = item.children.end - item.children.begin
        if count == 0u32 { continue }
        if item.kind.is(NodeKind.Return) || item.kind.is(NodeKind.Throw) ||
            item.kind.is(NodeKind.Break) || item.kind.is(NodeKind.Continue) ||
            item.kind.is(NodeKind.Call) { continue }
        if item.kind.is(NodeKind.Unary) {
            let op = try operator_span(parsed, item)
            let word = read bytes[op.begin as usize..op.end as usize]
            if word != b"mut" && word != b"read" { continue }
            let operand = ungroup(parsed, child(parsed, item, 0u32))
            if !node(parsed, operand).kind.is(NodeKind.Name) { continue }
            let present(entry) = context.resolve(body, try name(bytes, parsed, node(parsed, operand))) else { continue }
            let present(root) = place_key(entry.binding) else { continue }
            body.exclusive_loans.acquire(PlacePath(root, alloc.vec.List<usize>()),
                if word == b"mut" { LoanMode.Exclusive } else { LoanMode.Shared })
            continue
        }
        if item.kind.is(NodeKind.Block) {
            let tail = parsed.children[(item.children.end - 1u32) as usize]
            if !node(parsed, tail).semicolon { pending.push(tail) }
            continue
        }
        let first = if item.kind.is(NodeKind.If) || item.kind.is(NodeKind.Match) { 1u32 } else { 0u32 }
        for pos in (item.children.begin + first)..item.children.end {
            var part = parsed.children[pos as usize]
            if item.kind.is(NodeKind.Match) {
                let arm = node(parsed, part)
                if arm.children.begin == arm.children.end { continue }
                part = parsed.children[(arm.children.end - 1u32) as usize]
            }
            pending.push(part)
        }
    }
}

// An owned value cannot be moved out through a view of it.
fn check_viewed_move<region r>(read context: Context<region r>, read body: Body, initializer: NodeId,
    value: ValueType?): Unit throws CheckError {
    let present(ValueType.Product(_)) = value else { return }
    if !value_is_owned(context, value) { return }
    let parsed = read context.source.syntax
    let outer = node(parsed, ungroup(parsed, initializer))
    if !outer.kind.is(NodeKind.Unary) { return }
    let op = try operator_span(parsed, outer)
    if read context.source.bytes.as_slice()[op.begin as usize..op.end as usize] != b"*" { return }
    let operand = ungroup(parsed, child(parsed, outer, 0u32))
    let present(fact) = checked_fact(body, operand) else { return }
    let aliased = if let present(Binding.MutableAlias(_)) = fact.binding { true } else { false }
    let viewed = if let present(ValueType.ReadProduct(_) | ValueType.MutReceiverResult(_)) = fact.scalar { true } else { false }
    if aliased || viewed {
        throw CheckError(CheckPhase.Ownership, outer.span, "cannot move out of a viewed place")
    }
}

// A borrowed result cannot outlive an owned temporary it was taken from.
fn check_temporary_source<region r>(read context: Context<region r>, read body: Body,
    initializer: NodeId): Unit throws CheckError {
    let parsed = read context.source.syntax
    let at = ungroup(parsed, initializer)
    let present(fact) = checked_fact(body, at) else { return }
    let present(Binding.Function(target) | Binding.ValueReceiverCall(target)) = fact.binding else { return }
    let signature = read context.declarations[target.module_index].functions[target.index]
    if !context.types.store.is_place(signature.result) { return }
    for slot in 0usize..signature.parameters.len() {
        let present(argument) = body.view_arguments.get((at.index, slot)) else { continue }
        let source = ungroup(parsed, *argument)
        if !node(parsed, source).kind.is(NodeKind.Call) { continue }
        let present(temporary) = checked_fact(body, source) else { continue }
        if let present(ValueType.Product(_)) = temporary.scalar, value_is_owned(context, temporary.scalar) {
            throw CheckError(CheckPhase.Ownership, node(parsed, at).span, "access or storage conflicts with a live read loan")
        }
    }
}

fn inherit_projection<region r>(read context: Context<region r>, mut body: Body, id: NodeId): Unit throws CheckError {
    let parsed = read context.source.syntax
    let operand = ungroup(parsed, id)
    if let present(fact) = checked_fact(body, operand),
        let present(Binding.Local(slot) | Binding.TakeOwned(false, slot)) = fact.binding {
        body.exclusive_loans.inherit_loans(slot)
    } else if node(parsed, operand).kind.is(NodeKind.Field),
        let present(place) = try checked_place(context, mut body, operand), !place.path.root.parameter {
        let saved = body.exclusive_loans.projected(place.path.root.index, place.path.fields.as_slice())
        body.exclusive_loans.resume(saved)
    }
}

// A block can return a holder by name or construct it in the tail
// expression. Only loans carried by that value cross the scope boundary.
internal fn carry_result<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    value: ValueType?, mark: usize, boundary: usize): Unit throws CheckError {
    let present(ValueType.Product(_) | ValueType.RegionProduct(_, _) | ValueType.Optional(_) |
        ValueType.Store(_) | ValueType.MutReceiverResult(_)) = value else { return }
    let parsed = read context.source.syntax
    try inherit_projection(context, mut body, id)
    try body.exclusive_loans.check_escape(mark, boundary, node(parsed, id).span)
}

internal fn check_block<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode, id: NodeId,
    reachable: bool, byte_view: bool, expected_value: ValueType?): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let scalar = {
        let mark = body.shadows.len()
        let loan_mark = body.exclusive_loans.mark()
        let local_mark = body.local_count
        let outer_start = body.exclusive_loans.block_start
        let outer_end = body.exclusive_loans.block_end
        body.exclusive_loans.block_start = local_mark
        body.exclusive_loans.block_end = id.index
        let outer_initializer = body.receiver_loan_initializer
        let outer_uses = core.mem.replace(mut body.receiver_loan_uses, none)
        var tail_loans = alloc.vec.List<super.loans.HeldLoan>()
        var result = present(ValueType.Concrete(Scalar.Unit))
        for index in item.children.begin..item.children.end {
            let id = parsed.children[index as usize]
            let statement = node(parsed, id)
            body.receiver_loan_initializer = try receiver_loan_initializer(bytes, parsed, statement)
            let possible_transfer = (body.exclusive_loans.has_carried() || !body.closure_loans.is_empty()) &&
                statement.kind.is(NodeKind.Binding) &&
                statement.children.end - statement.children.begin >= 2u32
            if (body.receiver_loan_initializer.is_present() || possible_transfer) && body.receiver_loan_uses.is_none() {
                body.receiver_loan_uses = present(receiver_loan_uses(context.source, item))
            }
            let semicolon = statement.semicolon
            let tail = !semicolon && index + 1u32 == item.children.end
            let statement_mark = body.exclusive_loans.mark()
            let write_mark = body.exclusive_loans.writes.len()
            let scalar = try expression(context, mut body, id, reachable && result.is_present(),
                byte_view && tail, false, if tail { expected_value } else { none })
            if statement.kind.is(NodeKind.Block) {
                let writes = super.places.drain_view_writes(mut body, write_mark)
                let empty = alloc.vec.List<super.loans.ViewWrite>()
                try super.places.join_view_writes(mut body, writes, empty, reachable && scalar.is_present(), false)
            }
            if tail && reachable && result.is_present(),
                let present(ValueType.Product(_) | ValueType.RegionProduct(_, _) | ValueType.Optional(_) |
                    ValueType.Store(_) | ValueType.MutReceiverResult(_)) = scalar {
                try carry_result(context, mut body, id, scalar, statement_mark, local_mark)
                tail_loans = body.exclusive_loans.snapshot(statement_mark)
            }
            if reachable && result.is_present() && statement.kind.is(NodeKind.Binding),
                statement.children.end - statement.children.begin >= 2u32,
                let present(binding) = checked_fact(body, id), let present(Binding.Local(slot)) = binding.binding {
                let initializer = parsed.children[(statement.children.end - 1u32) as usize]
                if let present(value) = checked_fact(body, initializer), let present(ValueType.ScalarView(_, false)) = value.scalar {
                    let pattern = node(parsed, child(parsed, statement, 0u32))
                    if pattern.kind.is(NodeKind.Name) {
                        if body.receiver_loan_uses.is_none() {
                            body.receiver_loan_uses = present(receiver_loan_uses(context.source, item))
                        }
                        let paths = try scalar_view_paths(context, body, initializer)
                        let _ = body.scalar_view_initializers.insert(slot, initializer)
                        if let present(uses) = body.receiver_loan_uses.as_view(), let present(last) = uses.get(id.index),
                            *last > id.index {
                            let end = *last
                            for path in paths.as_slice() {
                                try body.check_unloaned(path.root, path.fields.as_slice(), statement.span, true, LoanMode.Shared)
                                body.exclusive_loans.acquire(path, LoanMode.Shared)
                                body.expire_receiver_loan_at(end)
                            }
                        }
                    }
                }
            }
            if let present(expiring) = body.receiver_loan_expirations.remove(id.index) {
                for (slot, serial) in expiring.as_slice() { body.exclusive_loans.release_if_current(slot, serial) }
            }
            if result.is_present() {
                result = if scalar.is_present() && semicolon { present(ValueType.Concrete(Scalar.Unit)) } else { scalar }
            }
        }
        if let present(ValueType.Closure(closure)) = result,
            let present(fact) = checked_fact(body, closure),
            let present(Binding.Closure(writes, _, present(slot))) = fact.binding, slot >= local_mark {
            let at = Span(item.span.source, item.span.end - 1u32, item.span.end)
            throw CheckError(CheckPhase.Ownership, at, if writes {
                "access or storage conflicts with a live exclusive loan"
            } else { "access or storage conflicts with a live read loan" })
        }
        if reachable { try check_stored_escape(context, body, id) }
        body.exclusive_loans.block_start = outer_start
        body.exclusive_loans.block_end = outer_end
        body.receiver_loan_initializer = outer_initializer
        body.receiver_loan_uses = take outer_uses
        body.restore_scope(mark)
        body.exclusive_loans.release_to(loan_mark)
        body.exclusive_loans.expire_pins(local_mark)
        body.exclusive_loans.resume(tail_loans)
        result
    }
    finish_expression(mut body, id, scalar, none, byte_view)
}
