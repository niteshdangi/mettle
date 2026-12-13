import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import mettle_foundation.Span
import mettle_types.{ CopyPayload, DataType, Pointee, PointerAccess, ProductId, SliceBacking, SliceElement }
import super.{ Edge, Function, InvalidIr, InvokeTarget, Operation, Program, Terminator, Violation, enumeration, is_owned, nominal_product }
import super.verification.{ lookup, verify_outcome }

fn initialized(read state: List<u8>, root: usize, span: Span): Unit throws InvalidIr {
    if state[root] != 1u8 { throw InvalidIr(Violation.Ownership, span) }
}

fn verify_vacant_root(read state: List<u8>, root: usize, span: Span): Unit throws InvalidIr {
    if state[root] != 0u8 { throw InvalidIr(Violation.Ownership, span) }
}

copy type OwnedAlias { root: usize; generation: usize; source: usize; field: usize }

fn verify_owned_alias(read aliases: List<OwnedAlias?>, read state: List<u8>,
    read generations: List<usize>, operand: usize, span: Span): Unit throws InvalidIr {
    if let present(loan) = aliases[operand], loan.root < state.len() {
        try initialized(state, loan.root, span)
        if generations[loan.root] != loan.generation { throw InvalidIr(Violation.Ownership, span) }
    }
}

fn require_no_values(read live: Set<usize>, span: Span): Unit throws InvalidIr {
    if !live.is_empty() {
        throw InvalidIr(Violation.Ownership, span)
    }
}

pub parent fn product_holds_region_borrow(read program: Program, id: ProductId): bool {
    let present(item) = nominal_product(program, id) else { return false }
    if item.region_field.is_present() { return true }
    for field in item.fields.as_slice() {
        if let present((_, access)) = program.types.place_of(field) {
            if let PointerAccess.Read = access { return true }
            continue
        }
        if program.types.read_atomic_of(field).is_present() || program.types.is_ordering(field) { continue }
        if program.types.byte_slice_pointer_of(field).is_present() { return true }
        if program.types.read_byte_product_of(field).is_present() || program.types.is_raw_byte_pointer(field) { return true }
        if program.types.callable_of(field).is_present() || program.types.erased_of(field).is_present() { continue }
        let is_borrow = if program.types.product_of(field).is_present() || program.types.enumeration_of(field).is_present() {
            false
        } else if let present(payload) = program.types.optional_payload_of(field) {
            match payload {
                CopyPayload.ReadProduct(_) | CopyPayload.ReadEnumeration(_) | CopyPayload.Text | CopyPayload.Erased(_) => true,
                CopyPayload.Store(tid) => program.types.contains(tid) && (program.types.is_view(tid) || program.types.is_pointer(tid) || program.types.contains_views(tid, true)),
                _ => false
            }
        } else if program.types.outcome_of(field).is_present() || program.types.array_of(field).is_present() {
            false
        } else if program.types.is_static_bytes_data(field) {
            false
        } else if let present(backing) = program.types.text_backing_of(field) {
            match backing {
                SliceBacking.Anonymous | SliceBacking.Parameter(_) => true,
                _ => false
            }
        } else if program.types.tracked_slice_of(field).is_present() || program.types.region_product_of(field).is_present() || program.types.mutable_bytes_of(field).is_present() {
            true
        } else if program.types.exclusive_byte_descriptor_of(field).is_present() {
            false
        } else if let DataType.Store(tid) = field {
            program.types.contains(tid) && (program.types.is_view(tid) || program.types.is_pointer(tid) || program.types.contains_views(tid, true))
        } else {
            false
        }
        if is_borrow { return true }
    }
    false
}

fn is_borrowed_view(read program: Program, ty: DataType): bool {
    if program.types.read_atomic_of(ty).is_present() || program.types.is_ordering(ty) { return false }
    if program.types.byte_slice_pointer_of(ty).is_present() { return true }
    if program.types.product_of(ty).is_present() || program.types.enumeration_of(ty).is_present() { return false }
    if program.types.is_raw_byte_pointer(ty) || program.types.callable_of(ty).is_present() { return false }
    if program.types.erased_of(ty).is_present() || program.types.optional_cell_of(ty).is_present() || program.types.is_receiver_borrow(ty) { return true }
    if let present(payload) = program.types.optional_payload_of(ty) {
        return match payload {
            CopyPayload.ReadProduct(_) | CopyPayload.ReadEnumeration(_) | CopyPayload.Text | CopyPayload.Erased(_) => true,
            CopyPayload.Store(tid) => program.types.contains(tid) && (program.types.is_view(tid) || program.types.is_pointer(tid) || program.types.contains_views(tid, true)),
            _ => false
        }
    }
    if program.types.outcome_of(ty).is_present() || program.types.array_of(ty).is_present() { return false }
    if program.types.is_static_bytes_data(ty) { return false }
    if let present(SliceBacking.Static) = program.types.text_backing_of(ty) { return false }
    if program.types.region_product_of(ty).is_present() || program.types.mutable_bytes_of(ty).is_present() || program.types.exclusive_byte_descriptor_of(ty).is_present() {
        return true
    }
    if program.types.is_text_data(ty) || program.types.tracked_slice_of(ty).is_present() { return true }
    if let DataType.Store(tid) = ty {
        return program.types.contains(tid) && (program.types.is_view(tid) || program.types.is_pointer(tid) || program.types.contains_views(tid, true))
    }
    program.types.is_receiver_borrow(ty)
}

fn owned_edge(read program: Program, read function: Function, read edge: Edge, read aliases: List<OwnedAlias?>, read state: List<u8>,
    read generations: List<usize>, mut live_values: Set<usize>, span: Span, prefix: usize = 0usize, read fields: List<(usize, OwnedAlias)> = List<(usize, OwnedAlias)>()): (usize, List<(usize, OwnedAlias)>) throws InvalidIr {
    let parameters = read function.blocks[edge.block].parameters
    var incoming = List<(usize, OwnedAlias)>()
    for (parameter, loan) in fields.as_slice() { incoming.push((parameter, loan)) }
    for index in 0usize..edge.arguments.len() {
        let argument = edge.arguments[index]
        let _ = live_values.remove(argument)
        if let present(loan) = aliases[argument] {
            let pty = parameters[prefix + index]
            if is_borrowed_view(program, pty) {
                try verify_owned_alias(aliases, state, generations, argument, span)
                incoming.push((prefix + index, OwnedAlias(loan.root, 0usize, loan.source, loan.field)))
            }
        }
    }
    (edge.block, take incoming)
}

fn consume_owned_arguments(mut values: Set<usize>, mut consumed: Set<usize>, read arguments: List<usize>,
    span: Span): Unit throws InvalidIr {
    for index in 0usize..arguments.len() {
        let operand = arguments[index]
        if consumed.contains(operand) { throw InvalidIr(Violation.Ownership, span) }
        if values.remove(operand) { let _ = consumed.insert(operand) }
    }
}

pub parent fn verify_owned_flow(read program: Program, read function: Function): Unit throws InvalidIr {
    var entry = List<u8>()
    entry.resize(function.owned.len(), 0u8)
    var owned_parameters = Set<usize>()
    var next_parameter = 0usize
    var seen_local = false
    for root in 0usize..function.owned.len() {
        let descriptor = function.owned[root]
        if let present(outcome) = program.types.outcome_of(descriptor.value_type) { try verify_outcome(program, outcome, function.span) }
        if let present(parameter) = descriptor.parameter {
            if seen_local || parameter < next_parameter || parameter >= function.parameters.len() || !owned_parameters.insert(parameter) ||
                !function.parameters[parameter].is(descriptor.value_type) {
                throw InvalidIr(Violation.Ownership, function.span)
            }
            entry[root] = 1u8
            next_parameter = parameter + 1usize
        } else { seen_local = true }
    }
    for parameter in 0usize..function.parameters.len() {
        if is_owned(program, function.parameters[parameter]) && !owned_parameters.contains(parameter) {
            throw InvalidIr(Violation.Ownership, function.span)
        }
    }
    var alias_inputs = Map<usize, List<(usize, OwnedAlias)>>()
    var input = List<List<u8>?>()
    for index in 0usize..function.blocks.len() { input.push(none) }
    input[0usize] = present(take entry)
    var pending = alloc.vec.from_array([0usize])
    var queued = Set<usize>()
    let _ = queued.insert(0usize)
    while let present(index) = pending.pop() {
        let _ = queued.remove(index)
        let block = read function.blocks[index]
        var state = input[index].as_view().or_panic().as_slice().to_vec()
        var values = Set<usize>()
        var consumed = Set<usize>()
        var generations = List<usize>()
        generations.resize(function.owned.len(), 0usize)
        var aliases = List<OwnedAlias?>()
        for _ in 0usize..block.parameters.len() { aliases.push(none) }
        if let present(incoming) = alias_inputs.get(index) {
            for (parameter, loan) in incoming.as_slice() { aliases[parameter] = present(loan) }
        }
        for instruction in block.instructions.as_slice() {
            let span = instruction.span
            let slot = aliases.len()
            var origin: OwnedAlias? = none
            var owned = false
            match read instruction.operation {
                Operation.InitOwned(root, value) => {
                    try verify_vacant_root(state, root, span)
                    if consumed.contains(value) { throw InvalidIr(Violation.Ownership, span) }
                    if values.remove(value) { let _ = consumed.insert(value) }
                    state[root] = 1u8
                },
                Operation.MoveOwned(root) => {
                    try initialized(state, root, span)
                    state[root] = 0u8
                    generations[root] = slot
                    owned = is_owned(program, function.owned[root].value_type)
                },
                Operation.OwnedOptionalPresent(root) => try initialized(state, root, span),
                Operation.BorrowOwned(root, _) => {
                    try initialized(state, root, span)
                    origin = present(OwnedAlias(root, generations[root], function.blocks.len(), 0usize))
                },
                Operation.DropOwned(root) => {
                    if state[root] != 0u8 { try require_no_values(values, span) }
                    state[root] = 0u8
                    generations[root] = slot
                },
                Operation.SplitOwned(_, source, fields) => {
                    try require_no_values(values, span)
                    try initialized(state, source, span)
                    state[source] = 0u8
                    generations[source] = slot
                    for alias_slot in 0usize..aliases.len() {
                        if let present(loan) = aliases[alias_slot], loan.root == source && loan.source < aliases.len() {
                            aliases[alias_slot] = none
                        }
                    }
                    for destination in fields.as_slice() {
                        if let present(root) = destination {
                            try verify_vacant_root(state, root, span)
                            state[root] = 1u8
                        }
                    }
                },
                Operation.BlackBox(ty, operand) => {
                    if consumed.contains(operand) { throw InvalidIr(Violation.Ownership, span) }
                    try verify_owned_alias(aliases, state, generations, operand, span)
                    origin = aliases[operand]
                    owned = values.remove(operand)
                    if owned != is_owned(program, ty) { throw InvalidIr(Violation.Ownership, span) }
                    if owned { let _ = consumed.insert(operand) }
                },
                Operation.ReplaceOptionalCell(_, _, root) => {
                    try require_no_values(values, span)
                    try initialized(state, root, span)
                    state[root] = 0u8
                    generations[root] = slot
                },
                Operation.Construct(id, arguments) => {
                    try consume_owned_arguments(mut values, mut consumed, arguments, span)
                    for argument in arguments.as_slice() {
                        try verify_owned_alias(aliases, state, generations, argument, span)
                        if origin.is_none() { origin = aliases[argument] }
                    }
                    owned = is_owned(program, program.types.product_data(id))
                },
                Operation.ConstructVariant(id, _, arguments) => {
                    try consume_owned_arguments(mut values, mut consumed, arguments, span)
                    owned = is_owned(program, program.types.enumeration_data(id))
                },
                Operation.EnumVariant(id, _) => { owned = is_owned(program, program.types.enumeration_data(id)) },
                Operation.EnumTest(_, _, operand) | Operation.Cast(_, _, operand) => {
                    if consumed.contains(operand) { throw InvalidIr(Violation.Ownership, span) }
                    try verify_owned_alias(aliases, state, generations, operand, span)
                },
                Operation.ConstructOutcome(outcome, _, operand) => {
                    if consumed.contains(operand) { throw InvalidIr(Violation.Ownership, span) }
                    if values.remove(operand) { let _ = consumed.insert(operand) }
                    owned = is_owned(program, program.types.effect_value_type(outcome.ok)) || is_owned(program, program.types.effect_value_type(outcome.err))
                },
                Operation.ConstructOptional(payload, operand) => {
                    if let present(slot) = operand {
                        if consumed.contains(slot) { throw InvalidIr(Violation.Ownership, span) }
                        if is_borrowed_view(program, program.types.copy_value_type(payload)) {
                            try verify_owned_alias(aliases, state, generations, slot, span)
                            origin = aliases[slot]
                        }
                        if values.remove(slot) { let _ = consumed.insert(slot) }
                    }
                    owned = is_owned(program, program.types.copy_value_type(payload))
                },
                Operation.Call(id, arguments) | Operation.CallVariadic(id, arguments, _) | Operation.RawWitnessCall(id, _, arguments) | Operation.CaptureCall(id, arguments) => {
                    for index in 0usize..arguments.len() {
                        let operand = arguments[index]
                        if consumed.contains(operand) { throw InvalidIr(Violation.Ownership, span) }
                        if values.remove(operand) { let _ = consumed.insert(operand) }
                        try verify_owned_alias(aliases, state, generations, arguments[index], span)
                    }
                    let callee = lookup(program, id).or_panic()
                    owned = is_owned(program, callee.result)
                    if let present(error) = callee.error { owned = owned || is_owned(program, error) }
                    let anon_bytes = if let present((SliceElement.Byte, SliceBacking.Anonymous)) = program.types.tracked_slice_of(callee.result) { true } else { false }
                    if is_borrowed_view(program, callee.result) && (callee.result_source.is_present() || program.types.is_receiver_borrow(callee.result) || anon_bytes) {
                        let result_source = callee.result_source
                        let source = result_source.or(0usize)
                        if source < arguments.len() { origin = aliases[arguments[source]] }
                    }
                },
                Operation.CallWithArrays(_, arguments, _) => {
                    for operand in arguments.as_slice() {
                        if aliases[operand].is_present() { throw InvalidIr(Violation.Ownership, span) }
                    }
                    try require_no_values(values, span)
                },
                Operation.EraseView(_, place) => {
                    try verify_owned_alias(aliases, state, generations, place, span)
                    origin = aliases[place]
                },
                Operation.ErasedData(subject, _) => {
                    try verify_owned_alias(aliases, state, generations, subject, span)
                    origin = aliases[subject]
                },
                Operation.ErasedSize(subject) | Operation.ErasedAlign(subject) | Operation.ErasedDrop(subject) => {
                    try verify_owned_alias(aliases, state, generations, subject, span)
                },
                Operation.ErasedUpcast(subject, _) => { origin = aliases[subject] },
                Operation.ErasedCall(subject, _, arguments) => {
                    try verify_owned_alias(aliases, state, generations, subject, span)
                    for operand in arguments.as_slice() {
                        if consumed.contains(operand) { throw InvalidIr(Violation.Ownership, span) }
                        if values.remove(operand) { let copied0 = operand; let _ = consumed.insert(copied0) }
                        try verify_owned_alias(aliases, state, generations, operand, span)
                    }
                },
                Operation.IndirectCall(_, _, arguments, _) => {
                    for index in 0usize..arguments.len() {
                        let operand = arguments[index]
                        try verify_owned_alias(aliases, state, generations, operand, span)
                    }
                    try require_no_values(values, span)
                },
                Operation.StoreOptionalField(_, _, place, operand) => {
                    try verify_owned_alias(aliases, state, generations, place, span)
                    if let present(value) = operand {
                        if consumed.contains(value) { throw InvalidIr(Violation.Ownership, span) }
                        if values.remove(value) { let _ = consumed.insert(value) }
                    }
                },
                Operation.DropOptionalField(_, _, place) => {
                    try verify_owned_alias(aliases, state, generations, place, span)
                },
                Operation.BorrowOptionalField(_, _, base) | Operation.ProjectStorage(_, _, base) | Operation.ProjectOptionalField(_, _, _, base) | Operation.ByteArrayView(_, _, base, _, _) | Operation.ByteSliceReborrow(_, base, _, _) | Operation.SliceRange(base, _, _, _, _) | Operation.TextBytes(base) | Operation.ProjectByteTail(_, base) | Operation.ByteReborrow(_, base) | Operation.ByteTransmute(_, base) | Operation.ByteFromRef(base) | Operation.RawToByteSlice(base) => {
                    try verify_owned_alias(aliases, state, generations, base, span)
                    origin = aliases[base]
                },
                Operation.SliceIndex(base, _, _, element, writable) => {
                    try verify_owned_alias(aliases, state, generations, base, span)
                    if writable || is_borrowed_view(program, element) { origin = aliases[base] }
                },
                Operation.LoadStorage(base) | Operation.StoreStorage(base, _) => {
                    try verify_owned_alias(aliases, state, generations, base, span)
                },
                Operation.LoadField(id, field, base) => {
                    try verify_owned_alias(aliases, state, generations, base, span)
                    if let present(product) = nominal_product(program, id),
                        product.region_field.is_present(), program.types.mut_product_place(product.fields[field]).is_present(),
                        let present(loan) = aliases[base] {
                        origin = present(OwnedAlias(loan.root, loan.generation, base, field))
                    }
                },
                Operation.ByteSliceToRaw(_, base) => {
                    try verify_owned_alias(aliases, state, generations, base, span)
                },
                Operation.InitializeResultField(_, _, operand) => {
                    if consumed.contains(operand) { throw InvalidIr(Violation.Ownership, span) }
                    if values.remove(operand) { let _ = consumed.insert(operand) }
                    try require_no_values(values, span)
                },
                Operation.Ext(ext) => {
                    let ek = ext.kind
                    let ea = ext.a
                    let ea_ins = ea
                    let ea_check = ea
                    let ea_alias = ea
                    let eb = ext.b
                    let eb_ins = eb
                    let edt = ext.decode_type()
                    if (ek == 6u8 || ek == 17u8) && values.remove(eb) { let _ = consumed.insert(eb_ins) }
                    if ek == 24u8 && values.remove(ea) { let _ = consumed.insert(ea_ins) }
                    if ek == 3u8 || ek == 20u8 || ek == 21u8 || ek == 25u8 || ek == 26u8 {
                        try verify_owned_alias(aliases, state, generations, ea_check, span)
                        origin = aliases[ea_alias]
                    } else if ek == 4u8 || ek == 5u8 || ek == 6u8 || ek == 17u8 {
                        try verify_owned_alias(aliases, state, generations, ea_check, span)
                    }
                    if ek == 19u8 { try require_no_values(values, span) }
                    if ek == 5u8 {
                        owned = is_owned(program, edt)
                    }
                },
                Operation.LocalStorage(_, initial) => {
                    if consumed.contains(initial) { throw InvalidIr(Violation.Ownership, span) }
                    try verify_owned_alias(aliases, state, generations, initial, span)
                },
                Operation.Project(_, _, base) => {
                    try verify_owned_alias(aliases, state, generations, base, span)
                    origin = aliases[base]
                },
                Operation.StackSlice(_, _, operands) => {
                    for operand in operands.as_slice() {
                        try verify_owned_alias(aliases, state, generations, operand, span)
                        if origin.is_none() { origin = aliases[operand] }
                    }
                },
                Operation.Parameter(_) | Operation.Integer(_, _) | Operation.Float(_, _) | Operation.Boolean(_) | Operation.Unit | Operation.NullPointer(_) | Operation.Arithmetic(_, _, _, _) | Operation.WrappingSub(_, _, _) | Operation.WrappingAdd(_, _, _) | Operation.WrappingMul(_, _, _) | Operation.RotateRight(_, _, _) | Operation.TrailingZeros(_, _) | Operation.Bitwise(_, _, _, _) | Operation.Shift(_, _, _, _, _) | Operation.Compare(_, _, _, _) | Operation.Negate(_, _) | Operation.PointerAdd(_, _, _) | Operation.PointerCast(_, _) | Operation.PointerEqual(_, _, _) | Operation.PointerReadUnaligned(_, _) | Operation.StaticView(_, _) | Operation.SliceLength(_) | Operation.SliceLiteral(_, _) | Operation.FunctionAddress(_, _) | Operation.StaticAddress(_) | Operation.StaticArrayView(_) | Operation.StaticArrayIndex(_, _, _) | Operation.TypeIdentity(_) | Operation.AtomicOrder(_) | Operation.ConstructArray(_, _) | Operation.RepeatArray(_, _) | Operation.IntegerBigEndianBytes(_, _) | Operation.CallerLocation(_) | Operation.ByteParts(_, _) | Operation.ProjectOptionalCell(_) | Operation.ReadResultField(_, _) | Operation.FinishResult | Operation.AtomicLoad(_, _) | Operation.AtomicCompareExchange(_, _, _, _, _) => {},
                _ => try require_no_values(values, span)
            }
            if owned { let _ = values.insert(slot) }
            aliases.push(origin)
        }
        var successors = List<(usize, List<(usize, OwnedAlias)>)>()
        var root_targets: (usize, usize?, usize?)? = none
        var owned_variant_targets: (usize, usize, List<usize?>)? = none
        let span = block.span
        let exiting = match read block.terminator {
            Terminator.Return(value) => {
                let local_escape = if is_borrowed_view(program, function.result), let present(loan) = aliases[value] {
                    if loan.root < state.len() && function.owned[loan.root].parameter.is_none() {
                        let root_ty = function.owned[loan.root].value_type
                        let holds_region = if let present(id) = program.types.product_of(root_ty) {
                            product_holds_region_borrow(program, id)
                        } else {
                            program.types.region_product_of(root_ty).is_present() || program.types.is_byte_view_data(root_ty) ||
                                program.types.is_text_data(root_ty) || program.types.slice_of(root_ty).is_present() ||
                                program.types.is_receiver_borrow(root_ty)
                        }
                        !holds_region
                    } else { false }
                } else { false }
                if consumed.contains(value) || local_escape {
                    throw InvalidIr(Violation.Ownership, span)
                }
                let _ = values.remove(value)
                true
            },
            Terminator.Raise(value) => {
                let err_borrowed = if let present(err_ty) = function.error { is_borrowed_view(program, err_ty) } else { false }
                let local_escape = if err_borrowed, let present(loan) = aliases[value] {
                    if loan.root < state.len() && function.owned[loan.root].parameter.is_none() {
                        let root_ty = function.owned[loan.root].value_type
                        let holds_region = if let present(id) = program.types.product_of(root_ty) {
                            product_holds_region_borrow(program, id)
                        } else {
                            program.types.region_product_of(root_ty).is_present() || program.types.is_byte_view_data(root_ty) ||
                                program.types.is_text_data(root_ty) || program.types.slice_of(root_ty).is_present() ||
                                program.types.is_receiver_borrow(root_ty)
                        }
                        !holds_region
                    } else { false }
                } else { false }
                if consumed.contains(value) || local_escape {
                    throw InvalidIr(Violation.Ownership, span)
                }
                let _ = values.remove(value)
                true
            },
            Terminator.Abort => false,
            Terminator.Panic(message) => {
                try verify_owned_alias(aliases, state, generations, message, span)
                false
            },
            Terminator.CallNever(_, arguments, _, _) => {
                for index in 0usize..arguments.len() {
                    let operand = arguments[index]
                    if consumed.contains(operand) { throw InvalidIr(Violation.Ownership, span) }
                    if values.remove(operand) { let _ = consumed.insert(operand) }
                    try verify_owned_alias(aliases, state, generations, arguments[index], span)
                }
                false
            },
            Terminator.Invoke(target, arguments, yes, no, _) => {
                for index in 0usize..arguments.len() {
                    let operand = arguments[index]
                    if consumed.contains(operand) { throw InvalidIr(Violation.Ownership, span) }
                    if values.remove(operand) { let _ = consumed.insert(operand) }
                    try verify_owned_alias(aliases, state, generations, arguments[index], span)
                }
                if let InvokeTarget.DirectOwned(_, success_root, failure_root) = target {
                    if let present(root) = success_root { try verify_vacant_root(state, root, span) }
                    if let present(root) = failure_root { try verify_vacant_root(state, root, span) }
                    root_targets = present((no.block, failure_root, success_root))
                }
                if let present(edge) = yes.as_view() {
                    successors.push(try owned_edge(program, function, edge, aliases, state, generations, mut values, span))
                }
                successors.push(try owned_edge(program, function, no, aliases, state, generations, mut values, span))
                false
            },
            Terminator.Jump(edge) => {
                successors.push(try owned_edge(program, function, edge, aliases, state, generations, mut values, span))
                false
            },
            Terminator.BranchReadVariant(id, variant, value, yes, no) => {
                try verify_owned_alias(aliases, state, generations, value, span)
                let source = aliases[value]
                let root = source.or(OwnedAlias(state.len(), 0usize, function.blocks.len(), 0usize)).root
                let definition = read enumeration(program, id).or_panic().variants[variant]
                var fields = List<(usize, OwnedAlias)>()
                for field in 0usize..definition.types.len() {
                    if is_owned(program, definition.types[field]) {
                        fields.push((field, OwnedAlias(root, 0usize, index, field)))
                    }
                }
                successors.push(try owned_edge(program, function, yes, aliases, state, generations, mut values, span, definition.types.len(), fields))
                successors.push(try owned_edge(program, function, no, aliases, state, generations, mut values, span))
                false
            },
            Terminator.BranchOptionalCell(_, operand, yes, no) => {
                var fields = List<(usize, OwnedAlias)>()
                if let present(loan) = aliases[operand] {
                    try verify_owned_alias(aliases, state, generations, operand, span)
                    fields.push((0usize, OwnedAlias(loan.root, 0usize, loan.source, loan.field)))
                }
                successors.push(try owned_edge(program, function, yes, aliases, state, generations, mut values, span, 1usize, fields))
                successors.push(try owned_edge(program, function, no, aliases, state, generations, mut values, span))
                false
            },
            Terminator.SwitchOptional(payload, operand, yes, no) => {
                var fields = List<(usize, OwnedAlias)>()
                if is_borrowed_view(program, program.types.copy_value_type(payload)), let present(loan) = aliases[operand] {
                    try verify_owned_alias(aliases, state, generations, operand, span)
                    fields.push((yes.arguments.len(), OwnedAlias(loan.root, 0usize, loan.source, loan.field)))
                }
                successors.push(try owned_edge(program, function, yes, aliases, state, generations, mut values, span, fields: fields))
                successors.push(try owned_edge(program, function, no, aliases, state, generations, mut values, span))
                false
            },
            Terminator.Branch(_, yes, no) | Terminator.SwitchOutcome(_, _, yes, no) | Terminator.BranchVariant(_, _, _, yes, no) => {
                successors.push(try owned_edge(program, function, yes, aliases, state, generations, mut values, span))
                successors.push(try owned_edge(program, function, no, aliases, state, generations, mut values, span))
                false
            }
            Terminator.SwitchOwnedOutcome(_, source, success_root, failure_root, yes, no) => {
                try initialized(state, source, span)
                state[source] = 0u8
                generations[source] = aliases.len()
                if let present(root) = success_root { try verify_vacant_root(state, root, span) }
                if let present(root) = failure_root { try verify_vacant_root(state, root, span) }
                root_targets = present((yes.block, success_root, failure_root))
                successors.push(try owned_edge(program, function, yes, aliases, state, generations, mut values, span))
                successors.push(try owned_edge(program, function, no, aliases, state, generations, mut values, span))
                false
            }
            Terminator.SwitchOwnedOptional(_, source, destination, yes, no) => {
                try initialized(state, source, span)
                state[source] = 0u8
                generations[source] = aliases.len()
                try verify_vacant_root(state, destination, span)
                root_targets = present((yes.block, present(destination), none))
                successors.push(try owned_edge(program, function, yes, aliases, state, generations, mut values, span))
                successors.push(try owned_edge(program, function, no, aliases, state, generations, mut values, span))
                false
            },
            Terminator.BranchOwnedVariant(_, _, source, fields, yes, no) => {
                try initialized(state, source, span)
                for destination in fields.as_slice() {
                    if let present(root) = destination { try verify_vacant_root(state, root, span) }
                }
                var yes_state = state.as_slice().to_vec()
                yes_state[source] = 0u8
                var yes_gens = generations.as_slice().to_vec()
                yes_gens[source] = aliases.len()
                successors.push(try owned_edge(program, function, yes, aliases, yes_state, yes_gens, mut values, span))
                successors.push(try owned_edge(program, function, no, aliases, state, generations, mut values, span))
                owned_variant_targets = present((yes.block, source, fields.as_slice().to_vec()))
                false
            }
        }
        try require_no_values(values, span)
        if exiting {
            for ridx in 0usize..state.len() {
                if state[ridx] != 0u8 && is_owned(program, function.owned[ridx].value_type) {
                    throw InvalidIr(Violation.Ownership, span)
                }
            }
        }
        loop {
            let popped = successors.pop()
            let present((successor, incoming)) = take popped else { break }
            let initialized_root = if let present((first, first_root, other_root)) = root_targets {
                if successor == first { first_root } else { other_root }
            } else { none }
            var alias_changed = false
            if input[successor].is_none() {
                if !incoming.is_empty() {
                    let target = successor
                    let _ = alias_inputs.insert(target, take incoming)
                    alias_changed = true
                }
            } else if let present(previous) = alias_inputs.get(successor) {
                var incoming_roots = Map<usize, usize>()
                for inc_idx in 0usize..incoming.len() {
                    let (target, actual) = incoming[inc_idx]
                    let _ = incoming_roots.insert(target, actual.root)
                }
                var merged = List<(usize, OwnedAlias)>()
                for prev_idx in 0usize..previous.len() {
                    let (parameter, loan) = previous[prev_idx]
                    if let present(actual_root) = incoming_roots.get(parameter), loan.root == *actual_root {
                        merged.push((parameter, loan))
                    }
                }
                if merged.len() != previous.len() {
                    let target = successor
                    let _ = alias_inputs.insert(target, take merged)
                    alias_changed = true
                }
            }
            let changed = if input[successor].is_none() {
                var incoming_state = state.as_slice().to_vec()
                if let present(root) = initialized_root { incoming_state[root] = 1u8 }
                if let present(target) = owned_variant_targets.as_view(), successor == target.0 {
                    incoming_state[target.1] = 0u8
                    for destination in target.2.as_slice() {
                        if let present(root) = destination { incoming_state[root] = 1u8 }
                    }
                }
                input[successor] = present(take incoming_state)
                true
            } else {
                let previous = input[successor].as_mut().or_panic()
                var changed = false
                for root in 0usize..state.len() {
                    var incoming_state = if initialized_root == present(root) { 1u8 } else { state[root] }
                    if let present(target) = owned_variant_targets.as_view(), successor == target.0 {
                        if root == target.1 { incoming_state = 0u8 }
                        else {
                            for destination in target.2.as_slice() {
                                if destination == present(root) { incoming_state = 1u8; break }
                            }
                        }
                    }
                    if previous[root] != 2u8 && previous[root] != incoming_state {
                        previous[root] = 2u8
                        changed = true
                    }
                }
                changed
            }
            let scheduled = successor
            if (changed || alias_changed) && queued.insert(successor) { pending.push(scheduled) }
        }
    }
}

pub parent fn successors(read terminator: Terminator): (usize?, usize?) {
    match terminator {
        Terminator.Jump(edge) => (present(edge.block), none),
        Terminator.Branch(_, yes, no) | Terminator.SwitchOutcome(_, _, yes, no) | Terminator.SwitchOptional(_, _, yes, no) =>
            (present(yes.block), present(no.block)),
        Terminator.SwitchOwnedOutcome(_, _, _, _, yes, no) | Terminator.SwitchOwnedOptional(_, _, _, yes, no) =>
            (present(yes.block), present(no.block)),
        Terminator.BranchVariant(_, _, _, yes, no) | Terminator.BranchOwnedVariant(_, _, _, _, yes, no) | Terminator.BranchReadVariant(_, _, _, yes, no) | Terminator.BranchOptionalCell(_, _, yes, no) =>
            (present(yes.block), present(no.block)),
        Terminator.Invoke(_, _, normal, error, _) => (
            if let present(edge) = normal { present(edge.block) } else { none }, present(error.block)),
        Terminator.Return(_) | Terminator.Raise(_) | Terminator.Abort | Terminator.Panic(_) | Terminator.CallNever(_, _, _, _) => (none, none)
    }
}

pub fn verify_result_initialization(read function: Function, fields: usize): Unit throws InvalidIr {
    var predecessors = with_capacity<List<usize>>(function.blocks.len())
    for _ in function.blocks.as_slice() { predecessors.push(List<usize>()) }
    var written = Set<(usize, usize)>()
    var reads = List<(usize, usize, Span)>()
    for index in 0usize..function.blocks.len() {
        let block = read function.blocks[index]
        let (first, second) = successors(block.terminator)
        for successor in [first, second] {
            if let present(next) = successor {
                if next >= function.blocks.len() { throw InvalidIr(Violation.BranchTarget, block.span) }
                let predecessor = index
                predecessors[next].push(predecessor)
            }
        }
        for instruction in block.instructions.as_slice() {
            let origin = index
            match read instruction.operation {
                Operation.InitializeResultField(_, field, _) => { let _ = written.insert((origin, field)) },
                Operation.ReadResultField(_, field) => {
                    if !written.contains((origin, field)) { reads.push((origin, field, instruction.span)) }
                },
                Operation.FinishResult => {
                    for field in 0usize..fields {
                        if !written.contains((origin, field)) {
                            let use_block = origin
                            reads.push((use_block, field, instruction.span))
                        }
                    }
                },
                _ => {}
            }
        }
    }
    var proven = Set<(usize, usize)>()
    var pending = List<usize>()
    for (index, field, span) in reads.as_slice() {
        if !proven.insert((index, field)) { continue }
        pending.push(index)
        while let present(block) = pending.pop() {
            if block == 0usize { throw InvalidIr(Violation.UninitializedResult, span) }
            for previous in predecessors[block].as_slice() {
                if !written.contains((previous, field)) && proven.insert((previous, field)) {
                    pending.push(previous)
                }
            }
        }
    }
}
