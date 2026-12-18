import alloc.vec.{ List }
import nylon_foundation.Span
import nylon_frontend.{ CheckedModule }
import nylon_ir.{ Arithmetic, Comparison, ExtOp, Instruction, Operation, Terminator }
import nylon_types.{ CopyPayload, DataType, EffectPayload, OutcomeType, Pointee, PointerAccess, Scalar, SliceBacking, SliceElement }
import super.super.super.{ Builder, LoweringError, Value, Work, owns_value, value_type }
import super.super.super.patterns.{ field_data_type }
import super.{ emit_ucmp, emit_usize }
import nylon_syntax.{ NodeId }
import nylon_types.{ ProductId, TypeId }

pub parent fn lower_partition_array_try_from<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, list: ProductId, array: TypeId, length: usize, span: Span): Unit throws LoweringError {
    let input = try builder.pop_value(span)
    let place = try builder.read_value(input, span, true)
    let fields = read checked[list.module_index].products[list.index].fields
    let pointer_type = try field_data_type(mut builder.types, fields[0usize].field_type, span)
    builder.emit_value(Operation.LoadField(list, 0usize, place.slot), pointer_type, span)
    let pointer = try builder.pop_value(span)
    builder.emit_value(Operation.LoadField(list, 1usize, place.slot), DataType.from_scalar(Scalar.Usize), span)
    let actual = try builder.pop_value(span)
    let expected = try emit_usize(mut builder, length as u128, span)
    let matches = try emit_ucmp(mut builder, Comparison.Equal, actual.slot, expected.slot, span)
    let outcome = OutcomeType(EffectPayload.Value(CopyPayload.Store(array)),
        EffectPayload.Value(CopyPayload.Product(list)))
    let outcome_type = builder.types.outcome_data(outcome)
    let owned = owns_value(checked, builder.types, outcome_type)
    let done = builder.continuation(present(outcome_type), span, owned)
    let succeeded = builder.continuation(none, span)
    let failed = builder.continuation(none, span)
    let go_success = builder.edge(succeeded)
    let go_failure = builder.edge(failed)
    builder.close(Terminator.Branch(matches.slot, take go_success, take go_failure))
    builder.enter(succeeded)
    let array_type = DataType.Store(array)
    builder.emit_value(Operation.Ext(ExtOp.make(5u8, array_type, pointer.slot)), array_type, span)
    let values = try builder.pop_value(span)
    let length_place = builder.types.place(Pointee.Scalar(Scalar.Usize), PointerAccess.Mut)
    builder.emit_value(Operation.ProjectStorage(list, 1usize, place.slot), length_place, span)
    let length_address = try builder.pop_value(span)
    let zero = try emit_usize(mut builder, 0u128, span)
    try builder.store(length_address, zero, span)
    builder.drop_value(input, span)
    builder.emit_value(Operation.ConstructOutcome(outcome, false, values.slot), outcome_type, span)
    let result = try builder.pop_value(span)
    var init_root: usize? = none
    if let present(root) = builder.blocks[done].result_root, let present(index) = root.root { init_root = present(index) }
    if let present(index) = init_root {
        let current = builder.current
        builder.blocks[current].instructions.push(Instruction(Operation.InitOwned(index, result.slot), span))
    } else { builder.values.push(result) }
    let go_done = builder.edge(done)
    builder.close(Terminator.Jump(take go_done))
    builder.enter(failed)
    let returned = try builder.take_value(input, span)
    builder.emit_value(Operation.ConstructOutcome(outcome, true, returned.slot), outcome_type, span)
    let result = try builder.pop_value(span)
    var init_root: usize? = none
    if let present(root) = builder.blocks[done].result_root, let present(index) = root.root { init_root = present(index) }
    if let present(index) = init_root {
        let current = builder.current
        builder.blocks[current].instructions.push(Instruction(Operation.InitOwned(index, result.slot), span))
    } else { builder.values.push(result) }
    let go_done = builder.edge(done)
    builder.close(Terminator.Jump(take go_done))
    builder.enter(done)
}

pub parent fn lower_partition_partition_point<region r>(mut builder: Builder<region r>, read checked: List<CheckedModule>, predicate: NodeId, slot: usize, list: ProductId?, span: Span): Unit throws LoweringError {
    let input = try builder.pop_value(span)
    let slice = if let present(product) = list {
        let place = try builder.read_value(input, span)
        let pointer_type = try field_data_type(mut builder.types, checked[product.module_index].products[product.index].fields[0usize].field_type, span)
        let present(pointer) = builder.types.pointer_of(pointer_type) else { throw LoweringError.Inconsistent(span) }
        let present(element) = SliceElement.from_pointee(pointer.pointee) else { throw LoweringError.Inconsistent(span) }
        let slice_type = builder.types.backing_view(SliceBacking.Anonymous, element)
        builder.emit_value(Operation.LoadField(product, 0usize, place.slot), pointer_type, span)
        let data = try builder.pop_value(span)
        builder.emit_value(Operation.LoadField(product, 1usize, place.slot), DataType.from_scalar(Scalar.Usize), span)
        let length = try builder.pop_value(span)
        builder.emit_value(Operation.Ext(ExtOp.make(8u8, slice_type, data.slot, length.slot)), slice_type, span)
        try builder.pop_value(span)
    } else { input }
    let present(element) = builder.types.slice_element_of(slice.value_type) else { throw LoweringError.Inconsistent(span) }
    let base = builder.values.len()
    let done = builder.continuation(present(DataType.from_scalar(Scalar.Usize)), span)
    let slice_slot = slice.slot
    builder.values.push(slice)
    builder.emit(Operation.Integer(Scalar.Usize, 0u128), Scalar.Usize, span)
    builder.emit(Operation.SliceLength(slice_slot), Scalar.Usize, span)
    let header = builder.continuation(none, span)
    let start = builder.edge(header)
    builder.close(Terminator.Jump(take start))
    builder.enter(header)
    let low = builder.values[base + 1usize]
    let high = builder.values[base + 2usize]
    builder.emit(Operation.Compare(Comparison.Less, Scalar.Usize, low.slot, high.slot), Scalar.Bool, span)
    let ordered = try builder.pop_value(span)
    let step = builder.continuation(none, span)
    let search = builder.edge(step)
    builder.values.truncate(base)
    builder.values.push(low)
    let found = builder.edge(done)
    builder.close(Terminator.Branch(ordered.slot, take search, take found))
    builder.enter(step)
    let slice = builder.values[base]
    let low = builder.values[base + 1usize]
    let high = builder.values[base + 2usize]
    builder.emit(Operation.Arithmetic(Arithmetic.Subtract, Scalar.Usize, high.slot, low.slot), Scalar.Usize, span)
    let width = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.Usize, 2u128), Scalar.Usize, span)
    let two = try builder.pop_value(span)
    builder.emit(Operation.Arithmetic(Arithmetic.Divide, Scalar.Usize, width.slot, two.slot), Scalar.Usize, span)
    let half = try builder.pop_value(span)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, low.slot, half.slot), Scalar.Usize, span)
    let mid = builder.values[base + 3usize]
    if let present(product) = builder.types.product_of(element) {
        let place = builder.types.place(Pointee.Product(product), PointerAccess.Read)
        builder.emit_value(Operation.Ext(ExtOp(21u8, 0u8, 1u8, Scalar.Unit,
            product.module_index, product.index, slice.slot, mid.slot, 0usize)), place, span)
    } else {
        builder.emit_value(Operation.SliceIndex(slice.slot, mid.slot, Scalar.Usize, element, false), element, span)
    }
    let argument = try builder.pop_value(span)
    let locals = builder.locals.len()
    try builder.bind_raw(slot, argument, span, false)
    builder.work.push(Work.PartitionStep(base, locals, header, done, span))
    builder.work.push(Work.Evaluate(predicate))
}

pub parent fn lower_partition_partition_step<region r>(mut builder: Builder<region r>, base: usize, locals: usize, header: usize, done: usize, span: Span): Unit throws LoweringError {
    let before = try builder.pop_value(span)
    builder.leave_scope(locals, span, true)
    let high = builder.values[base + 2usize]
    let mid = try builder.pop_value(span)
    let mid_slot = mid.slot
    let _ = try builder.pop_value(span)
    builder.values.push(mid)
    let shrink = builder.continuation(none, span)
    let left = builder.edge(shrink)
    let _ = try builder.pop_value(span)
    let _ = try builder.pop_value(span)
    builder.emit(Operation.Integer(Scalar.Usize, 1u128), Scalar.Usize, span)
    let one = try builder.pop_value(span)
    builder.emit(Operation.Arithmetic(Arithmetic.Add, Scalar.Usize, mid_slot, one.slot), Scalar.Usize, span)
    builder.values.push(high)
    let right = builder.edge(header)
    builder.close(Terminator.Branch(before.slot, take right, take left))
    builder.enter(shrink)
    let resume = builder.edge(header)
    builder.close(Terminator.Jump(take resume))
    builder.enter(done)
}
