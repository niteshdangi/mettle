import alloc.hash_map.{ Map, Set }
import alloc.vec.List
import nylon_foundation.Span
import nylon_types.{ CopyPayload, DataType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement }
import super.{ Block, Edge, Function, InvalidIr, InvokeTarget, Operation, Program, Terminator, Violation, enumeration, is_owned, read_variant_field }
import super.ownership.product_holds_region_borrow
import super.verification.call_verification.{ cell_result_source, verify_call, verify_erased_call, verify_indirect }
import super.verification.operands.{ compatible_operand, lookup, owned_root, result_edge_payload, verify_outcome, verify_payload }

fn verify_edge(read program: Program, read function: Function, read values: List<DataType>, read live: Map<u32, usize>, read edge: Edge, span: Span,
    payload: DataType? = none): Unit throws InvalidIr {
    if let present(ty) = payload { try verify_edge_fields(program, function, values, live, edge, span, [ty]) }
    else {
        let empty = [DataType.from_scalar(Scalar.Unit); 0]
        try verify_edge_fields(program, function, values, live, edge, span, read empty[..])
    }
}

fn verify_edge_fields(read program: Program, read function: Function, read values: List<DataType>, read live: Map<u32, usize>, read edge: Edge, span: Span,
    read fields: [DataType], prefix: bool = false, exact_fields: bool = false): Unit throws InvalidIr {
    if edge.block == 0usize || edge.block >= function.blocks.len() {
        throw InvalidIr(Violation.BranchTarget, span)
    }
    let parameters = read function.blocks[edge.block].parameters
    let count = edge.arguments.len()
    if count + fields.len() != parameters.len() {
        throw InvalidIr(Violation.EdgeArguments, span)
    }
    for index in 0usize..fields.len() {
        let parameter = if prefix { index } else { count + index }
        let expected = parameters[parameter]
        let actual = fields[index]
        if !(if exact_fields { expected.is(actual) } else { compatible_operand(program, expected, actual) }) {
            throw InvalidIr(Violation.EdgeArguments, span)
        }
    }
    for index in 0usize..count {
        let argument = edge.arguments[index]
        let parameter = if prefix { fields.len() + index } else { index }
        if argument >= values.len() || !compatible_operand(program, parameters[parameter], values[argument]) {
            throw InvalidIr(Violation.EdgeArguments, span)
        }
        if let present(site) = program.types.temporary_site_of(values[argument]) {
            let present(slot) = live.get(site) else { throw InvalidIr(Violation.EdgeArguments, span) }
            if *slot != argument { throw InvalidIr(Violation.EdgeArguments, span) }
        }
    }
}

fn return_slice_matches(read types: nylon_types.TypeStore, expected: DataType, actual: DataType): bool {
    let present((el, eb)) = types.tracked_slice_of(expected) else { return false }
    let SliceBacking.Parameter(_) = eb else { return false }
    let present((al, ab)) = types.tracked_slice_of(actual) else { return false }
    if let SliceBacking.Anonymous = ab, el.is(al) { return true }
    if let SliceElement.Byte = el, let SliceElement.Byte = al {
        return match ab { SliceBacking.Anonymous | SliceBacking.Static => true, _ => false }
    }
    false
}

pub parent fn verify_terminator(read program: Program, read function: Function, read block: Block,
    read values: List<DataType>, mut live: Map<u32, usize>, constructed: ProductId?): Unit throws InvalidIr {
    match read block.terminator {
        Terminator.Return(value) => {
            if function.result.is_scalar(Scalar.Never) || value >= values.len() {
                throw InvalidIr(Violation.Return, block.span)
            }
            let actual = values[value]
            let is_anon_bytes = if let present((SliceElement.Byte, SliceBacking.Anonymous)) = program.types.tracked_slice_of(actual) { true } else { false }
            if return_slice_matches(program.types, function.result, actual) {
            } else if let present(ep) = program.types.mut_product_place(function.result), let present(ap) = program.types.product_of(actual), ep.is(ap) {
            } else if function.unsafe_call && program.types.is_text_data(function.result) && is_anon_bytes {
            } else if !compatible_operand(program, function.result, actual) { throw InvalidIr(Violation.Return, block.span) }
            let slice_result = program.types.slice_of(function.result).is_present()
            if program.types.mut_product_place(function.result).is_present() {
                if value < block.parameters.len() { throw InvalidIr(Violation.Return, block.span) }
                var place = value
                loop {
                    if place < block.parameters.len() { throw InvalidIr(Violation.Return, block.span) }
                    match read block.instructions[place - block.parameters.len()].operation {
                        Operation.Parameter(index) => {
                            if function.result_source != present(index) { throw InvalidIr(Violation.Return, block.span) }
                            break
                        },
                        Operation.ConstructStorage(id, _) => {
                            let present(result) = constructed else { throw InvalidIr(Violation.Return, block.span) }
                            if !id.is(result) { throw InvalidIr(Violation.Return, block.span) }
                            break
                        },
                        Operation.ProjectStorage(_, _, base) | Operation.BorrowOptionalField(_, _, base) | Operation.BlackBox(_, base) => {
                            place = base
                        },
                        Operation.FinishResult | Operation.Call(_, _) | Operation.Ext(_) | Operation.Construct(_, _) | Operation.MoveOwned(_) => { break },
                        _ => { throw InvalidIr(Violation.Return, block.span) }
                    }
                }
            } else if (program.types.is_receiver_borrow(function.result) ||
                program.types.scalar_place(function.result).is_present() || slice_result) &&
                cell_result_source(program, function).is_none() {
                let source = function.result_source
                let byte_receiver = if program.types.read_byte_product_of(function.result).is_present() { source.is_none() } else { slice_result || program.types.is_text_data(function.result) }
                var place = value
                loop {
                    if place < block.parameters.len() { break }
                    match read block.instructions[place - block.parameters.len()].operation {
                        Operation.Parameter(index) => {
                            if index != source.or(0usize) { throw InvalidIr(Violation.Return, block.span) }
                            break
                        },
                        Operation.BorrowOwned(root, _) => {
                            if root >= function.owned.len() { throw InvalidIr(Violation.Return, block.span) }
                            let root_ty = function.owned[root].value_type
                            let has_region = if let present(id) = program.types.product_of(root_ty) {
                                product_holds_region_borrow(program, id)
                            } else {
                                program.types.region_product_of(root_ty).is_present() || program.types.is_byte_view_data(root_ty) ||
                                    program.types.is_text_data(root_ty) || program.types.slice_of(root_ty).is_present() ||
                                    program.types.is_receiver_borrow(root_ty)
                            }
                            if function.owned[root].parameter != present(source.or(0usize)) && !has_region {
                                throw InvalidIr(Violation.Return, block.span)
                            }
                            break
                        },
                        Operation.StaticView(_, _) | Operation.StaticArrayView(_) | Operation.StaticAddress(_) => { break },
                        Operation.BlackBox(_, base) => { place = base },
                        Operation.ProjectStorage(_, _, base) | Operation.IndexArray(_, base, _, _) => {
                            place = base
                        },
                        Operation.RawToByteSlice(base) => {
                            if function.unsafe_call && slice_result && source.is_present() {
                                if program.types.product_of(values[base]).is_present() { break }
                                if base >= block.parameters.len() && program.types.byte_slice_pointer_of(values[base]).is_present() {
                                    match read block.instructions[base - block.parameters.len()].operation {
                                        Operation.Ext(raw) => { if raw.kind == 8u8 && raw.flags == 1u8 { break } },
                                        _ => {}
                                    }
                                }
                            }
                            if source.is_none() && !byte_receiver { throw InvalidIr(Violation.Return, block.span) }
                            place = base
                        },
                        Operation.ByteReborrow(_, base) | Operation.ByteTransmute(_, base) | Operation.ByteFromRef(base) | Operation.TextBytes(base) | Operation.ByteSliceToRaw(_, base) => {
                            if function.result_source.is_none() && !byte_receiver { throw InvalidIr(Violation.Return, block.span) }
                            place = base
                        },
                        Operation.SliceRange(base, _, _, _, _) | Operation.SliceIndex(base, _, _, _, _) | Operation.ByteSliceReborrow(_, base, _, _) | Operation.BorrowOptionalField(_, _, base) | Operation.ByteArrayView(_, _, base, _, _) => {
                            if !byte_receiver && source.is_none() { throw InvalidIr(Violation.Return, block.span) }
                            place = base
                        },
                        Operation.Call(target, arguments) => {
                            let present(callee) = lookup(program, target) else { throw InvalidIr(Violation.Return, block.span) }
                            let index = if let present(index) = callee.result_source { index }
                                else if program.types.is_receiver_borrow(callee.result) || program.types.slice_of(callee.result).is_present() || program.types.is_text_data(callee.result) || program.types.stored_type(callee.result).is_present() || program.types.byte_slice_pointer_of(callee.result).is_present() || program.types.mutable_bytes_of(callee.result).is_present() { 0usize }
                                else { throw InvalidIr(Violation.Return, block.span) }
                            if arguments.is_empty() { break }
                            if index >= arguments.len() { throw InvalidIr(Violation.Return, block.span) }
                            place = arguments[index]
                        },
                        Operation.Construct(_, args) => {
                            if args.is_empty() { throw InvalidIr(Violation.Return, block.span) }
                            place = args[0usize]
                        },
                        Operation.ProjectByteTail(_, base) => {
                            place = base
                        },
                        Operation.Project(_, member, base) => {
                            if base >= block.parameters.len() {
                                match read block.instructions[base - block.parameters.len()].operation {
                                    Operation.Construct(_, args) => {
                                        if member < args.len() { place = args[member] } else { place = base }
                                    },
                                    _ => { place = base }
                                }
                            } else {
                                place = base
                            }
                        },
                        Operation.LoadField(_, _, base) => {
                            place = base
                        },
                        Operation.LoadStorage(base) => {
                            if program.types.stored_type(values[base]).is_none() { throw InvalidIr(Violation.Return, block.span) }
                            place = base
                        },
                        Operation.Ext(ext) => {
                            if ext.kind != 8u8 && ext.kind != 3u8 && ext.kind != 4u8 && ext.kind != 20u8 && ext.kind != 21u8 && ext.kind != 25u8 { throw InvalidIr(Violation.Return, block.span) }
                            break
                        },
                        _ => { throw InvalidIr(Violation.Return, block.span) }
                    }
                }
            }
        },
        Terminator.Raise(value) => {
            let present(error) = function.error else { throw InvalidIr(Violation.Effect, block.span) }
            if value >= values.len() || !compatible_operand(program, error, values[value]) { throw InvalidIr(Violation.Effect, block.span) }
        },
        Terminator.Abort => {},
        Terminator.Panic(message) => {
            if message >= values.len() || !program.types.is_text_data(values[message]) { throw InvalidIr(Violation.Operand, block.span) }
        },
        Terminator.CallNever(target, arguments, variadic, span) => {
            let (result, error) = try verify_call(program, block, values, mut live, target, arguments, span, variadic: variadic)
            if error.is_present() || !result.is_scalar(Scalar.Never) { throw InvalidIr(Violation.CallTarget, span) }
        },
        Terminator.Invoke(target, arguments, succeeded, failed, span) => {
            let (result, effect) = match target {
                InvokeTarget.Direct(id) | InvokeTarget.DirectOwned(id, _, _) =>
                    try verify_call(program, block, values, mut live, id, arguments, span),
                InvokeTarget.Indirect(operand, contract) => {
                    let (result, error) = try verify_indirect(program, values, operand, contract, arguments, span)
                    (result, if let present(error) = error { present(program.types.copy_value_type(error)) } else { none })
                },
                InvokeTarget.Erased(subject, method) =>
                    try verify_erased_call(program, values, subject, method, arguments, span)
            }
            let present(error) = effect else { throw InvalidIr(Violation.Effect, span) }
            let present(outer) = function.error else { throw InvalidIr(Violation.Effect, span) }
            if !error.is(outer) || result.is_scalar(Scalar.Never) == succeeded.is_present() {
                throw InvalidIr(Violation.Effect, span)
            }
            let (success_root, failure_root) = if let InvokeTarget.DirectOwned(_, ok, err) = target {
                (ok, err)
            } else { (none, none) }
            let ok = try result_edge_payload(program, function, success_root, result, span)
            let err = try result_edge_payload(program, function, failure_root, error, span)
            if let present(edge) = succeeded.as_view() {
                if edge.block == failed.block { throw InvalidIr(Violation.BranchTarget, span) }
                try verify_edge(program, function, values, live, edge, span, ok)
            }
            try verify_edge(program, function, values, live, failed, span, err)
        },
        Terminator.SwitchOutcome(outcome, value, succeeded, failed) => {
            let present(ty) = program.types.find_outcome_data(outcome) else { throw InvalidIr(Violation.Operand, block.span) }
            if is_owned(program, ty) { throw InvalidIr(Violation.Ownership, block.span) }
            if value >= values.len() || !values[value].is(ty) {
                throw InvalidIr(Violation.Operand, block.span)
            }
            if succeeded.block == failed.block { throw InvalidIr(Violation.BranchTarget, block.span) }
            try verify_edge(program, function, values, live, succeeded, block.span, present(program.types.effect_value_type(outcome.ok)))
            try verify_edge(program, function, values, live, failed, block.span, present(program.types.effect_value_type(outcome.err)))
        },
        Terminator.SwitchOwnedOutcome(outcome, source, success_root, failure_root, succeeded, failed) => {
            try verify_outcome(program, outcome, block.span)
            let present(ty) = program.types.find_outcome_data(outcome) else { throw InvalidIr(Violation.Ownership, block.span) }
            if !(try owned_root(function, source, block.span)).is(ty) {
                throw InvalidIr(Violation.Ownership, block.span)
            }
            if succeeded.block == failed.block { throw InvalidIr(Violation.BranchTarget, block.span) }
            let ok = try result_edge_payload(program, function, success_root, program.types.effect_value_type(outcome.ok), block.span)
            let err = try result_edge_payload(program, function, failure_root, program.types.effect_value_type(outcome.err), block.span)
            try verify_edge(program, function, values, live, succeeded, block.span, ok)
            try verify_edge(program, function, values, live, failed, block.span, err)
        },
        Terminator.SwitchOptional(payload, value, yes, no) => {
            try verify_payload(program, payload, block.span, true)
            let present(ty) = program.types.find_optional_data(payload) else { throw InvalidIr(Violation.Operand, block.span) }
            if value >= values.len() || !compatible_operand(program, ty, values[value]) {
                throw InvalidIr(Violation.Operand, block.span)
            }
            if yes.block == no.block { throw InvalidIr(Violation.BranchTarget, block.span) }
            try verify_edge(program, function, values, live, yes, block.span, present(program.types.copy_value_type(payload)))
            try verify_edge(program, function, values, live, no, block.span)
        },
        Terminator.SwitchOwnedOptional(payload, source, destination, yes, no) => {
            try verify_payload(program, payload, block.span, true)
            let present(ty) = program.types.find_optional_data(payload) else { throw InvalidIr(Violation.Ownership, block.span) }
            if !(try owned_root(function, source, block.span)).is(ty) ||
                !compatible_operand(program, program.types.copy_value_type(payload), try owned_root(function, destination, block.span)) {
                throw InvalidIr(Violation.Ownership, block.span)
            }
            if yes.block == no.block { throw InvalidIr(Violation.BranchTarget, block.span) }
            try verify_edge(program, function, values, live, yes, block.span)
            try verify_edge(program, function, values, live, no, block.span)
        },
        Terminator.BranchVariant(id, variant, value, yes, no) => {
            let present(item) = enumeration(program, id) else { throw InvalidIr(Violation.Enumeration, block.span) }
            let enum_ty = program.types.enumeration_data(id)
            if is_owned(program, enum_ty) { throw InvalidIr(Violation.Ownership, block.span) }
            if variant >= item.variants.len() || value >= values.len() || !compatible_operand(program, enum_ty, values[value]) {
                throw InvalidIr(Violation.Operand, block.span)
            }
            if yes.block == no.block { throw InvalidIr(Violation.BranchTarget, block.span) }
            try verify_edge_fields(program, function, values, live, yes, block.span, item.variants[variant].types.as_slice(), exact_fields: true)
            try verify_edge(program, function, values, live, no, block.span)
        },
        Terminator.BranchOwnedVariant(id, variant, source, fields, yes, no) => {
            let present(item) = enumeration(program, id) else { throw InvalidIr(Violation.Enumeration, block.span) }
            let enum_ty = program.types.enumeration_data(id)
            if !is_owned(program, enum_ty) { throw InvalidIr(Violation.Ownership, block.span) }
            if variant >= item.variants.len() || fields.len() != item.variants[variant].types.len() {
                throw InvalidIr(Violation.Operand, block.span)
            }
            if !(try owned_root(function, source, block.span)).is(enum_ty) {
                throw InvalidIr(Violation.Ownership, block.span)
            }
            if yes.block == no.block { throw InvalidIr(Violation.BranchTarget, block.span) }
            var used = Set<usize>()
            let _ = used.insert(source)
            var copy_fields = List<DataType>()
            for index in 0usize..fields.len() {
                let field = item.variants[variant].types[index]
                if is_owned(program, field) {
                    let present(destination) = fields[index] else { throw InvalidIr(Violation.Ownership, block.span) }
                    let seen = destination
                    if !used.insert(seen) { throw InvalidIr(Violation.Ownership, block.span) }
                    if !(try owned_root(function, destination, block.span)).is(field) {
                        throw InvalidIr(Violation.Ownership, block.span)
                    }
                } else {
                    if fields[index].is_present() { throw InvalidIr(Violation.Ownership, block.span) }
                    copy_fields.push(field)
                }
            }
            try verify_edge_fields(program, function, values, live, yes, block.span, copy_fields.as_slice())
            try verify_edge(program, function, values, live, no, block.span)
        },
        Terminator.BranchReadVariant(id, variant, value, yes, no) => {
            let present(item) = enumeration(program, id) else { throw InvalidIr(Violation.Enumeration, block.span) }
            if variant >= item.variants.len() || value >= values.len() || !compatible_operand(program, program.types.place(Pointee.Enumeration(id), PointerAccess.Read), values[value]) {
                throw InvalidIr(Violation.Operand, block.span)
            }
            if yes.block == no.block { throw InvalidIr(Violation.BranchTarget, block.span) }
            var fields = List<DataType>()
            let mutable = if let present((owner, access)) = program.types.enumeration_place(values[value]),
                let PointerAccess.Mut = access { owner.is(id) } else { false }
            for index in 0usize..item.variants[variant].types.len() {
                let field = item.variants[variant].types[index]
                let parameter = if mutable && yes.block < function.blocks.len() && index < function.blocks[yes.block].parameters.len() {
                    present(function.blocks[yes.block].parameters[index])
                } else { none }
                if mutable, let present(place) = program.types.as_place(field), let present(actual) = parameter, actual.is(place) { fields.push(place) }
                else { fields.push(read_variant_field(program, field)) }
            }
            try verify_edge_fields(program, function, values, live, yes, block.span, fields.as_slice(), true)
            try verify_edge(program, function, values, live, no, block.span)
        },
        Terminator.BranchOptionalCell(payload, pointer, yes, no) => {
            if pointer >= values.len() || !values[pointer].is(program.types.optional_cell(payload, PointerAccess.Mut)) {
                throw InvalidIr(Violation.Operand, block.span)
            }
            if yes.block == no.block { throw InvalidIr(Violation.BranchTarget, block.span) }
            let cell_ty = if yes.block < function.blocks.len() && !function.blocks[yes.block].parameters.is_empty() &&
                function.blocks[yes.block].parameters[0usize].is(program.types.place(Pointee.Product(payload), PointerAccess.Mut)) {
                program.types.place(Pointee.Product(payload), PointerAccess.Mut)
            } else { program.types.place(Pointee.Product(payload), PointerAccess.Read) }
            try verify_edge_fields(program, function, values, live, yes, block.span, [cell_ty], true, true)
            try verify_edge(program, function, values, live, no, block.span)
        },
        Terminator.Jump(edge) => { try verify_edge(program, function, values, live, edge, block.span) },
        Terminator.Branch(value, yes, no) => {
            if value >= values.len() || !values[value].is(DataType.from_scalar(Scalar.Bool)) {
                throw InvalidIr(Violation.BranchCondition, block.span)
            }
            if yes.block == no.block { throw InvalidIr(Violation.BranchTarget, block.span) }
            try verify_edge(program, function, values, live, yes, block.span)
            try verify_edge(program, function, values, live, no, block.span)
        }
    }
}
