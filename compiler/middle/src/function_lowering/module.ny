import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import nylon_frontend.{ BodyFacts, CheckedModule, IntegerMethod, SourceModule, source_file }
import nylon_frontend as frontend
import nylon_ir.{ Assembly, Block, ExtOp, Function, Instruction, Operation, OwnedRoot }
import nylon_syntax.{ Kind, NodeKind }
import nylon_types.{ DataType, EnumId, ProductId, Scalar, SliceBacking }
import super.initialization.verify_initialization
import super.coercions.{ coerce_value_to }
import super.intrinsics.{ lower_pointer_method }
import super.intrinsics.pointer_intrinsics.{ lower_ptr_intrinsic }
import super.expressions.{ evaluate, schedule_erasure }
import super.control_flow.conditionals.{ lower_if_guard, lower_if_optional }
import super.control_flow.for_loops.{ lower_for_start, lower_for_array, lower_for_windows }
import super.control_flow.loops.{ lower_loop_body, lower_while_single, lower_while_clause, lower_while_guard, lower_transfer }
import super.values.{ lower_aggregate_work, lower_value_work }
import super.values.assignment.{ lower_assignment }
import super.places.{ lower_place_work }
import super.coroutine.{ CoroutinePlan, init_async_entry, lower_await }
import super.match_arms.{ lower_match }
import super.patterns.{ field_data_type, lower_pattern_work, split_owned_product }
import super.{ Builder, LocalEvent, LocalValue, LoopFrame, LoweringError, PendingBlock, Value, Work }
import super.collections.{ lower_to_vec, lower_unwrap_outcome }
import super.initialization_checks.{ private_error }
import super.operand_helpers.{ parameter_value }
import super.value_helpers.{ child, owns_value, value_type }
import super.zero_values.{ emit_zero_value }
import work_handlers.{ work_guard_branch, work_jump, work_optional_member }
import nylon_frontend.{ Binding, MutArgument }
import nylon_ir.{ Bitwise, Comparison, StaticId, Terminator }
import nylon_types.{ CopyPayload, Pointee, PointerAccess }
import super.places.{ storage_place }
import super.program_lowering.{ unsize_owner }
import super.value_helpers.{ branch_view }

internal module work_handlers;

internal fn lower_function(read sources: List<SourceModule>, owner: usize, read expressions: BodyFacts, read signature: frontend.Function,
    read checked: List<CheckedModule>, mut store: nylon_types.TypeStore, read arrays: Map<usize, usize>,
    take async_setup: (CoroutinePlan, ProductId, EnumId, DataType?, List<DataType>, DataType)? = none,
    closure_env: ProductId? = none): Function throws LoweringError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let span = parsed.nodes[signature.body.index as usize].span
    let constructed = if signature.result_source.is_none() && parsed.nodes[signature.declaration.index as usize].kind.is(NodeKind.Constructor),
        let present(id) = store.mut_product_place(signature.result) {
        present(id)
    } else { none }
    let param_slots = if let present(setup) = async_setup.as_view() { setup.4.len() } else { signature.parameters.len() }
    var local_indices = List<usize?>()
    local_indices.resize(signature.local_count + param_slots, none)
    let split_targets = super.places.split_bindings(source, parsed, expressions, signature.local_count)
    let cell_products = super.places.collect_cell_products(sources, checked)
    var builder = Builder(List<PendingBlock>(), 0usize, List<Value>(), List<LocalValue>(), take local_indices,
        List<Work>(), List<LoopFrame>(), none, List<OwnedRoot>(), List<List<(usize, usize)>>(), Map<usize, (usize, usize?)>(), take split_targets, Map<usize, (usize, usize, usize)>(),
        Map<usize, (usize, usize)>(), Set<usize>(), 0x4000_0000usize, false,
        List<usize>(), take cell_products, none, none, DataType.from_scalar(Scalar.Unit), mut store)
    let _ = builder.add_block(List<DataType>(), span)
    if let present(cursor) = expressions.variadic_cursor {
        let cursor_type = builder.types.va_list_data()
        let initial = try emit_zero_value(mut builder, checked, cursor_type, span)
        builder.values.push(initial)
        try builder.protect(cursor_type, span)
        let cursor_root = try builder.pop_value(span)
        let present(root) = cursor_root.root else { throw LoweringError.Inconsistent(span) }
        let place = try builder.read_value(cursor_root, span, true)
        builder.emit(Operation.Ext(ExtOp.make(50u8, DataType.from_scalar(Scalar.Unit), place.slot)), Scalar.Unit, span)
        let _ = try builder.pop_value(span)
        try builder.bind_raw(cursor, cursor_root, span, true)
    }
    match take async_setup {
        present((plan, coro_id, poll_enum, body_error, body_params, body_result)) => {
            try init_async_entry(mut builder, expressions, signature, take plan, coro_id, poll_enum,
                body_error, take body_params, body_result, span)
        },
        none => {
            for index in 0usize..signature.parameters.len() {
                let ty = signature.parameters[index]
                if owns_value(checked, builder.types, ty) { let _ = builder.new_root(ty, present(index)) }
            }
            var root = 0usize
            for index in 0usize..signature.parameters.len() {
                let ty = signature.parameters[index]
                if index == 0usize, let present(env_id) = closure_env {
                    let env_fields = read checked[env_id.module_index].products[env_id.index].fields
                    if owns_value(checked, builder.types, ty) {
                        let env_root = root
                        root += 1usize
                        if !env_fields.is_empty() {
                            let parts = try super.patterns.split_owned_product(mut builder, checked, env_id, env_root, span)
                            for fi in 0usize..parts.len() {
                                let part = parts[fi]
                                let stored = if expressions.local_is_addressed(fi) && part.root.is_none() &&
                                    builder.types.stored_type(part.value_type).is_none() && builder.types.as_place(part.value_type).is_present() {
                                    try builder.address(part, span)
                                    try builder.pop_value(span)
                                } else { part }
                                try builder.bind_maybe_split(expressions, checked, fi, stored, span)
                            }
                        }
                    } else if !env_fields.is_empty() {
                        builder.emit_value(Operation.Parameter(0usize), ty, span)
                        let env_val = try builder.pop_value(span)
                        // A `mut` environment arrives as its place; a copyable or taken one
                        // arrives by value and is addressed so its fields can be loaded.
                        let env_place = if builder.types.stored_type(ty).is_present() || builder.types.pointer_of(ty).is_present() {
                            env_val
                        } else {
                            try builder.address(env_val, span)
                            try builder.pop_value(span)
                        }
                        for fi in 0usize..env_fields.len() {
                            let fty = try super.patterns.field_data_type(mut builder.types, env_fields[fi].field_type, span)
                            builder.emit_value(Operation.LoadField(env_id, fi, env_place.slot), fty, span)
                            let fv = try builder.pop_value(span)
                            let stored = if expressions.local_is_addressed(fi) &&
                                builder.types.stored_type(fv.value_type).is_none() && builder.types.as_place(fv.value_type).is_present() {
                                try builder.address(fv, span)
                                try builder.pop_value(span)
                            } else { fv }
                            try builder.bind_maybe_split(expressions, checked, fi, stored, span)
                        }
                    }
                    continue
                }
                if owns_value(checked, builder.types, ty) {
                    let value = Value(0usize, ty, present(root))
                    root += 1usize
                    try builder.bind_maybe_split(expressions, checked, signature.local_count + index, value, span)
                } else if expressions.parameter_is_taken(index) {
                    builder.emit_value(Operation.Parameter(index), ty, span)
                    let value = try builder.pop_value(span)
                    try builder.bind(expressions, signature.local_count + index, value, span, true)
                }
            }
            for index in 0usize..signature.parameters.len() {
                if !expressions.parameter_is_addressed(index) || builder.types.as_place(signature.parameters[index]).is_none() { continue }
                builder.emit_value(Operation.Parameter(index), signature.parameters[index], span)
                let input = try builder.pop_value(span)
                try builder.address(input, span)
                let place = try builder.pop_value(span)
                try builder.bind(expressions, signature.local_count + index, place, span)
            }
        }
    }
    let parameter_locals = builder.locals.len()
    builder.work.push(Work.Evaluate(signature.body))
    while let present(task) = builder.work.pop() {
        if builder.blocks[builder.current].terminator.is_present() {
            match task {
                Work.Enter(block) => builder.enter(block),
                Work.EnterReadArm(block, prefix) => builder.enter(block, prefix),
                Work.LeaveScope(size, at) => builder.leave_scope(size, at, false),
                Work.LeaveScopeKeep(size) => builder.leave_scope(size, span, false),
                Work.ForStep(at, inclusive) => { try builder.advance_range(at, inclusive) },
                Work.LoopEnd(at) => {
                    let present(frame) = builder.loops.pop() else { throw LoweringError.Inconsistent(at) }
                    if let present(exit) = frame.exit {
                        builder.enter(exit)
                        if !frame.value_exit { builder.emit(Operation.Unit, Scalar.Unit, at) }
                    }
                },
                _ => {}
            }
            continue
        }
        match task {
            Work.Evaluate(id) => {
                if !schedule_erasure(mut builder, expressions, id, parsed.nodes[id.index as usize].span) {
                    try evaluate(mut builder, sources, source, expressions, signature, checked, id)
                }
            },
            Work.EvaluateDirect(id) => { try evaluate(mut builder, sources, source, expressions, signature, checked, id) },
            Work.MoveLocal(slot, at) => builder.blocks[builder.current].locals.push(LocalEvent.Move(slot, at)),
            Work.LoadView(at) => {
                let value = try builder.pop_value(at)
                if let present((_, _)) = builder.types.scalar_place(value.value_type) {
                    let loaded = try builder.load(value, at)
                    builder.values.push(loaded)
                } else if let present(pointer) = builder.types.pointer_of(value.value_type) {
                    let elem_dt = builder.types.pointee_value_type(pointer.pointee)
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, elem_dt, value.slot)), elem_dt, at)
                } else { builder.values.push(value) }
            },
            Work.Erase(argument, at) => {
                let value = try builder.pop_value(at)
                let present(erasure) = expressions.erasure(argument) else { throw LoweringError.Inconsistent(at) }
                let owner_pair: (ProductId, ProductId)? = erasure.owner
                if let present(pair) = owner_pair, let present(table) = erasure.table.as_view() {
                    try unsize_owner(mut builder, checked, value, pair.0, pair.1, table, at)
                } else if let present(table) = erasure.table.as_view() {
                    let shape = table.shape
                    builder.emit_value(Operation.EraseView(table.duplicate(), value.slot), builder.types.erased_data(shape), at)
                } else {
                    let path = read erasure.path
                        var current = value
                        for parent in path.as_slice() {
                            let present(shape) = builder.types.erased_of(current.value_type) else { throw LoweringError.Inconsistent(at) }
                            let next = checked[0usize].erased_shapes[shape].parents[parent]
                            builder.emit_value(Operation.ErasedUpcast(current.slot, parent), builder.types.erased_data(next), at)
                            current = try builder.pop_value(at)
                        }
                        builder.values.push(current)
                }
            },
            Work.Borrow(argument, at, writable) => {
                match argument {
                    MutArgument.Local(id, operand) => {
                        let position = try builder.local_position(id, at)
                        let place = builder.locals[position].value
                        if expressions.local_is_taken(id) || place.root.is_present() {
                            builder.blocks[builder.current].locals.push(LocalEvent.Read(id, operand))
                        }
                        let address = try builder.read_value(place, at, writable || expressions.local_is_addressed(id))
                        if address.root.is_none() && builder.types.stored_type(address.value_type).is_none() && builder.types.as_place(address.value_type).is_present() {
                            try builder.address(address, at)
                        } else {
                            builder.values.push(address)
                        }
                    },
                    MutArgument.Parameter(index) => {
                        let place = try parameter_value(mut builder, expressions, signature, index, at)
                        let address = try builder.read_value(place, at, writable)
                        builder.values.push(address)
                    },
                    MutArgument.StaticScalar(index, scalar) =>
                        builder.emit_value(Operation.StaticAddress(StaticId(index)), builder.types.place(Pointee.Scalar(scalar), PointerAccess.Read), at),
                    MutArgument.AtomicPlace(node) => builder.work.push(Work.Evaluate(node)),
                    MutArgument.Projected(id) => {
                        let place = try storage_place(mut builder, source, parsed, checked, expressions, signature, id, writable)
                        builder.values.push(place)
                    },
                    MutArgument.Temporary(id) => {
                        builder.work.push(Work.BorrowTemporary(at))
                        builder.work.push(Work.EvaluateDirect(id))
                    }
                }
            },
            Work.BorrowTemporary(at) => {
                let value = try builder.pop_value(at)
                if value.root.is_present() {
                    let addr = try builder.read_value(value, at)
                    builder.values.push(addr)
                } else if builder.types.stored_type(value.value_type).is_present() {
                    builder.values.push(value)
                } else if builder.types.pointer_of(value.value_type).is_present() {
                    builder.values.push(value)
                } else if builder.types.read_byte_product_of(value.value_type).is_present() || builder.types.region_product_of(value.value_type).is_present() {
                    builder.values.push(value)
                } else if builder.types.is_text_data(value.value_type) || builder.types.is_byte_view_data(value.value_type) {
                    builder.values.push(value)
                } else { try builder.address(value, at) }
            },
            Work.ByteArrayView(site, writable, descriptor, at) => {
                let address = try builder.pop_value(at)
                let present(addr_stored) = builder.types.stored_type(address.value_type) else {
                    throw LoweringError.Inconsistent(at)
                }
                let present(array) = builder.types.array_of(addr_stored) else {
                    throw LoweringError.Inconsistent(at)
                }
                let backing = SliceBacking.Temporary(site)
                let ty = if let present(id) = descriptor { builder.types.exclusive_byte_descriptor(id, backing) } else { builder.types.backing_byte_view(backing, writable) }
                builder.emit_value(Operation.ByteArrayView(site, array.count, address.slot, writable, descriptor), ty, at)
            },
            Work.ByteSliceReborrow(site, parameter, writable, descriptor, at) => {
                let source = try parameter_value(mut builder, expressions, signature, parameter, at)
                let backing = SliceBacking.Temporary(site)
                let ty = if let present(id) = descriptor { builder.types.exclusive_byte_descriptor(id, backing) } else { builder.types.backing_byte_view(backing, writable) }
                builder.emit_value(Operation.ByteSliceReborrow(site, source.slot, writable, descriptor), ty, at)
            },
            Work.ClosureParameter(slot, at) => {
                let input = try builder.pop_value(at)
                try builder.bind(expressions, slot, input, at)
            },
            Work.Unit(at) => builder.emit(Operation.Unit, Scalar.Unit, at),
            Work.Boolean(value, at) => builder.emit(Operation.Boolean(value), Scalar.Bool, at),
            Work.Discard(at) => {
                let value = try builder.pop_value(at)
                builder.drop_value(value, at)
            },
            Work.DropRoot(root, at) => {
                builder.blocks[builder.current].instructions.push(Instruction(Operation.DropOwned(root), at))
            },
            Work.ForgetRoot(root, at) => {
                builder.emit_value(Operation.MoveOwned(root), builder.owned[root].value_type, at)
                let mv = try builder.pop_value(at)
                builder.emit(Operation.Ext(ExtOp.make(24u8, DataType.from_scalar(Scalar.Unit), mv.slot)), Scalar.Unit, at)
                let _ = try builder.pop_value(at)
            },
            Work.LeaveScope(size, at) => builder.leave_scope(size, at, true),
            Work.LeaveScopeKeep(size) => builder.leave_scope(size, span, false),
            Work.Return(at) => {
                if constructed.is_none() {
                    let val = try builder.pop_value(at)
                    let converted = try coerce_value_to(mut builder, checked, val, signature.result, at)
                    builder.values.push(converted)
                }
                try builder.finish_result(constructed, at)
            },
            Work.Raise(at) => {
                let error = try builder.pop_value(at)
                try builder.finish(error, true, at)
            },
            Work.UnwrapOutcome(at) => { try lower_unwrap_outcome(mut builder, checked, at) },
            Work.Await(id) => { try lower_await(mut builder, parsed, expressions, checked, id) },
            Work.ConstructOutcome(outcome, failed, at) => {
                var operand = try builder.pop_value(at)
                let target_ty = if failed { builder.types.effect_value_type(outcome.err) } else { builder.types.effect_value_type(outcome.ok) }
                if operand.root.is_none() && !operand.value_type.is(target_ty) {
                    operand = try coerce_value_to(mut builder, checked, operand, target_ty, at)
                }
                let operand = try builder.take_value(operand, at)
                let outcome_ty = builder.types.outcome_data(outcome)
                builder.emit_value(Operation.ConstructOutcome(outcome, failed, operand.slot), outcome_ty, at)
                if owns_value(checked, builder.types, outcome_ty) { try builder.protect(outcome_ty, at) }
            },
            Work.BlackBox(id) => {
                let at = parsed.nodes[id.index as usize].span
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(at) }
                let present(ty) = value_type(mut builder.types, fact) else { throw LoweringError.Inconsistent(at) }
                let input = try builder.pop_value(at)
                if !ty.is(input.value_type) { throw LoweringError.Inconsistent(at) }
                let operand = try builder.take_value(input, at)
                builder.emit_value(Operation.BlackBox(ty, operand.slot), ty, at)
                if owns_value(checked, builder.types, ty) { try builder.protect(ty, at) }
            },
            Work.ConstructPresent(payload, at) => {
                var operand = try builder.pop_value(at)
                if let CopyPayload.ReadProduct(p) = payload {
                    if operand.root.is_present() {
                        operand = try builder.read_value(operand, at, false)
                    } else if operand.value_type.is(builder.types.product_data(p)) {
                        try builder.address(operand, at)
                        operand = try builder.pop_value(at)
                    }
                } else if let CopyPayload.ReadEnumeration(e) = payload {
                    if operand.root.is_present() {
                        operand = try builder.read_value(operand, at, false)
                    } else if operand.value_type.is(builder.types.enumeration_data(e)) {
                        try builder.address(operand, at)
                        operand = try builder.pop_value(at)
                    }
                } else if let present(st) = builder.types.stored_type(operand.value_type), st.is(builder.types.copy_value_type(payload)) {
                    let cp_ty = builder.types.copy_value_type(payload)
                    builder.emit_value(Operation.Ext(ExtOp.make(5u8, cp_ty, operand.slot)), cp_ty, at)
                    operand = try builder.pop_value(at)
                } else if operand.root.is_none() && !operand.value_type.is(builder.types.copy_value_type(payload)) {
                    let cp_ty = builder.types.copy_value_type(payload)
                    operand = try coerce_value_to(mut builder, checked, operand, cp_ty, at)
                }
                let operand = try builder.take_value(operand, at)
                let ty = builder.types.optional_data(payload)
                builder.emit_value(Operation.ConstructOptional(payload, present(operand.slot)), ty, at)
                if owns_value(checked, builder.types, ty) { try builder.protect(ty, at) }
            },
            Work.BindPayload(_, _) | Work.StageArmPayloads(_, _) | Work.LoadStagedPayload(_, _) =>
                try lower_pattern_work(mut builder, task, source, parsed, expressions, checked, signature),
            Work.BindOwnedPayload(_, _, _) =>
                try lower_pattern_work(mut builder, task, source, parsed, expressions, checked, signature),
            Work.BindTuplePattern(_) =>
                try lower_pattern_work(mut builder, task, source, parsed, expressions, checked, signature),
            Work.BindNestedPattern(_, _, _, _, _) =>
                try lower_pattern_work(mut builder, task, source, parsed, expressions, checked, signature),
            Work.BindOwnedTuplePattern(_, _) =>
                try lower_pattern_work(mut builder, task, source, parsed, expressions, checked, signature),
            Work.Bind(_) =>
                try lower_pattern_work(mut builder, task, source, parsed, expressions, checked, signature),
            Work.Assembly(_) =>
                try lower_place_work(mut builder, task, source, parsed, expressions, checked, signature, arrays),
            Work.Assign(id) => { try lower_assignment(mut builder, source, parsed, expressions, signature, checked, id) },
            Work.Enter(block) => builder.enter(block),
            Work.Jump(block) => { try work_jump(mut builder, owner, checked, block) },
            Work.Binary(_) => try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.Negate(_) => try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.UnaryOperator(_, _) => try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.CompoundOperator(_, _) => try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.Complement(span) => {
                let operand = try builder.pop_value(span)
                let scalar = try operand.scalar(span)
                if scalar.is(Scalar.Bool) {
                    builder.emit(Operation.Boolean(false), scalar, span)
                    let zero = try builder.pop_value(span)
                    builder.emit(Operation.Compare(Comparison.Equal, scalar, operand.slot, zero.slot), scalar, span)
                } else {
                    let width = scalar.integer_width()
                    if width == 0u32 { throw LoweringError.Inconsistent(span) }
                    builder.emit(Operation.Integer(scalar, scalar.integer_mask()), scalar, span)
                    let mask = try builder.pop_value(span)
                    builder.emit(Operation.Bitwise(Bitwise.Xor, scalar, operand.slot, mask.slot), scalar, span)
                }
            },
            Work.Cast(_) => try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.Call(_, _) => try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.StackSlice(_, _) =>
                try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.FormatRecipe(_) =>
                try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.CallWithArrays(_, _) =>
                try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.IntegerMethod(_, _) =>
                try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.IntegerBigEndianBytes(_) =>
                try lower_value_work(mut builder, task, sources, source, parsed, expressions, checked),
            Work.PointerMethod(id) => { try lower_pointer_method(mut builder, parsed, expressions, id) },
            Work.PtrIntrinsic(id) => { try lower_ptr_intrinsic(mut builder, source, parsed, checked, expressions, signature, id) },
            Work.ListIndex(_, _, _, _, _) =>
                try lower_place_work(mut builder, task, source, parsed, expressions, checked, signature, arrays),
            Work.ToVec(push_fn, id, span) => {
                try lower_to_vec(mut builder, parsed, checked, expressions, push_fn, id, span)
            },
            Work.Project(_) =>
                try lower_place_work(mut builder, task, source, parsed, expressions, checked, signature, arrays),
            Work.SliceLength(_, _) =>
                try lower_place_work(mut builder, task, source, parsed, expressions, checked, signature, arrays),
            Work.SliceIndex(_, _) =>
                try lower_place_work(mut builder, task, source, parsed, expressions, checked, signature, arrays),
            Work.PartitionPoint(_, _, _, _) | Work.PartitionStep(_, _, _, _, _) =>
                try super.control_flow.sorting.lower_partition(mut builder, checked, task),
            Work.ArrayTryFrom(_, _, _, _) =>
                try super.control_flow.sorting.lower_partition(mut builder, checked, task),
            Work.SortSlice(_, _, _, _, _, _, _, _) | Work.SortKeyFirst(_, _, _, _, _, _, _, _) | Work.SortFinishCompare(_, _, _, _, _, _, _) =>
                try super.control_flow.sorting.lower_partition(mut builder, checked, task),
            Work.SortStableKeyFirst(_, _, _, _, _, _, _) | Work.SortStableFinish(_, _, _, _, _) =>
                try super.control_flow.sorting.lower_partition(mut builder, checked, task),
            Work.SortCacheStart(_, _, _, _, _, _, _) | Work.SortCacheKey(_, _, _, _, _) | Work.SortStableCached(_, _, _, _, _) =>
                try super.control_flow.sorting.lower_partition(mut builder, checked, task),
            Work.RetainCollection(_, _, _, _, _, _) | Work.RetainStep(_, _, _, _, _, _) | Work.ResizeWith(_, _, _, _, _) | Work.ResizeGrowStep(_, _, _, _, _, _) =>
                try super.control_flow.sorting.lower_partition(mut builder, checked, task),
            Work.StaticArrayIndex(_, _) | Work.StaticArrayView(_, _) =>
                try lower_place_work(mut builder, task, source, parsed, expressions, checked, signature, arrays),
            Work.ArrayLiteral(_) =>
                try lower_aggregate_work(mut builder, task, source, parsed, expressions, checked),
            Work.ArrayIndex(_, _) =>
                try lower_place_work(mut builder, task, source, parsed, expressions, checked, signature, arrays),
            Work.BytePointer(_) =>
                try lower_place_work(mut builder, task, source, parsed, expressions, checked, signature, arrays),
            Work.SliceRange(_, _, _, _, _) =>
                try lower_place_work(mut builder, task, source, parsed, expressions, checked, signature, arrays),
            Work.Chain(id, position) => {
                let item = parsed.nodes[id.index as usize]
                if position >= item.children.end { throw LoweringError.Inconsistent(item.span) }
                if position + 1u32 < item.children.end {
                    builder.work.push(Work.SelectChain(id, position + 1u32))
                }
                builder.work.push(Work.Evaluate(parsed.children[position as usize]))
            },
            Work.SelectIf(id) => {
                let item = parsed.nodes[id.index as usize]
                let present(fact) = expressions.expression(id) else { throw LoweringError.Inconsistent(item.span) }
                let yes = Work.Evaluate(child(parsed, item, 1))
                let no = if item.children.end - item.children.begin == 3u32 {
                    Work.Evaluate(child(parsed, item, 2))
                } else { Work.Unit(item.span) }
                if let present(literal) = frontend.literal_condition(source, child(parsed, item, 0)) {
                    let _ = try builder.pop_value(item.span)
                    builder.work.push(if literal { yes } else { no })
                } else {
                    var result = value_type(mut builder.types, fact)
                    // An if choosing between borrowed products joins the borrow, not an owned copy.
                    if let present(res_ty) = result, let present(pid) = builder.types.product_of(res_ty), item.children.end - item.children.begin == 3u32,
                        let present(yes_view) = branch_view(builder.types, parsed, expressions, child(parsed, item, 1)), let present(yes_id) = builder.types.read_product_place(yes_view),
                        let present(no_view) = branch_view(builder.types, parsed, expressions, child(parsed, item, 2)), let present(no_id) = builder.types.read_product_place(no_view),
                        yes_id.is(pid) && no_id.is(pid) {
                        result = present(builder.types.place(Pointee.Product(pid), PointerAccess.Read))
                    }
                    let owned = if let present(ty) = result { owns_value(checked, builder.types, ty) } else { false }
                    try builder.select(yes, no, result, item.span, owned)
                }
            },
            Work.SelectIfOptional(id, binding_index) => {
                try lower_if_optional(mut builder, source, parsed, expressions, checked, id, binding_index)
            },
            Work.OptionalMember(owner, member, at) => { try work_optional_member(mut builder, checked, source, owner, member, at) },
            Work.SelectOptionalOr(default_id, at) => {
                let input = try builder.pop_value(at)
                let present(payload) = builder.types.optional_payload_of(input.value_type) else { throw LoweringError.Inconsistent(at) }
                let ty = builder.types.copy_value_type(payload)
                let owned = owns_value(checked, builder.types, ty)
                let joined = builder.continuation(present(ty), at, owned)
                if let present(src_root) = input.root {
                    let present(owner) = builder.blocks[joined].result_root else { throw LoweringError.Inconsistent(at) }
                    let present(dest_root) = owner.root else { throw LoweringError.Inconsistent(at) }
                    let matched = builder.continuation(none, at)
                    let missed = builder.continuation(none, at)
                    let taken = builder.edge(matched)
                    let skipped = builder.edge(missed)
                    builder.close(Terminator.SwitchOwnedOptional(payload, src_root, dest_root, take taken, take skipped))
                    builder.enter(matched)
                    let yes = builder.edge(joined)
                    builder.close(Terminator.Jump(take yes))
                    builder.work.push(Work.Enter(joined))
                    builder.work.push(Work.Jump(joined))
                    builder.work.push(Work.Evaluate(default_id))
                    builder.enter(missed)
                    continue
                }
                let matched = builder.continuation(present(ty), at)
                let missed = builder.continuation(none, at)
                let taken = builder.edge(matched)
                let skipped = builder.edge(missed)
                builder.close(Terminator.SwitchOptional(payload, input.slot, take taken, take skipped))
                builder.enter(matched)
                let yes = builder.edge(joined)
                builder.close(Terminator.Jump(take yes))
                builder.work.push(Work.Enter(joined))
                builder.work.push(Work.Jump(joined))
                builder.work.push(Work.Evaluate(default_id))
                builder.enter(missed)
            },
            Work.IfClause(id, cond_id, position, end, alternative, joined, mark) => {
                let item = parsed.nodes[id.index as usize]
                if position == end {
                    if let present(block) = joined { builder.work.push(Work.Jump(block)) }
                    builder.work.push(Work.LeaveScope(mark, item.span))
                    builder.work.push(Work.Evaluate(child(parsed, item, 1)))
                } else {
                    let clause = parsed.children[position as usize]
                    let cnode = parsed.nodes[clause.index as usize]
                    builder.work.push(Work.IfGuard(id, cond_id, position, end, alternative, joined, mark))
                    if cnode.kind.is(NodeKind.Binding) {
                        builder.work.push(Work.Evaluate(clause))
                    } else if cnode.kind.is(NodeKind.Condition) {
                        let rhs = child(parsed, cnode, 1usize)
                        let rnode = parsed.nodes[rhs.index as usize]
                        if rnode.kind.is(NodeKind.Tuple) && expressions.expression(rhs).is_none() {
                            var pos = rnode.children.end
                            while pos > rnode.children.begin {
                                pos -= 1u32
                                builder.work.push(Work.Evaluate(parsed.children[pos as usize]))
                            }
                        } else if rnode.kind.is(NodeKind.Name),
                            let present(rf) = expressions.expression(rhs),
                            let present(slot_id) = match rf.binding {
                                present(Binding.TakeOwned(r_param, r_idx)) => present(if r_param { signature.local_count + r_idx } else { r_idx }),
                                present(Binding.TakeLocal(r_idx)) => present(r_idx),
                                _ => none
                            } {
                            builder.work.push(Work.CopyOptional(slot_id, rnode.span, false))
                        } else {
                            builder.work.push(Work.Evaluate(rhs))
                        }
                    } else { builder.work.push(Work.Evaluate(clause)) }
                }
            },
            Work.IfGuard(id, cond_id, position, end, alternative, joined, mark) => { try lower_if_guard(mut builder, source, parsed, expressions, checked, id, cond_id, position, end, alternative, joined, mark) },
            Work.GuardBranch(branch, missed, joined, mark, at, pop_count, guard_drop, consume_enum, guard_bind) => { try work_guard_branch(mut builder, owner, source, expressions, checked, parsed, branch, missed, joined, mark, at, pop_count, guard_drop, consume_enum, guard_bind) },
            Work.SelectMatch(id) =>
                try lower_match(mut builder, source, parsed, expressions, signature, id, checked),
            Work.EnterReadArm(block, prefix) => { builder.enter(block, prefix) },
            Work.TestPattern(_) =>
                try lower_pattern_work(mut builder, task, source, parsed, expressions, checked, signature),
            Work.LoopEnd(at) => { throw LoweringError.Inconsistent(at) },
            Work.ForStep(at, _) => { throw LoweringError.Inconsistent(at) },
            Work.ContinueLoop(at) => { try builder.continue_loop(builder.loops.len() - 1usize, at) },
            Work.Transfer(id) => {
                try lower_transfer(mut builder, parsed, expressions, id)
            },
            Work.CopyOptional(slot_id, at, load_value) => {
                let pos = try builder.local_position(slot_id, at)
                let owner = builder.locals[pos].value
                builder.blocks[builder.current].locals.push(LocalEvent.Read(slot_id, at))
                if let present(r) = owner.root {
                    if load_value {
                        builder.emit_value(Operation.BorrowOwned(r, false), owner.value_type, at)
                        let bv = try builder.pop_value(at)
                        builder.emit_value(Operation.Ext(ExtOp.make(5u8, owner.value_type, bv.slot)), owner.value_type, at)
                    } else if owns_value(checked, builder.types, owner.value_type), let present(CopyPayload.Product(_)) = builder.types.optional_payload_of(owner.value_type) {
                        try builder.borrow_owned_optional(owner, at)
                    } else if builder.types.optional_payload_of(owner.value_type).is_present() || builder.types.outcome_of(owner.value_type).is_present() {
                        builder.emit_value(Operation.BorrowOwned(r, false), owner.value_type, at)
                    } else if let present(rp) = builder.types.as_read_place(owner.value_type) {
                        builder.emit_value(Operation.BorrowOwned(r, false), rp, at)
                    } else {
                        builder.emit_value(Operation.BorrowOwned(r, false), owner.value_type, at)
                    }
                } else {
                    builder.values.push(owner)
                }
            },
            Work.ListEnd(_, _) =>
                try lower_aggregate_work(mut builder, task, source, parsed, expressions, checked),
            Work.ForArray(id, range_id) => { try lower_for_array(mut builder, source, parsed, expressions, checked, id, range_id) },
            Work.ForStart(id, range_id) => { try lower_for_start(mut builder, sources, source, parsed, expressions, checked, id, range_id) },
            Work.ForWindows(id) => { try lower_for_windows(mut builder, parsed, expressions, id) },
            Work.LoopBody(id, condition_id) => {
                try lower_loop_body(mut builder, source, parsed, id, condition_id)
            },
            Work.WhileSingle(id, clause) => {
                try lower_while_single(mut builder, source, parsed, expressions, checked, id, clause)
            },
            Work.WhileClause(id, position, end) => {
                try lower_while_clause(mut builder, parsed, expressions, id, position, end)
            },
            Work.WhileGuard(id, position, end) => {
                try lower_while_guard(mut builder, source, parsed, expressions, checked, id, position, end)
            },
            Work.SelectShort(id, and) => {
                let item = parsed.nodes[id.index as usize]
                let right = child(parsed, item, 1)
                let at = item.span
                if let present(literal) = frontend.literal_condition(source, child(parsed, item, 0)) {
                    if literal == and {
                        let _ = try builder.pop_value(at)
                        builder.work.push(Work.Evaluate(right))
                    }
                } else if and { try builder.select(Work.Evaluate(right), Work.Boolean(false, at), present(DataType.from_scalar(Scalar.Bool)), at) }
                else { try builder.select(Work.Boolean(true, at), Work.Evaluate(right), present(DataType.from_scalar(Scalar.Bool)), at) }
            },
            Work.SelectChain(id, position) => {
                let at = parsed.nodes[id.index as usize].span
                if let present(literal) = frontend.literal_condition(source, parsed.children[(position - 1u32) as usize]) {
                    if literal {
                        let _ = try builder.pop_value(at)
                        builder.work.push(Work.Chain(id, position))
                    }
                } else { try builder.select(Work.Chain(id, position), Work.Boolean(false, at), present(DataType.from_scalar(Scalar.Bool)), at) }
            },
        }
    }
    if !builder.blocks[builder.current].terminator.is_present() {
        if constructed.is_none() {
            let val = try builder.pop_value(span)
            let converted = try coerce_value_to(mut builder, checked, val, signature.result, span)
            builder.values.push(converted)
        }
        // A constructor finishes `self` after its last statement.
        var finish_at = span
        let body_item = parsed.nodes[signature.body.index as usize]
        if constructed.is_present() && body_item.kind.is(NodeKind.Block) && body_item.children.end > body_item.children.begin {
            finish_at = parsed.nodes[parsed.children[(body_item.children.end - 1u32) as usize].index as usize].span
        }
        try builder.finish_result(constructed, finish_at)
        if !builder.values.is_empty() { throw LoweringError.Inconsistent(span) }
    }
    if builder.locals.len() != parameter_locals { throw LoweringError.Inconsistent(span) }
    if let present(block) = builder.failure_cleanup {
        builder.current = block
        try builder.finish(Value(0usize, builder.failure_error, none), true, span)
    }
    if expressions.has_place_takes() || !builder.owned.is_empty() || builder.has_field_events { try verify_initialization(builder.blocks) }
    var blocks = List<Block>()
    for pending in take builder.blocks {
        let present(terminator) = take pending.terminator else { throw LoweringError.Inconsistent(pending.span) }
        blocks.push(Block(take pending.parameters, take pending.instructions, take terminator, pending.span))
    }
    var parameters = with_capacity<DataType>(signature.parameters.len())
    for parameter in signature.parameters.as_slice() { parameters.push(parameter) }
    let item = parsed.nodes[signature.declaration.index as usize]
    var declaration = item.span
    if signature.track_caller {
        for index in item.children.begin as usize..item.children.end as usize {
            let member = parsed.nodes[parsed.children[index].index as usize]
            if !member.kind.is(NodeKind.Name) { continue }
            var token_index = member.tokens.begin as usize
            while token_index > item.tokens.begin as usize {
                token_index -= 1usize
                let token = parsed.tokens[token_index]
                if token.kind.is(Kind.Space) || token.kind.is(Kind.Newline) || token.kind.is(Kind.Comment) { continue }
                declaration = token.span
                break
            }
            break
        }
    }
    var effective_result_source = signature.result_source
    if effective_result_source.is_none(), let present(_) = builder.types.mut_product_place(signature.result), !signature.parameters.is_empty() {
        var has_finish = false
        for blk in blocks.as_slice() {
            for inst in blk.instructions.as_slice() {
                if let Operation.FinishResult = inst.operation { has_finish = true; break }
            }
            if has_finish { break }
        }
        if !has_finish { effective_result_source = present(0usize) }
    }
    let symbol = if let present(name) = signature.c_symbol.as_view() { present(name.duplicate()) } else { none }
    let error = private_error(signature.error)
    Function(take parameters, signature.result, take blocks, declaration, signature.inline_hint, signature.track_caller, signature.unsafe_call, take symbol,
        error, effective_result_source, take builder.owned)
}
