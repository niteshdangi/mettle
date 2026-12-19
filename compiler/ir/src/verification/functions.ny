import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import nylon_foundation.{ Span }
import nylon_types.{ CopyPayload, DataType, EnumRepresentation, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement }
import super.super.{ Function, FunctionId, InvalidIr, Operation, Product, Program, Terminator, Violation, enumeration, is_owned, nominal_product, product }
import super.super.ownership.{ successors, verify_owned_flow, verify_result_initialization }
import super.super.layout.{ LayoutFacts, valid_character, verify_layouts, verify_product_fields, verify_thin_pointer, verify_value_storage }
import super.blocks.{ verify_block }
import super.call_verification.{ cell_result_source, verify_callable }
import super.operands.{ exclusive_byte_descriptor, has_byte_tail, has_implementation, lookup, region_product, verify_outcome, verify_payload }

pub parent fn result_field(read program: Program, constructed: ProductId?, id: ProductId, field: usize, span: Span): DataType throws InvalidIr {
    let present(result) = constructed else { throw InvalidIr(Violation.Return, span) }
    if !result.is(id) { throw InvalidIr(Violation.Product, span) }
    let present(item) = product(program, result) else { throw InvalidIr(Violation.Product, span) }
    if field >= item.fields.len() { throw InvalidIr(Violation.Operand, span) }
    item.fields[field]
}

fn verify_cell_return_source(read program: Program, read function: Function, read reachable: List<bool>,
    source: usize): Unit throws InvalidIr {
    var predecessors = with_capacity<List<usize>>(function.blocks.len())
    var pending = List<(usize, usize)>()
    var seen = Set<(usize, usize)>()
    for _ in function.blocks.as_slice() { predecessors.push(List<usize>()) }
    for index in 0usize..function.blocks.len() {
        let block = read function.blocks[index]
        if !reachable[index] { throw InvalidIr(Violation.UnreachableBlock, block.span) }
        match read block.terminator {
            Terminator.Return(value) => pending.push((index, value)),
            _ => {}
        }
        let (first, second) = successors(block.terminator)
        for successor in [first, second] {
            if let present(next) = successor {
                let previous = index
                predecessors[next].push(previous)
            }
        }
    }
    while let present((index, value)) = pending.pop() {
        if !seen.insert((index, value)) { continue }
        let block = read function.blocks[index]
        let parameters = block.parameters.len()
        if value >= parameters {
            match read block.instructions[value - parameters].operation {
                Operation.Parameter(actual) if actual == source => {},
                Operation.BlackBox(_, operand) => pending.push((index, operand)),
                Operation.Call(target, arguments) => {
                    let present(callee) = lookup(program, target) else { throw InvalidIr(Violation.Return, block.span) }
                    let present(argument) = cell_result_source(program, callee) else { throw InvalidIr(Violation.Return, block.span) }
                    pending.push((index, arguments[argument]))
                },
                _ => { throw InvalidIr(Violation.Return, block.span) }
            }
            continue
        }
        for previous in predecessors[index].as_slice() {
            let predecessor = read function.blocks[previous]
            let argument = match read predecessor.terminator {
                Terminator.Jump(edge) =>
                    if value < edge.arguments.len() { present(edge.arguments[value]) } else { none },
                Terminator.Branch(_, yes, no) | Terminator.SwitchOutcome(_, _, yes, no) | Terminator.SwitchOptional(_, _, yes, no) | Terminator.SwitchOwnedOutcome(_, _, _, _, yes, no) | Terminator.SwitchOwnedOptional(_, _, _, yes, no) | Terminator.BranchVariant(_, _, _, yes, no) | Terminator.BranchOwnedVariant(_, _, _, _, yes, no) => {
                    let edge = if yes.block == index { read yes } else { read no }
                    if value < edge.arguments.len() { present(edge.arguments[value]) } else { none }
                },
                Terminator.Invoke(_, _, yes, no, _) => {
                    let edge = if no.block == index { read no } else { yes.as_view().or_panic() }
                    if value < edge.arguments.len() { present(edge.arguments[value]) } else { none }
                },
                Terminator.BranchReadVariant(_, _, _, yes, no) => {
                    let edge = if yes.block == index { read yes } else { read no }
                    let prefix = parameters - edge.arguments.len()
                    if value >= prefix { present(edge.arguments[value - prefix]) } else { none }
                },
                Terminator.BranchOptionalCell(_, pointer, yes, no) => {
                    if no.block == index { present(no.arguments[value]) }
                    else if value != 0usize { present(yes.arguments[value - 1usize]) }
                    else {
                        let prefix = predecessor.parameters.len()
                        if pointer < prefix { throw InvalidIr(Violation.Return, block.span) }
                        let cell = match read predecessor.instructions[pointer - prefix].operation {
                            Operation.ProjectOptionalCell(cell) => cell,
                            _ => { throw InvalidIr(Violation.Return, block.span) }
                        }
                        pending.push((previous, cell))
                        continue
                    }
                },
                _ => none
            }
            let present(slot) = argument else { throw InvalidIr(Violation.Return, block.span) }
            pending.push((previous, slot))
        }
    }
}

fn verify_function(read program: Program, read layouts: List<List<LayoutFacts?>>, id: FunctionId,
    read function: Function, ownership: bool): Unit throws InvalidIr {
    if function.blocks.is_empty() || !function.blocks[0usize].parameters.is_empty() {
        throw InvalidIr(Violation.Entry, function.span)
    }
    if program.types.read_atomic_of(function.result).is_present() {
        throw InvalidIr(Violation.Return, function.span)
    }
    if program.types.optional_cell_of(function.result).is_present() {
        throw InvalidIr(Violation.Return, function.span)
    }
    if let present(array) = program.types.array_of(function.result), array.hosted_layout().is_none() {
        throw InvalidIr(Violation.Return, function.span)
    }
    try verify_value_storage(program, layouts, function.result, function.span)
    for root in function.owned.as_slice() {
        try verify_value_storage(program, layouts, root.value_type, function.span)
    }
    if let present(pointer) = program.types.pointer_of(function.result) { try verify_thin_pointer(program, pointer, function.span) }
    if let present(id) = program.types.callable_of(function.result) { try verify_callable(program, id, function.span) }
    if !program.types.is_ordering(function.result) && program.types.byte_slice_pointer_of(function.result).is_none() &&
        program.types.product_of(function.result).is_none() && program.types.enumeration_of(function.result).is_none() &&
        program.types.array_of(function.result).is_none() &&
        program.types.callable_of(function.result).is_none() && program.types.erased_of(function.result).is_none() &&
        program.types.read_byte_product_of(function.result).is_none() && !program.types.is_raw_byte_pointer(function.result) &&
        program.types.outcome_of(function.result).is_none() && program.types.optional_payload_of(function.result).is_none() &&
        !program.types.is_text_data(function.result) && program.types.mutable_bytes_of(function.result).is_none() &&
        program.types.tracked_slice_of(function.result).is_none() && program.types.region_product_of(function.result).is_none() &&
        program.types.exclusive_byte_descriptor_of(function.result).is_none(),
        let DataType.Store(id) = function.result {
        if !program.types.contains(id) || nylon_types.store.layout.object_layout(program.types, id).is_none() {
            throw InvalidIr(Violation.Return, function.span)
        }
    }
    var region_parameter: usize? = none
    for index in 0usize..function.parameters.len() {
        let parameter = function.parameters[index]
        try verify_value_storage(program, layouts, parameter, function.span)
        if let present(id) = program.types.callable_of(parameter) { try verify_callable(program, id, function.span) }
        if parameter.is_scalar(Scalar.Never) { throw InvalidIr(Violation.Parameter, function.span) }
        if let present(pointer) = program.types.pointer_of(parameter) { try verify_thin_pointer(program, pointer, function.span) } else if let present((id, place_access)) = program.types.enumeration_place(parameter), let PointerAccess.Read = place_access {
                if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, function.span) }
            } else if let present((array, _)) = program.types.array_place(parameter) {
                if array.hosted_layout().is_none() { throw InvalidIr(Violation.Parameter, function.span) }
            } else if let present((id, _)) = program.types.product_place(parameter) {
                if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
            } else if let present((scalar, _)) = program.types.scalar_place(parameter) {
                if !scalar.has_scalar_storage() { throw InvalidIr(Violation.Parameter, function.span) }
            } else if let present(scalar) = program.types.read_atomic_of(parameter) {
                if !scalar.has_scalar_storage() || function.c_symbol.is_present() {
                    throw InvalidIr(Violation.Parameter, function.span)
                }
            } else if program.types.is_ordering(parameter) || program.types.byte_slice_pointer_of(parameter).is_present() {
            } else if let present(id) = program.types.product_of(parameter) {
                if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
            } else if let present(id) = program.types.enumeration_of(parameter) {
                if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, function.span) }
            } else if program.types.is_raw_byte_pointer(parameter) {
                throw InvalidIr(Violation.Parameter, function.span)
            } else if let present((_, access)) = program.types.optional_cell_of(parameter) {
                match access {
                    PointerAccess.Read => { if function.c_symbol.is_present() { throw InvalidIr(Violation.Parameter, function.span) } },
                    PointerAccess.Mut => { throw InvalidIr(Violation.Parameter, function.span) }
                }
            } else if let present(id) = program.types.read_byte_product_of(parameter) {
                if !has_byte_tail(program, id) { throw InvalidIr(Violation.Product, function.span) }
            } else if program.types.callable_of(parameter).is_present() || program.types.erased_of(parameter).is_present() {
            } else if let present(array) = program.types.array_of(parameter) {
                if array.hosted_layout().is_none() { throw InvalidIr(Violation.Parameter, function.span) }
            } else if let present(outcome) = program.types.outcome_of(parameter) {
                try verify_outcome(program, outcome, function.span)
            } else if let present(payload) = program.types.optional_payload_of(parameter) {
                try verify_payload(program, payload, function.span, true)
            } else if let present((element, backing)) = program.types.tracked_slice_of(parameter) {
                match backing {
                    SliceBacking.Parameter(_) | SliceBacking.Anonymous | SliceBacking.Static => {},
                    _ => { throw InvalidIr(Violation.Parameter, function.span) }
                }
                match element {
                    SliceElement.Product(id) => {
                        if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
                    },
                    SliceElement.Enumeration(id) => {
                        if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, function.span) }
                    },
                    SliceElement.Optional(payload) => try verify_payload(program, payload, function.span, true),
                    SliceElement.Store(id) => {
                        if !program.types.contains(id) || nylon_types.store.layout.object_layout(program.types, id).is_none() {
                            throw InvalidIr(Violation.Parameter, function.span)
                        }
                    },
                    _ => {}
                }
            } else if let present(backing) = program.types.mutable_bytes_of(parameter) {
                if !backing.is(SliceBacking.Anonymous) || function.c_symbol.is_present() {
                    throw InvalidIr(Violation.Parameter, function.span)
                }
            } else if let present((id, backing)) = program.types.exclusive_byte_descriptor_of(parameter) {
                let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, function.span) }
                if !exclusive_byte_descriptor(program.types, item) || !backing.is(SliceBacking.Anonymous) || function.c_symbol.is_present() {
                    throw InvalidIr(Violation.Parameter, function.span)
                }
            } else if let present((id, backing)) = program.types.region_product_of(parameter) {
                if region_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
                if !backing.is(SliceBacking.Static) && program.types.region_parameter_of(parameter).is_none() {
                    throw InvalidIr(Violation.Parameter, function.span)
                }
            } else if program.types.is_text_data(parameter) {
            } else if let DataType.Store(id) = parameter {
                if !program.types.contains(id) || nylon_types.store.layout.object_layout(program.types, id).is_none() {
                    throw InvalidIr(Violation.Parameter, function.span)
                }
            }
        if let present(source) = program.types.region_parameter_of(parameter) {
            if source >= function.parameters.len() { throw InvalidIr(Violation.Parameter, function.span) }
            if region_parameter.is_none() { region_parameter = present(source) }
        }
    }
    if let present(id) = program.types.product_of(function.result), product(program, id).is_none() {
        throw InvalidIr(Violation.Product, function.span)
    }
    if let present((id, backing)) = program.types.region_product_of(function.result) {
        if region_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
        match backing {
            SliceBacking.Static => {},
            SliceBacking.Anonymous | SliceBacking.Temporary(_) => { throw InvalidIr(Violation.Return, function.span) },
            SliceBacking.Parameter(source) => {
                if region_parameter != present(source) && (source >= function.parameters.len() ||
                    (!program.types.is_receiver_borrow(function.parameters[source]) &&
                        (if let present(_) = program.types.mut_product_place(function.parameters[source]) { false } else { true }))) {
                    throw InvalidIr(Violation.Return, function.span)
                }
            }
        }
    }
    if program.types.exclusive_byte_descriptor_of(function.result).is_present() {
        throw InvalidIr(Violation.Return, function.span)
    }
    if program.types.mutable_bytes_of(function.result).is_present() {
        if function.parameters.is_empty() { throw InvalidIr(Violation.Return, function.span) }
    }
    let result_param_text = if let present(SliceBacking.Parameter(_)) = program.types.text_backing_of(function.result) { true } else { false }
    if (result_param_text || program.types.tracked_slice_of(function.result).is_present()) && !program.types.is_plain_view_data(function.result) {
        let has_recv = !function.parameters.is_empty()
        if let present(source) = program.types.region_parameter_of(function.result) {
            if region_parameter != present(source) && !(source == 0usize && has_recv) && source >= function.parameters.len() {
                throw InvalidIr(Violation.Return, function.span)
            }
        } else if !has_recv {
            throw InvalidIr(Violation.Return, function.span)
        }
        if let present((element, _)) = program.types.tracked_slice_of(function.result) {
            match element {
                SliceElement.Product(id) => {
                    if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
                },
                SliceElement.Enumeration(id) => {
                    if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, function.span) }
                },
                SliceElement.Optional(payload) => try verify_payload(program, payload, function.span, true),
                SliceElement.Store(id) => {
                    if !program.types.contains(id) || nylon_types.store.layout.object_layout(program.types, id).is_none() {
                        throw InvalidIr(Violation.Return, function.span)
                    }
                },
                _ => {}
            }
        }
    }
    if let present(id) = program.types.enumeration_of(function.result), enumeration(program, id).is_none() {
        throw InvalidIr(Violation.Enumeration, function.span)
    }
    if let present(outcome) = program.types.outcome_of(function.result) { try verify_outcome(program, outcome, function.span) }
    if let present(payload) = program.types.optional_payload_of(function.result) { try verify_payload(program, payload, function.span, true) }
    let constructed = function.constructed_result(program.types)
    if let present(id) = program.types.mut_product_place(function.result) {
        let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, function.span) }
        if function.c_symbol.is_present() || function.error.is_present() {
            throw InvalidIr(Violation.Return, function.span)
        }
        if constructed.is_present() {
            if item.byte_tail || layouts[id.module_index][id.index].is_none() || item.region_field.is_present() {
                throw InvalidIr(Violation.Return, function.span)
            }
            for field in item.fields.as_slice() {
                if let present(scalar) = field.scalar(), !scalar.has_scalar_storage() {
                    throw InvalidIr(Violation.Product, function.span)
                }
            }
        } else if let present(source) = function.result_source {
            if source >= function.parameters.len() { throw InvalidIr(Violation.Return, function.span) }
        } else {
            let present(layout) = layouts[id.module_index][id.index] else {
                throw InvalidIr(Violation.Return, function.span)
            }
            if !layout.address_only { throw InvalidIr(Violation.Return, function.span) }
        }
    } else if let present(source) = function.result_source {
        if source >= function.parameters.len() { throw InvalidIr(Violation.Return, function.span) }
        if cell_result_source(program, function).is_none() {
            if let present((id, place_access)) = program.types.product_place(function.result), let PointerAccess.Read = place_access {
                    if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
                } else if let present((_, _)) = program.types.scalar_place(function.result) {} else if program.types.byte_slice_pointer_of(function.result).is_present() {} else if let present(id) = program.types.read_byte_product_of(function.result) {
                    if !has_byte_tail(program, id) { throw InvalidIr(Violation.Return, function.span) }
                } else if program.types.optional_payload_of(function.result).is_present() {
                } else if program.types.is_static_bytes_data(function.result) {
                    throw InvalidIr(Violation.Return, function.span)
                } else if let present(backing) = program.types.text_backing_of(function.result) {
                    match backing {
                        SliceBacking.Anonymous | SliceBacking.Parameter(_) => {},
                        _ => { throw InvalidIr(Violation.Return, function.span) }
                    }
                } else if program.types.tracked_slice_of(function.result).is_present() ||
                    program.types.mutable_bytes_of(function.result).is_present() ||
                    program.types.region_product_of(function.result).is_present() {
                } else {
                    throw InvalidIr(Violation.Return, function.span)
                }
        }
    } else if let present(id) = program.types.read_product_place(function.result) {
        if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
    } else if let present(id) = program.types.read_byte_product_of(function.result) {
        if !has_byte_tail(program, id) || function.parameters.is_empty() {
            throw InvalidIr(Violation.Return, function.span)
        }
    } else if (if let present((SliceElement.Byte, SliceBacking.Anonymous)) = program.types.tracked_slice_of(function.result) { true } else { false }) ||
        (if let present(SliceBacking.Anonymous) = program.types.text_backing_of(function.result) { true } else { false }) {
        if function.parameters.is_empty() { throw InvalidIr(Violation.Return, function.span) }
    } else if program.types.is_raw_byte_pointer(function.result) {
        throw InvalidIr(Violation.Return, function.span)
    } else if let present((_, _)) = program.types.scalar_place(function.result) {
        // A scalar view result (`read S from self`) derives from a parameter, like product views.
        if function.parameters.is_empty() { throw InvalidIr(Violation.Return, function.span) }
    } else if program.types.stored_type(function.result).is_present() ||
        (program.types.is_byte_view_data(function.result) && !program.types.is_static_bytes_data(function.result) && program.types.region_parameter_of(function.result).is_none()) {
        throw InvalidIr(Violation.Return, function.span)
    }
    if let present((el, eb)) = program.types.tracked_slice_of(function.result),
        let SliceBacking.Anonymous = eb, let SliceElement.Product(id) = el {
        if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
        if function.parameters.is_empty() { throw InvalidIr(Violation.Return, function.span) }
    }
    if let present(error) = function.error {
        try verify_value_storage(program, layouts, error, function.span)
        let ok_result = program.types.is_effect_success(function.result) || program.types.is_byte_view_data(function.result) || program.types.slice_of(function.result).is_present() || program.types.is_text_data(function.result) || program.types.stored_type(function.result).is_present() || program.types.is_receiver_borrow(function.result) ||
            program.types.byte_slice_pointer_of(function.result).is_present() ||
            program.types.callable_of(function.result).is_present() ||
            program.types.region_product_of(function.result).is_present() ||
            program.types.mutable_bytes_of(function.result).is_present()
        let is_anon_bytes_err = if let present((SliceElement.Byte, SliceBacking.Anonymous)) = program.types.tracked_slice_of(error) { true } else { false }
        if program.types.is_thin_pointer(error) || program.types.optional_cell_of(error).is_present() || program.types.is_raw_byte_pointer(error) || program.types.array_of(error).is_present() || program.types.outcome_of(error).is_present() || is_anon_bytes_err { throw InvalidIr(Violation.Effect, function.span) }
        if program.types.effect_payload(error).is_none() || !ok_result {
            throw InvalidIr(Violation.Effect, function.span)
        }
        if let present(id) = program.types.product_of(error), product(program, id).is_none() {
            throw InvalidIr(Violation.Product, function.span)
        }
        if let present(id) = program.types.enumeration_of(error), enumeration(program, id).is_none() {
            throw InvalidIr(Violation.Enumeration, function.span)
        }
        if let present(payload) = program.types.optional_payload_of(error) { try verify_payload(program, payload, function.span, true) }
    }
    var pending = List<usize>()
    var array_sites = Set<u32>()
    var visited = List<bool>()
    var enum_places = false
    visited.resize(function.blocks.len(), false)
    pending.push(0usize)
    while let present(index) = pending.pop() {
        if visited[index] { continue }
        visited[index] = true
        let block = read function.blocks[index]
        try verify_block(program, layouts, id, function, block, constructed, mut array_sites)
        for parameter in block.parameters.as_slice() {
            if let present(_) = program.types.read_enumeration_place(parameter) { enum_places = true; break }
        }
        let (first, second) = successors(block.terminator)
        if let present(next) = second { pending.push(next) }
        if let present(next) = first { pending.push(next) }
    }
    if let present(source) = cell_result_source(program, function) { try verify_cell_return_source(program, function, visited, source) }
    if let present(result) = constructed {
        let present(item) = product(program, result) else { throw InvalidIr(Violation.Product, function.span) }
        try verify_result_initialization(function, item.fields.len())
    }
    if enum_places || !function.owned.is_empty() || (ownership && function_needs_owned_flow(program, function, visited)) {
        try verify_owned_flow(program, function)
    }
}

fn function_needs_owned_flow(read program: Program, read function: Function, read visited: List<bool>): bool {
    for parameter in function.parameters.as_slice() {
        if is_owned(program, parameter) { return true }
    }
    for index in 0usize..function.blocks.len() {
        if !visited[index] { continue }
        let block = read function.blocks[index]
        for instruction in block.instructions.as_slice() {
            let touches = match read instruction.operation {
                Operation.InitOwned(_, _) | Operation.MoveOwned(_) | Operation.OwnedOptionalPresent(_) | Operation.BorrowOwned(_, _) | Operation.DropOwned(_) | Operation.SplitOwned(_, _, _) | Operation.ReplaceOptionalCell(_, _, _) => true,
                Operation.BlackBox(ty, _) => is_owned(program, ty),
                Operation.Construct(pid, _) => is_owned(program, program.types.product_data(pid)),
                Operation.SliceLiteral(element, _) => is_owned(program, program.types.slice_element_value_type(element)),
                Operation.ConstructVariant(eid, _, _) | Operation.EnumVariant(eid, _) =>
                    is_owned(program, program.types.enumeration_data(eid)),
                Operation.ConstructOutcome(outcome, _, _) =>
                    is_owned(program, program.types.effect_value_type(outcome.ok)) ||
                    is_owned(program, program.types.effect_value_type(outcome.err)),
                Operation.ConstructOptional(payload, _) =>
                    is_owned(program, program.types.copy_value_type(payload)),
                Operation.Call(cid, _) | Operation.CallVariadic(cid, _, _) | Operation.RawWitnessCall(cid, _, _) | Operation.CaptureCall(cid, _) => {
                    let callee = read program.modules[cid.module_index].functions[cid.index]
                    is_owned(program, callee.result) ||
                        (if let present(err) = callee.error { is_owned(program, err) } else { false })
                },
                Operation.Ext(ext) => ext.kind == 56u8 || (ext.kind == 5u8 && is_owned(program, ext.decode_type())),
                _ => false
            }
            if touches { return true }
        }
        let term_touches = match read block.terminator {
            Terminator.Invoke(target, _, _, _, _) => if let super.super.InvokeTarget.DirectOwned(_, _, _) = target { true } else { false },
            Terminator.BranchReadVariant(_, _, _, _, _) | Terminator.SwitchOwnedOutcome(_, _, _, _, _, _) | Terminator.SwitchOwnedOptional(_, _, _, _, _) | Terminator.BranchOwnedVariant(_, _, _, _, _, _) => true,
            _ => false
        }
        if term_touches { return true }
    }
    false
}

fn valid_static_value(read program: Program, ty: DataType, read values: List<(Scalar, u128)>, mut index: usize): bool {
    if let present(sc) = ty.scalar() {
        if index >= values.len() || !values[index].0.is(sc) { return false }
        let bits = values[index].1
        index += 1usize
        if sc.is(Scalar.Unit) { return bits == 0u128 }
        if !sc.has_scalar_storage() { return false }
        if sc.is(Scalar.Char) { return valid_character(bits) }
        if sc.is_float() { return sc.is(Scalar.F64) || bits <= 0xffffffffu128 }
        return bits <= (if sc.is(Scalar.Bool) { 1u128 } else { sc.integer_mask() })
    }
    if let present(id) = program.types.product_of(ty) {
        let present(item) = product(program, id) else { return false }
        for field in item.fields.as_slice() {
            if !valid_static_value(program, field, values, mut index) { return false }
        }
        return true
    }
    if let present(array) = program.types.array_of(ty) {
        for _ in 0usize..array.count {
            if !valid_static_value(program, DataType.from_scalar(array.element), values, mut index) { return false }
        }
        return true
    }
    false
}

internal fn check_program(read program: Program, mut issues: List<InvalidIr>): Unit throws InvalidIr {
    for item in program.statics.as_slice() {
        let valid = match item.initializer {
            nylon_types.StaticInitializer.Scalar(scalar, bits) | nylon_types.StaticInitializer.MutableScalar(scalar, bits) =>
                if !scalar.has_scalar_storage() { false }
                else if scalar.is(Scalar.Char) { valid_character(bits) }
                else if scalar.is_float() { scalar.is(Scalar.F64) || bits <= 0xffffffffu128 }
                else { bits <= (if scalar.is(Scalar.Bool) { 1u128 } else { scalar.integer_mask() }) },
            nylon_types.StaticInitializer.AtomicNull(pointee) => pointee.has_scalar_storage(),
            nylon_types.StaticInitializer.AtomicAddress(pointee, bits) => pointee.has_scalar_storage() && bits <= Scalar.U64.integer_mask(),
            nylon_types.StaticInitializer.AtomicRelocation(pointee, slot) => pointee.has_scalar_storage() && slot < program.statics.len(),
            nylon_types.StaticInitializer.Aggregate(ty) => {
                var index = 0usize
                let valid = valid_static_value(program, ty, item.values, mut index)
                valid && index == item.values.len()
            },
            nylon_types.StaticInitializer.EmptyOptionalCell(payload) =>
                product(program, payload).is_none() || is_owned(program, program.types.product_data(payload))
        }
        if !valid { throw InvalidIr(Violation.Operand, item.span) }
    }
    for array in program.static_arrays.as_slice() {
        let element = array.element
        if !element.has_scalar_storage() { throw InvalidIr(Violation.Operand, array.span) }
        let mask = if element.is(Scalar.Bool) { 1u128 }
            else if element.is(Scalar.F32) { 0xffffffffu128 }
            else if element.is(Scalar.F64) { 0xffffffffffffffffu128 }
            else { element.integer_mask() }
        for bits in array.values.as_slice() {
            let valid = if element.is(Scalar.Char) { valid_character(bits) } else { bits <= mask }
            if !valid {
                throw InvalidIr(Violation.Operand, array.span)
            }
        }
    }
    for signature in program.callables.as_slice() {
        // Global callable contracts carry no declaration span; references are checked at their use sites.
        if signature.result.is_scalar(Scalar.Never) ||
            (if let present(CopyPayload.Scalar(Scalar.Never)) = signature.error { true } else { false }) { throw InvalidIr(Violation.CallTarget, Span.no_source()) }
        for parameter in signature.parameters.as_slice() {
            if let present((_, _)) = program.types.product_place(parameter) {} else if let present(_) = program.types.pointer_of(parameter) {} else if let present((_, _)) = program.types.scalar_place(parameter) {} else if program.types.product_of(parameter).is_present() || program.types.enumeration_of(parameter).is_present() {} else if program.types.byte_slice_pointer_of(parameter).is_present() {} else if program.types.read_byte_product_of(parameter).is_present() {} else if program.types.is_ordering(parameter) || program.types.read_atomic_of(parameter).is_present() || program.types.is_raw_byte_pointer(parameter) || program.types.optional_cell_of(parameter).is_present() || program.types.callable_of(parameter).is_present() || program.types.erased_of(parameter).is_present() || program.types.array_of(parameter).is_present() || program.types.outcome_of(parameter).is_present() { throw InvalidIr(Violation.CallTarget, Span.no_source()) } else if program.types.optional_payload_of(parameter).is_present() {} else if parameter.is_scalar(Scalar.Never) { throw InvalidIr(Violation.CallTarget, Span.no_source())             } else if let present(backing) = program.types.text_backing_of(parameter) {
                match backing {
                    SliceBacking.Anonymous | SliceBacking.Static => {},
                    _ => { throw InvalidIr(Violation.CallTarget, Span.no_source()) }
                }
            } else if program.types.region_product_of(parameter).is_present() || program.types.tracked_slice_of(parameter).is_present() {
            } else if program.types.mutable_bytes_of(parameter).is_present() || program.types.exclusive_byte_descriptor_of(parameter).is_present() {
                throw InvalidIr(Violation.CallTarget, Span.no_source())
            } else if let DataType.Store(id) = parameter {
                if !program.types.contains(id) || nylon_types.store.layout.object_layout(program.types, id).is_none() {
                    throw InvalidIr(Violation.CallTarget, Span.no_source())
                }
            } else {
                throw InvalidIr(Violation.CallTarget, Span.no_source())
            }
        }
    }
    for module_ir in program.modules.as_slice() {
        for entry in module_ir.enumerations.as_slice() {
            let present(item) = entry.as_view() else { continue }
            if !item.variants.is_empty() {
                let present(tag_type) = item.representation.tag() else { throw InvalidIr(Violation.Enumeration, item.span) }
                if tag_type.integer_width() == 0u32 || item.tags.is_empty() {
                    throw InvalidIr(Violation.Enumeration, item.span)
                }
                let mask = tag_type.integer_mask()
                for tag in item.tags.iter() {
                    if *tag > mask { throw InvalidIr(Violation.Enumeration, item.span) }
                }
                let EnumRepresentation.Native = item.representation else { throw InvalidIr(Violation.Enumeration, item.span) }
                if item.variants.len() != item.tags.len() { throw InvalidIr(Violation.Enumeration, item.span) }
                var first = 1usize
                for index in 0usize..item.variants.len() {
                    let variant = read item.variants[index]
                    if variant.first != first || !item.tags.contains(index as u128) {
                        throw InvalidIr(Violation.Enumeration, item.span)
                    }
                    for field in variant.types.as_slice() {
                        if item.copyable && is_owned(program, field) { throw InvalidIr(Violation.Ownership, item.span) }
                        if let present((_, _)) = program.types.scalar_place(field) {} else if let present((target, _)) = program.types.product_place(field) {
                                if nominal_product(program, target).is_none() { throw InvalidIr(Violation.Product, item.span) }
                            } else if let present(pointer) = program.types.pointer_of(field) {
                                try verify_thin_pointer(program, pointer, item.span)
                            } else if let present((target, place_access)) = program.types.enumeration_place(field), let PointerAccess.Read = place_access {
                                if enumeration(program, target).is_none() { throw InvalidIr(Violation.Enumeration, item.span) }
                            } else if let present(target) = program.types.product_of(field) {
                                if nominal_product(program, target).is_none() { throw InvalidIr(Violation.Product, item.span) }
                            } else if let present(target) = program.types.enumeration_of(field) {
                                if enumeration(program, target).is_none() { throw InvalidIr(Violation.Enumeration, item.span) }
                            } else if program.types.byte_slice_pointer_of(field).is_present() {} else if program.types.is_ordering(field) || program.types.read_atomic_of(field).is_present() || program.types.is_raw_byte_pointer(field) || program.types.optional_cell_of(field).is_present() || program.types.erased_of(field).is_present() { throw InvalidIr(Violation.Enumeration, item.span) } else if let present(target) = program.types.read_byte_product_of(field) {
                                if !has_byte_tail(program, target) { throw InvalidIr(Violation.Product, item.span) }
                            } else if let present(c) = program.types.callable_of(field) {
                                try verify_callable(program, c, item.span)
                            } else if field.is_scalar(Scalar.Never) { throw InvalidIr(Violation.Enumeration, item.span) } else if program.types.array_of(field).is_present() {} else if let present(payload) = program.types.optional_payload_of(field) {
                                try verify_payload(program, payload, item.span, !item.copyable)
                            } else if let present(outcome) = program.types.outcome_of(field) {
                                try verify_outcome(program, outcome, item.span)
                            } else if let present(backing) = program.types.text_backing_of(field) {
                                if let SliceBacking.Temporary(_) = backing { throw InvalidIr(Violation.Enumeration, item.span) }
                            } else if program.types.tracked_slice_of(field).is_present() || program.types.mutable_bytes_of(field).is_present() {
                            } else if let present((target, _)) = program.types.region_product_of(field) {
                                if nominal_product(program, target).is_none() { throw InvalidIr(Violation.Product, item.span) }
                            } else if program.types.exclusive_byte_descriptor_of(field).is_present() {
                                throw InvalidIr(Violation.Enumeration, item.span)
                            } else if let DataType.Store(id) = field {
                                if !program.types.contains(id) || nylon_types.store.layout.object_layout(program.types, id).is_none() {
                                    throw InvalidIr(Violation.Enumeration, item.span)
                                }
                            } else {
                                throw InvalidIr(Violation.Enumeration, item.span)
                            }
                    }
                    first += variant.types.len()
                }
                if first == 1usize { throw InvalidIr(Violation.Enumeration, item.span) }
            }
        }
    }
    try verify_product_fields(program)
    let layouts = try verify_layouts(program)
    for item in program.statics.as_slice() {
        if let nylon_types.StaticInitializer.EmptyOptionalCell(payload) = item.initializer, product(program, payload).is_present() {
            try verify_value_storage(program, layouts, program.types.optional_cell(payload, PointerAccess.Read), item.span)
        }
    }
    if let present(entry) = program.entry {
        let present(function) = lookup(program, entry) else {
            throw InvalidIr(Violation.Entry, Span.no_source())
        }
        if function.c_symbol.is_present() || function.error.is_present() || !function.parameters.is_empty() ||
            (!function.result.is_scalar(Scalar.I32) && !function.result.is_scalar(Scalar.Unit)) {
            throw InvalidIr(Violation.Entry, function.span)
        }
    }
    var ownership = false
    for module_ir in program.modules.as_slice() {
        for entry in module_ir.products.as_slice() {
            if let present(item) = entry.as_view(), !item.copyable { ownership = true; break }
        }
        if ownership { break }
        for entry in module_ir.enumerations.as_slice() {
            if let present(item) = entry.as_view(), !item.copyable { ownership = true; break }
        }
        if ownership { break }
    }
    var symbols = Map<List<u8>, FunctionId>()
    for module_index in 0usize..program.modules.len() {
        let functions = read program.modules[module_index].functions
        for index in 0usize..functions.len() {
            let function = read functions[index]
            if let present(symbol) = function.c_symbol.as_view() {
                let name = symbol.name.as_slice()
                if (function.blocks.is_empty() && !function.owned.is_empty()) || !nylon_types.hosted_c_symbol(name) ||
                    (symbol.variadic && function.parameters.is_empty()) ||
                    name == b"nylon_rt_cleanup" || name == b"nylon_rt_unwind_begin" || name == b"nylon_rt_unwind_end" ||
                    name == b"nylon_rt_run_c" || name == b"nylon_rt_unwind_failed" ||
                    name == b"__gxx_personality_v0" ||

                    !program.types.is_c_value(function.result) || function.track_caller || function.error.is_present() || function.result_source.is_present() {
                    throw InvalidIr(Violation.CImport, function.span)
                }
                for parameter in function.parameters.as_slice() {
                    if !program.types.is_c_value(parameter) || parameter.is_scalar(Scalar.Never) {
                        throw InvalidIr(Violation.Parameter, function.span)
                    }
                }
                if let present(previous) = symbols.get(symbol.name) {
                    let earlier = lookup(program, *previous).or_panic()
                    if earlier.c_symbol.as_view().or_panic().variadic != symbol.variadic ||
                        earlier.c_symbol.as_view().or_panic().unwind != symbol.unwind ||
                        !nylon_types.same_c_signature(earlier.result, earlier.parameters.as_slice(), function.result, function.parameters.as_slice()) {
                        throw InvalidIr(Violation.CImport, function.span)
                    }
                    if function.blocks.is_empty() { continue }
                    if !earlier.blocks.is_empty() { throw InvalidIr(Violation.CImport, function.span) }
                }
                let _ = symbols.insert(name.to_vec(), FunctionId(module_index, index))
                if function.blocks.is_empty() { continue }
            } else if function.blocks.is_empty() && module_index > 0usize { continue }
            // Keep going after a bad function so one run reports every one.
            match capture verify_function(program, layouts, FunctionId(module_index, index), function, ownership) {
                success(_) => {},
                failure(issue) => issues.push(issue)
            }
        }
    }
    if !issues.is_empty() { throw issues[0usize] }
}

pub parent fn verify_erased_subject(read program: Program, read values: List<DataType>, subject: usize, span: Span): Unit throws InvalidIr {
    if subject >= values.len() { throw InvalidIr(Violation.Operand, span) }
    let present(shape) = program.types.erased_of(values[subject]) else { throw InvalidIr(Violation.Operand, span) }
    if shape >= program.erased.len() { throw InvalidIr(Violation.Operand, span) }
}

// A place an erased view may point at: the erased data pointer stands for the method receiver.
pub parent fn erasable_place(read program: Program, value: DataType): bool {
    if let present((_, _)) = program.types.product_place(value) { true } else if let present((_, _)) = program.types.scalar_place(value) { true } else if let present((_, place_access)) = program.types.enumeration_place(value), let PointerAccess.Read = place_access { true } else { match value {
        _ => false,
    } }
}

// Each table function takes the receiver place first, then the shape method's parameters, and
// returns its result; parent tables follow the shape's parents.
pub parent fn verify_erased_table(read program: Program, read table: nylon_types.ErasedTable, span: Span): Unit throws InvalidIr {
    if table.shape >= program.erased.len() { throw InvalidIr(Violation.CallTarget, span) }
    let shape = read program.erased[table.shape]
    if table.functions.len() != shape.methods.len() || table.parents.len() != shape.parents.len() {
        throw InvalidIr(Violation.CallTarget, span)
    }
    for index in 0usize..table.functions.len() {
        let reference = table.functions[index]
        let present(callee) = lookup(program, FunctionId(reference.module_index, reference.index)) else {
            throw InvalidIr(Violation.CallTarget, span)
        }
        let method = read shape.methods[index]
        if !has_implementation(callee) || callee.c_symbol.is_present() || callee.error.is_present() || callee.parameters.len() != method.parameters.len() + 1usize ||
            !erasable_place(program, callee.parameters[0usize]) || !callee.result.is(method.result) {
            throw InvalidIr(Violation.CallTarget, span)
        }
        for position in 0usize..method.parameters.len() {
            if !callee.parameters[position + 1usize].is(method.parameters[position]) { throw InvalidIr(Violation.CallTarget, span) }
        }
    }
    for index in 0usize..table.parents.len() {
        if table.parents[index].shape != shape.parents[index] { throw InvalidIr(Violation.CallTarget, span) }
        try verify_erased_table(program, table.parents[index], span)
    }
}
