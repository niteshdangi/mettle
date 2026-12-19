import alloc.hash_map.{ Map, Set }
import alloc.string.{ String, new }
import alloc.vec.List
import core.fmt.Message
import nylon_foundation.Span
import nylon_ir.{ ArrayArgument, Assembly, Arithmetic, Bitwise, Block, Comparison, ExtOp, Function, FunctionId, Operation, Program,
    Shift, Terminator, VerifiedProgram, enumeration, nominal_product }
import nylon_types.{ AssemblyOperand, AssemblyPiece, AssemblyRegister, DataType, EnumId, InlineHint, Pointee, PointerAccess, ProductId, Scalar, ScalarArray, SliceBacking, SliceElement, TypeIdentity }

module link
module cleanup
module calls
module instructions
module terminators
module edges
module sanitizer

import instructions.{ append_instructions }
import terminators.append_terminator
import edges.{ append_phis, plan_blocks }
import calls.{ append_c_declaration, append_c_parameter, append_c_result, append_c_symbol, append_definition, append_product_array_type, c_indirect_aggregate, c_indirect_parameters }

import cleanup.{ append_cell_replace, append_drop_address, append_enum_drop, append_optional_drop, append_outcome_drop_helper, append_owned_wrapper, append_product_drop, append_root_addresses, append_root_drop, append_store_drop, collect_store_drops }
pub import link.{ LinkError, OptLevel, compile_object, compile_shared_library, compile_static_library, link_executable, link_executable_with_libraries, target_triple }
pub import nylon_types.target.{ Target, hosted_target, target_named }
pub import sanitizer.sanitizer_spans

pub copy enum OverflowChecks { On, Off }

pub copy enum EmitError {
    MissingCallerSite(Span),
    CheckedOverflow(Arithmetic, Span),
    UnsupportedArithmetic(Arithmetic, Span),
    InvalidIr(Span),
    InvalidIrNoSource
}

pub fn emit_error_span(error: EmitError): Span {
    emit_error_location(error).or(Span.no_source())
}

pub fn emit_error_location(error: EmitError): Span? {
    match error {
        EmitError.MissingCallerSite(at) | EmitError.InvalidIr(at) => if at.has_source() { present(at) } else { none },
        EmitError.CheckedOverflow(_, at) | EmitError.UnsupportedArithmetic(_, at) => if at.has_source() { present(at) } else { none },
        EmitError.InvalidIrNoSource => none
    }
}

pub fn emit_error_message(error: EmitError): read Text from static {
    match error {
        EmitError.MissingCallerSite(_) => "cannot resolve caller location in the original source",
        EmitError.CheckedOverflow(_, _) => "checked arithmetic overflow in verified IR",
        EmitError.UnsupportedArithmetic(_, _) => "unsupported arithmetic in verified IR",
        EmitError.InvalidIr(_) | EmitError.InvalidIrNoSource => "cannot emit invalid verified IR as hosted LLVM IR"
    }
}

fn invalid_ir(at: Span): EmitError {
    if at.has_source() { EmitError.InvalidIr(at) } else { EmitError.InvalidIrNoSource }
}

pub copy type CallerSite { pub span: Span; pub line: usize; pub column: usize }

type CallerArguments<region r> {
    sites: read [CallerSite] from r
    next: usize
}

extend<region r> CallerArguments<region r> {
    mut fn append(mut out: String, span: Span, forward: bool): Unit throws EmitError {
        if forward { out.push_str("%caller"); return }
        let index = self.next
        if index >= self.sites.len() { throw EmitError.MissingCallerSite(span) }
        let expected = self.sites[index].span
        if expected.source != span.source || expected.begin != span.begin {
            throw EmitError.MissingCallerSite(span)
        }
        self.next += 1usize
        append_format(mut out, f"@nylon.caller.site.{index}")
    }
}

fn lookup_function(read program: Program, id: FunctionId): (read Function from program)? {
    if id.module_index >= program.modules.len() { return none }
    let functions = read program.modules[id.module_index].functions
    if id.index >= functions.len() { return none }
    present(read functions[id.index])
}

// These no-throw lookups use Unit for impossible/invalid slots. The emission boundary below
// rejects malformed IR at its instruction span before any helper is allowed to emit output.
fn product_field_type(read program: Program, id: ProductId, member: usize): DataType {
    if let present(item) = nylon_ir.nominal_product(program, id), member < item.fields.len() {
        item.fields[member]
    } else {
        DataType.from_scalar(Scalar.Unit)
    }
}

fn require_product_field_type(read program: Program, id: ProductId, member: usize, span: Span): DataType throws EmitError {
    let present(item) = nylon_ir.nominal_product(program, id) else { throw invalid_ir(span) }
    if member >= item.fields.len() { throw invalid_ir(span) }
    item.fields[member]
}

fn validate_data_type(read program: Program, ty: DataType, span: Span): Unit throws EmitError {
    if let present((id, _)) = program.types.product_place(ty) {
        if nylon_ir.nominal_product(program, id).is_none() { throw invalid_ir(span) }
    } else if let present(id) = program.types.product_of(ty) {
        if nylon_ir.nominal_product(program, id).is_none() { throw invalid_ir(span) }
    } else if let present((id, _)) = program.types.region_product_of(ty) {
        if nylon_ir.nominal_product(program, id).is_none() { throw invalid_ir(span) }
    } else if let present(id) = program.types.enumeration_of(ty) {
        let present(item) = enumeration(program, id) else { throw invalid_ir(span) }
        if item.variants.is_empty() && item.representation.tag().is_none() { throw invalid_ir(span) }
    } else if let present((id, _)) = program.types.enumeration_place(ty) {
        if enumeration(program, id).is_none() { throw invalid_ir(span) }
    } else if let present(payload) = program.types.optional_payload_of(ty) {
        if program.types.find_optional_data(payload).is_none() { throw invalid_ir(span) }
        try validate_payload(program, payload, span)
    } else if let present(outcome) = program.types.outcome_of(ty) {
        if program.types.find_outcome_data(outcome).is_none() { throw invalid_ir(span) }
        try validate_effect(program, outcome.ok, span)
        try validate_effect(program, outcome.err, span)
    } else if let DataType.Store(id) = ty {
        var seen = Set<u32>()
        try validate_store_type(program, id, span, mut seen)
    }
}

fn validate_payload(read program: Program, payload: nylon_types.CopyPayload, span: Span): Unit throws EmitError {
    match payload {
        nylon_types.CopyPayload.Product(id) | nylon_types.CopyPayload.ReadProduct(id) => {
            if nylon_ir.nominal_product(program, id).is_none() { throw invalid_ir(span) }
        },
        nylon_types.CopyPayload.Enumeration(id) | nylon_types.CopyPayload.ReadEnumeration(id) => {
            if enumeration(program, id).is_none() { throw invalid_ir(span) }
        },
        nylon_types.CopyPayload.Store(id) => try validate_data_type(program, DataType.Store(id), span),
        _ => {}
    }
}

fn validate_effect(read program: Program, payload: nylon_types.EffectPayload, span: Span): Unit throws EmitError {
    if let nylon_types.EffectPayload.Value(value) = payload { try validate_payload(program, value, span) }
    else if let nylon_types.EffectPayload.Optional(value) = payload {
        let _ = try require_optional(program, value, span)
        try validate_payload(program, value, span)
    }
}

fn validate_store_type(read program: Program, id: nylon_types.TypeId, span: Span, mut seen: Set<u32>): Unit throws EmitError {
    let key = id.index
    let cur = unwrap_store_wrapper(program, id)
    if !seen.insert(key) { return }
    if !program.types.contains(cur) || nylon_types.store.layout.object_layout(program.types, cur).is_none() {
        throw invalid_ir(span)
    }
    if program.types.is_view(cur) || program.types.is_pointer(cur) {
        if let nylon_types.store.records.PointerMetadata.Dependent = program.types.pointer_metadata(program.types.view(cur).payload) {
            throw invalid_ir(span)
        }
    }
    if program.types.is_product(cur) {
        let record = program.types.product(cur)
        if let present(vec) = record.vector { try validate_store_type(program, vec.element, span, mut seen) }
        if let nylon_types.store.records.AggregateKind.Array = record.kind {
            if !record.components.is_empty(), program.types.array_length(cur).is_present() {
                try validate_store_type(program, record.components[0usize], span, mut seen)
            }
        } else if let nylon_types.store.records.AggregateKind.Optional = record.kind {
            if let present(payload) = program.types.optional_payload(cur) { try validate_store_type(program, payload, span, mut seen) }
        } else if let nylon_types.store.records.AggregateKind.Outcome = record.kind {
            if let present((ok, err)) = program.types.outcome_parts(cur) {
                try validate_store_type(program, ok, span, mut seen)
                try validate_store_type(program, err, span, mut seen)
            }
        } else if let nylon_types.store.records.AggregateKind.Enumeration = record.kind {
            if !record.variants.is_empty() && nylon_types.store.layout.fieldless_enumeration(program.types, cur),
                let present(tag_layout) = nylon_types.store.layout.object_layout(program.types, record.layout.tag),
                let present(layout) = nylon_types.store.layout.object_layout(program.types, cur),
                tag_layout.size == layout.size && tag_layout.alignment == layout.alignment {
                try validate_store_type(program, record.layout.tag, span, mut seen)
            }
        } else {
            let standard = match record.layout.kind {
                nylon_types.store.records.LayoutKind.Native | nylon_types.store.records.LayoutKind.C => true,
                _ => false
            }
            if standard && !record.layout.union_type && record.layout.packing == 0u64 &&
                record.layout.alignment == 0u64, let present(layout) = nylon_types.store.layout.object_layout(program.types, cur),
                !layout.unaligned && layout.alignment <= 16u64 {
                for field in record.fields.as_slice() { try validate_store_type(program, field.ty, span, mut seen) }
            }
        }
    }
}

// Slot lookups stay no-throw; reject invalid aliases and assembly sources at the emission boundary.
fn validate_slot_alias(slot: usize, current: usize, span: Span): Unit throws EmitError {
    if slot >= current { throw invalid_ir(span) }
}

fn validate_assembly_source(read block: Block, current: usize, source: usize, output: usize, span: Span): Unit throws EmitError {
    let count = block.parameters.len()
    if source < count { throw invalid_ir(span) }
    try validate_slot_alias(source, current, span)
    match read block.instructions[source - count].operation {
        Operation.InlineAssembly(assembly) => { if output >= assembly.outputs.len() { throw invalid_ir(span) } },
        _ => { throw invalid_ir(span) }
    }
}

fn validate_storage_slot(read program: Program, read function: Function, read block: Block, slot: usize, span: Span): Unit throws EmitError {
    let count = block.parameters.len()
    if slot < count {
        if store_pointee_type(program, block.parameters[slot]).is_none() { throw invalid_ir(span) }
        return
    }
    let instruction = slot - count
    if instruction >= block.instructions.len() { throw invalid_ir(span) }
    match read block.instructions[instruction].operation {
        Operation.LocalStorage(ty, _) => try validate_data_type(program, ty, span),
        Operation.ConstructStorage(id, _) => { if nylon_ir.nominal_product(program, id).is_none() { throw invalid_ir(span) } },
        Operation.BorrowOwned(root, _) => { if root >= function.owned.len() { throw invalid_ir(span) } },
        Operation.BorrowOptionalField(id, member, _) => {
            let field = try require_product_field_type(program, id, member, span)
            if program.types.optional_payload_of(field).is_none() { throw invalid_ir(span) }
        },
        Operation.ReadResultField(id, member) | Operation.ProjectStorage(id, member, _) => {
            let _ = try require_product_field_type(program, id, member, span)
        },
        Operation.Parameter(parameter) => {
            if parameter >= function.parameters.len() || store_pointee_type(program, function.parameters[parameter]).is_none() { throw invalid_ir(span) }
        },
        Operation.BlackBox(ty, _) => {
            if store_pointee_type(program, ty).is_none() { throw invalid_ir(span) }
        },
        Operation.Call(target, _) | Operation.CallWithArrays(target, _, _) => {
            let present(callee) = lookup_function(program, target) else { throw invalid_ir(span) }
            if store_pointee_type(program, callee.result).is_none() { throw invalid_ir(span) }
        },
        Operation.StaticAddress(id) => {
            if id.index >= program.statics.len() { throw invalid_ir(span) }
            match program.statics[id.index].initializer {
                nylon_types.StaticInitializer.EmptyOptionalCell(payload) => { let _ = try require_optional(program, nylon_types.CopyPayload.Product(payload), span) },
                nylon_types.StaticInitializer.AtomicNull(_) | nylon_types.StaticInitializer.AtomicAddress(_, _) | nylon_types.StaticInitializer.AtomicRelocation(_, _) => { throw invalid_ir(span) },
                _ => {}
            }
        },
        Operation.ProjectOptionalField(payload, _, _, _) => { let _ = try require_optional(program, nylon_types.CopyPayload.Product(payload), span) },
        Operation.IndexArray(_, _, _, _) | Operation.SliceIndex(_, _, _, _, true) => {},
        Operation.Ext(ext) => {
            let _ = ext.decode_type()
        },
        _ => {
            if store_pointee_type(program, slot_data_type(program, function, block, slot)).is_none() { throw invalid_ir(span) }
        }
    }
}

fn validate_static_value(read program: Program, ty: DataType, read values: List<(Scalar, u128)>, mut index: usize, span: Span): Unit throws EmitError {
    if let present(sc) = ty.scalar() {
        if index >= values.len() || !values[index].0.is(sc) { throw invalid_ir(span) }
        if sc.is(Scalar.Unit) && values[index].1 != 0u128 { throw invalid_ir(span) }
        if sc.is(Scalar.Bool) && values[index].1 > 1u128 { throw invalid_ir(span) }
        index += 1usize
        return
    }
    if let present(id) = program.types.product_of(ty) {
        let present(item) = nylon_ir.nominal_product(program, id) else { throw invalid_ir(span) }
        for field in item.fields.as_slice() { try validate_static_value(program, field, values, mut index, span) }
        return
    }
    if let present(array) = program.types.array_of(ty) {
        for _ in 0usize..array.count { try validate_static_value(program, DataType.from_scalar(array.element), values, mut index, span) }
        return
    }
    throw invalid_ir(span)
}

fn validate_emit_inputs(read program: Program): Unit throws EmitError {
    for module_ir in program.modules.as_slice() {
        for product in module_ir.products.as_slice() {
            let present(item) = product.as_view() else { continue }
            for field in item.fields.as_slice() { try validate_data_type(program, field, item.span) }
        }
        for enumeration in module_ir.enumerations.as_slice() {
            let present(item) = enumeration.as_view() else { continue }
            if item.variants.is_empty() && item.representation.tag().is_none() { throw invalid_ir(item.span) }
            for variant in item.variants.as_slice() {
                for field in variant.types.as_slice() { try validate_data_type(program, field, item.span) }
            }
        }
    }
    for item in program.statics.as_slice() {
        if let nylon_types.StaticInitializer.EmptyOptionalCell(id) = item.initializer {
            if nylon_ir.nominal_product(program, id).is_none() ||
                program.types.find_optional_data(nylon_types.CopyPayload.Product(id)).is_none() { throw invalid_ir(item.span) }
        } else if let nylon_types.StaticInitializer.Aggregate(ty) = item.initializer {
            var index = 0usize
            try validate_static_value(program, ty, item.values, mut index, item.span)
            if index != item.values.len() { throw invalid_ir(item.span) }
        }
    }
    for module_ir in program.modules.as_slice() {
        for function in module_ir.functions.as_slice() {
            try validate_data_type(program, function.result, function.span)
            if let present(error) = function.error { try validate_data_type(program, error, function.span) }
            for parameter in function.parameters.as_slice() { try validate_data_type(program, parameter, function.span) }
            for root in function.owned.as_slice() { try validate_data_type(program, root.value_type, function.span) }
            let reachable = reachable_blocks(function)
            for block_id in 0usize..function.blocks.len() {
                if !reachable[block_id] { continue }
                let block = read function.blocks[block_id]
                for offset in 0usize..block.instructions.len() {
                    let instruction = read block.instructions[offset]
                    let slot = block.parameters.len() + offset
                    match read instruction.operation {
                        Operation.ProjectOptionalCell(operand) | Operation.ProjectByteTail(_, operand) | Operation.ByteFromRef(operand) | Operation.ByteTransmute(_, operand) | Operation.ByteReborrow(_, operand) | Operation.TextBytes(operand) | Operation.ByteSliceReborrow(_, operand, _, _) | Operation.ByteSliceToRaw(_, operand) | Operation.RawToByteSlice(operand) | Operation.PointerAdd(_, operand, _) => try validate_slot_alias(operand, slot, instruction.span),
                        Operation.Ext(ext) => {
                            if ext.kind == 3u8 || ext.kind == 4u8 { try validate_slot_alias(ext.a, slot, instruction.span) }
                        },
                        _ => {}
                    }
                    match read instruction.operation {
                        Operation.AssemblyOutput(source, output) => try validate_assembly_source(block, slot, source, output, instruction.span),
                        Operation.Parameter(parameter) => {
                            if parameter >= function.parameters.len() { throw invalid_ir(instruction.span) }
                        },
                        Operation.LocalStorage(ty, _) => {
                            try validate_data_type(program, ty, instruction.span)
                            if program.types.as_place(ty).is_none() { throw invalid_ir(instruction.span) }
                        },
                        Operation.StaticAddress(id) => {
                            if id.index >= program.statics.len() { throw invalid_ir(instruction.span) }
                        },
                        Operation.StaticArrayIndex(id, _, _) | Operation.StaticArrayView(id) => {
                            if id >= program.static_arrays.len() { throw invalid_ir(instruction.span) }
                        },
                        Operation.MoveOwned(root) | Operation.BorrowOwned(root, _) | Operation.DropOwned(root) | Operation.OwnedOptionalPresent(root) => {
                            if root >= function.owned.len() { throw invalid_ir(instruction.span) }
                        },
                        Operation.InitOwned(root, _) => {
                            if root >= function.owned.len() { throw invalid_ir(instruction.span) }
                        },
                        Operation.SplitOwned(_, root, _) | Operation.ReplaceOptionalCell(_, _, root) => {
                            if root >= function.owned.len() { throw invalid_ir(instruction.span) }
                        },
                        Operation.AtomicLoad(address, _) | Operation.AtomicCompareExchange(address, _, _, _, _) => {
                            if address >= slot { throw invalid_ir(instruction.span) }
                            let ty = slot_data_type(program, function, block, address)
                            if program.types.scalar_place(ty).is_none() && program.types.read_atomic_of(ty).is_none() { throw invalid_ir(instruction.span) }
                        },
                        Operation.LoadStorage(place) | Operation.StoreStorage(place, _) => try validate_storage_slot(program, function, block, place, instruction.span),
                        Operation.Call(target, _) | Operation.CallVariadic(target, _, _) | Operation.RawWitnessCall(target, _, _) | Operation.CallWithArrays(target, _, _) | Operation.CaptureCall(target, _) | Operation.FunctionAddress(target, _) => {
                            let present(callee) = lookup_function(program, target) else { throw invalid_ir(instruction.span) }
                            if let Operation.CaptureCall(_, _) = instruction.operation {
                                let present(error) = callee.error else { throw invalid_ir(instruction.span) }
                                if program.types.effect_payload(error).is_none() { throw invalid_ir(instruction.span) }
                            }
                        },
                        Operation.IndirectCall(_, contract, _, _) => {
                            if contract >= program.callables.len() { throw invalid_ir(instruction.span) }
                        },
                        Operation.ConstructArray(array, _) | Operation.RepeatArray(array, _) => {
                            let _ = try require_array(program, array, instruction.span)
                        },
                        Operation.IntegerBigEndianBytes(scalar, _) => {
                            if scalar.integer_width() == 0u32 { throw invalid_ir(instruction.span) }
                            let _ = try require_array(program, ScalarArray(Scalar.U8, (scalar.integer_width() / 8u32) as usize), instruction.span)
                        },
                        Operation.ConstructOptional(payload, _) => {
                            let _ = try require_optional(program, payload, instruction.span)
                            try validate_payload(program, payload, instruction.span)
                        },
                        Operation.ConstructOutcome(outcome, _, _) => {
                            let _ = try require_outcome(program, outcome, instruction.span)
                            try validate_effect(program, outcome.ok, instruction.span)
                            try validate_effect(program, outcome.err, instruction.span)
                        },
                        Operation.EraseView(table, _) => {
                            if table.shape >= program.erased.len() { throw invalid_ir(instruction.span) }
                        },
                        Operation.ProjectStorage(id, member, _) | Operation.LoadField(id, member, _) => {
                            let _ = try require_product_field_type(program, id, member, instruction.span)
                        },
                        Operation.Project(id, member, _) | Operation.ReadResultField(id, member) => {
                            let _ = try require_product_field_type(program, id, member, instruction.span)
                        },
                        Operation.InitializeResultField(id, member, _) => {
                            let _ = try require_product_field_type(program, id, member, instruction.span)
                        },
                        Operation.BorrowOptionalField(id, member, _) => {
                            let field = try require_product_field_type(program, id, member, instruction.span)
                            let present(nylon_types.CopyPayload.Product(_)) = program.types.optional_payload_of(field) else {
                                throw invalid_ir(instruction.span)
                            }
                        },
                        Operation.Construct(id, _) | Operation.ConstructStorage(id, _) | Operation.CallerLocation(id) | Operation.ByteParts(id, _) | Operation.ProjectByteTail(id, _) | Operation.ByteTransmute(id, _) | Operation.ByteReborrow(id, _) => {
                            if nylon_ir.nominal_product(program, id).is_none() { throw invalid_ir(instruction.span) }
                        },
                        Operation.StoreOptionalField(id, member, _, _) | Operation.DropOptionalField(id, member, _) => {
                            let _ = try require_product_field_type(program, id, member, instruction.span)
                        },
                        Operation.ProjectOptionalField(payload, id, member, _) => {
                            if nylon_ir.nominal_product(program, id).is_none() || nylon_ir.nominal_product(program, payload).is_none() ||
                                program.types.find_optional_data(nylon_types.CopyPayload.Product(payload)).is_none() { throw invalid_ir(instruction.span) }
                            let _ = try require_product_field_type(program, id, member, instruction.span)
                        },
                        Operation.EnumVariant(id, _) | Operation.EnumTest(id, _, _) => {
                            if enumeration(program, id).is_none() { throw invalid_ir(instruction.span) }
                        },
                        Operation.ConstructVariant(id, ordinal, _) => {
                            let present(item) = enumeration(program, id) else { throw invalid_ir(instruction.span) }
                            if ordinal >= item.variants.len() { throw invalid_ir(instruction.span) }
                        },
                        Operation.ErasedCall(subject, method, _) | Operation.ErasedUpcast(subject, method) => {
                            let subject_ty = slot_data_type(program, function, block, subject)
                            let present(shape) = program.types.erased_of(subject_ty) else { throw invalid_ir(instruction.span) }
                            if shape >= program.erased.len() { throw invalid_ir(instruction.span) }
                            if let Operation.ErasedCall(_, _, _) = instruction.operation {
                                if method >= program.erased[shape].methods.len() { throw invalid_ir(instruction.span) }
                            } else if method >= program.erased[shape].parents.len() { throw invalid_ir(instruction.span) }
                        },
                        Operation.BlackBox(ty, _) => try validate_data_type(program, ty, instruction.span),
                        Operation.Ext(ext) => {
                            try validate_data_type(program, ext.decode_type(), instruction.span)
                            if ext.kind == 18u8 || ext.kind == 27u8 || (ext.kind >= 28u8 && ext.kind <= 41u8) ||
                                (ext.kind >= 46u8 && ext.kind <= 49u8) || (ext.kind >= 57u8 && ext.kind <= 89u8) ||
                                ext.kind > 91u8 { throw invalid_ir(instruction.span) }
                        },
                        _ => {}
                    }
                }
                match read block.terminator {
                    Terminator.BranchVariant(id, ordinal, _, _, _) | Terminator.BranchOwnedVariant(id, ordinal, _, _, _, _) | Terminator.BranchReadVariant(id, ordinal, _, _, _) => {
                        let present(item) = enumeration(program, id) else { throw invalid_ir(block.span) }
                        if ordinal >= item.variants.len() { throw invalid_ir(block.span) }
                    },
                    _ => {}
                }
            }
        }
    }
}

fn array_byte_size(array: nylon_types.ScalarArray, span: Span): u64 throws EmitError {
    let present(layout) = array.hosted_layout() else { throw invalid_ir(span) }
    layout.size
}

fn require_array(read program: Program, array: nylon_types.ScalarArray, span: Span): DataType throws EmitError {
    let present(ty) = program.types.find_array_data(array) else { throw invalid_ir(span) }
    ty
}

fn require_optional(read program: Program, payload: nylon_types.CopyPayload, span: Span): DataType throws EmitError {
    let present(ty) = program.types.find_optional_data(payload) else { throw invalid_ir(span) }
    ty
}

fn require_outcome(read program: Program, outcome: nylon_types.OutcomeType, span: Span): DataType throws EmitError {
    let present(ty) = program.types.find_outcome_data(outcome) else { throw invalid_ir(span) }
    ty
}

fn reachable_blocks(read function: Function): List<bool> {
    var visited = List<bool>()
    visited.resize(function.blocks.len(), false)
    if function.blocks.is_empty() { return visited }
    var pending = alloc.vec.from_array([0usize])
    while let present(id) = pending.pop() {
        if id >= visited.len() || visited[id] { continue }
        visited[id] = true
        match read function.blocks[id].terminator {
            Terminator.Return(_) | Terminator.Raise(_) | Terminator.Abort | Terminator.Panic(_) | Terminator.CallNever(_, _, _, _) => {},
            Terminator.Jump(edge) => pending.push(edge.block),
            Terminator.Branch(_, yes, no) | Terminator.SwitchOutcome(_, _, yes, no) | Terminator.SwitchOwnedOutcome(_, _, _, _, yes, no) | Terminator.SwitchOptional(_, _, yes, no) | Terminator.SwitchOwnedOptional(_, _, _, yes, no) | Terminator.BranchVariant(_, _, _, yes, no) | Terminator.BranchOwnedVariant(_, _, _, _, yes, no) | Terminator.BranchReadVariant(_, _, _, yes, no) | Terminator.BranchOptionalCell(_, _, yes, no) => {
                pending.push(no.block)
                pending.push(yes.block)
            },
            Terminator.Invoke(_, _, succeeded, failed, _) => {
                pending.push(failed.block)
                if let present(edge) = succeeded.as_view() { pending.push(edge.block) }
            }
        }
    }
    visited
}

pub fn caller_spans(read verified: VerifiedProgram): List<Span> {
    let program = verified.program()
    var spans = List<Span>()
    for module_ir in program.modules.as_slice() {
        for function in module_ir.functions.as_slice() {
            if function.track_caller || function.blocks.is_empty() { continue }
            let reachable = reachable_blocks(function)
            for block_id in 0usize..function.blocks.len() {
                if !reachable[block_id] { continue }
                let block = read function.blocks[block_id]
                for instruction in block.instructions.as_slice() {
                    match read instruction.operation {
                        Operation.CallerLocation(_) => spans.push(instruction.span),
                        Operation.Call(target, _) | Operation.CaptureCall(target, _) | Operation.CallWithArrays(target, _, _) => {
                            if let present(callee) = lookup_function(program, target), callee.track_caller { spans.push(instruction.span) }
                        },
                        _ => {}
                    }
                }
                match read block.terminator {
                    Terminator.CallNever(target, _, _, span) | Terminator.Invoke(nylon_ir.InvokeTarget.Direct(target) | nylon_ir.InvokeTarget.DirectOwned(target, _, _), _, _, _, span) => {
                        if let present(callee) = lookup_function(program, target), callee.track_caller { spans.push(span) }
                    },
                    Terminator.Panic(_) => {
                        let panic_span = if !block.instructions.is_empty() { block.instructions[block.instructions.len() - 1usize].span } else { block.span }
                        spans.push(panic_span)
                    },
                    _ => {}
                }
            }
        }
    }
    if let present(entry) = program.entry, let present(function) = lookup_function(program, entry) {
        if function.track_caller { spans.push(function.span) }
    }
    spans
}

copy enum Value {
    Integer(u128), Boolean(bool), Parameter(usize), Address(FunctionId), OwnedRoot(usize), BlockParameter(usize, usize), Register(usize), Subscript(usize),
    SliceEnd(usize), FieldAddress(usize, usize), StaticAddress(usize), Unit, ZeroInitializer, NullPointer, Invoked(usize), Boxed(usize), SwitchDeref(usize),
    Coerced(usize, u8)
}

fn llvm_type(scalar: Scalar): read Text from static {
    match scalar {
        Scalar.I32 | Scalar.U32 | Scalar.Char => "i32",
        Scalar.I8 | Scalar.U8 => "i8",
        Scalar.I16 | Scalar.U16 => "i16",
        Scalar.I64 | Scalar.U64 => "i64",
        Scalar.Isize | Scalar.Usize => llvm_pointer_type(hosted_target().pointer_bits),
        Scalar.I128 | Scalar.U128 => "i128",
        Scalar.F32 => "float",
        Scalar.F64 => "double",
        Scalar.Bool => "i1",
        Scalar.Unit | Scalar.Never => "void"
    }
}

fn llvm_pointer_type(bits: u32): read Text from static {
    if bits == 16u32 { "i16" } else if bits == 32u32 { "i32" } else if bits == 64u32 { "i64" } else { "i128" }
}

fn append_fat_pointer_type(mut out: String, bits: u32): Unit {
    let integer = llvm_pointer_type(bits)
    append_format(mut out, f"{{ ptr, {integer} }}")
}

fn llvm_float_name(scalar: Scalar): read Text from static {
    if scalar.is(Scalar.F32) { "f32" } else { "f64" }
}

fn append_hex_u64(mut out: String, value: u64): Unit {
    out.push_str("0x")
    let hex = b"0123456789abcdef"
    var shift = 60u32
    loop {
        let nibble = ((value >> shift) & 0xfu64) as usize
        out.push(hex[nibble] as char)
        if shift == 0u32 { break }
        shift -= 4u32
    }
}

fn append_float_constant(mut out: String, scalar: Scalar, bits: u128): Unit {
    let double_bits = if scalar.is(Scalar.F32) {
        (f32.from_bits(bits as u32) as f64).to_bits()
    } else { bits as u64 }
    append_hex_u64(mut out, double_bits)
}

fn append_static_value(mut out: String, read program: Program, ty: DataType, read values: List<(Scalar, u128)>,
    mut index: usize, span: Span): Unit throws EmitError {
    if let present(sc) = ty.scalar() {
        if index >= values.len() || !values[index].0.is(sc) { throw invalid_ir(span) }
        let bits = values[index].1
        index += 1usize
        if sc.is(Scalar.Unit) { out.push_str("{}") }
        else if sc.is(Scalar.Bool) {
            if bits == 0u128 { out.push_str("false") } else { out.push_str("true") }
        }
        else if sc.is_float() { append_float_constant(mut out, sc, bits) }
        else { append_format(mut out, f"{bits}") }
        return
    }
    if let present(id) = program.types.product_of(ty) {
        let present(item) = nylon_ir.nominal_product(program, id) else { throw invalid_ir(span) }
        out.push('{')
        for member in 0usize..item.fields.len() {
            if member != 0usize { out.push_str(", ") }
            let field = item.fields[member]
            append_data_type(mut out, program, field)
            out.push(' ')
            try append_static_value(mut out, program, field, values, mut index, span)
        }
        out.push('}')
        return
    }
    if let present(array) = program.types.array_of(ty) {
        out.push('[')
        for element in 0usize..array.count {
            if element != 0usize { out.push_str(", ") }
            out.push_str(llvm_type(array.element))
            out.push(' ')
            try append_static_value(mut out, program, DataType.from_scalar(array.element), values, mut index, span)
        }
        out.push(']')
        return
    }
    throw invalid_ir(span)
}

fn append_format(mut out: String, message: format Message): Unit {
    match capture out.write_fmt(message) {
        success(_) => {},
        // String's writer cannot fail and append_format only receives internal primitive formatters;
        // a failure here is an unrecoverable formatter invariant, not malformed input IR.
        failure(_) => core.panic.panic("LLVM IR formatting failed")
    }
}

fn append_identity_symbol(mut out: String, identity: TypeIdentity): Unit {
    let (tag, owner, index) = identity.key()
    append_format(mut out, f"@nylon.type_id.{tag}.{owner}.{index}")
}

fn append_product_type(mut out: String, id: ProductId): Unit {
    let module_index = id.module_index
    let index = id.index
    append_format(mut out, f"%nylon.product.{module_index}.{index}")
}

fn append_enum_type(mut out: String, id: EnumId): Unit {
    let module_index = id.module_index
    let index = id.index
    append_format(mut out, f"%nylon.enum.{module_index}.{index}")
}

// An enum value is its tag followed by storage for the largest variant, `{ tag, [N x iA] }`
// where A is the largest payload alignment. Each variant's payload is read and written through
// its own struct type `{ tag, [0 x iA], fields... }`: the empty array starts the fields where the
// storage starts, never in the padding after the tag, which a loaded enum value does not keep.
// Payload field `k` of a variant is therefore member `k + 2` of its struct.
fn append_variant_type(mut out: String, id: EnumId, ordinal: usize): Unit {
    let module_index = id.module_index
    let index = id.index
    append_format(mut out, f"%nylon.enum.{module_index}.{index}.v{ordinal}")
}

// Size and alignment, in bytes, of the LLVM type append_data_type emits.
fn round_up(value: u64, align: u64): u64 { (value + align - 1u64) / align * align }

fn scalar_layout(scalar: Scalar, pointer_bits: u32, pointer_alignment: u64): (u64, u64) {
    match scalar {
        Scalar.Unit | Scalar.Never => (0u64, 1u64),
        Scalar.Bool | Scalar.I8 | Scalar.U8 => (1u64, 1u64),
        Scalar.I16 | Scalar.U16 => (2u64, 2u64),
        Scalar.I32 | Scalar.U32 | Scalar.Char | Scalar.F32 => (4u64, 4u64),
        Scalar.I64 | Scalar.U64 | Scalar.F64 => (8u64, 8u64),
        Scalar.Isize | Scalar.Usize => {
            let size = (pointer_bits / 8u32) as u64
            (size, pointer_alignment)
        },
        Scalar.I128 | Scalar.U128 => (16u64, 16u64)
    }
}

fn add_field(layout: (u64, u64), field: (u64, u64)): (u64, u64) {
    let align = if field.1 > layout.1 { field.1 } else { layout.1 }
    (round_up(layout.0, field.1) + field.0, align)
}

fn finish_struct(layout: (u64, u64)): (u64, u64) { (round_up(layout.0, layout.1), layout.1) }

fn enum_tag(read program: Program, id: EnumId): Scalar {
    if let present(item) = enumeration(program, id), let present(tag) = item.representation.tag() { tag } else { Scalar.I32 }
}

fn enum_scalar_storage(read program: Program, id: EnumId): bool {
    let present(item) = enumeration(program, id) else { return false }
    if item.representation.tag().is_none() { return false }
    if item.variants.is_empty() { return true }
    if let nylon_types.EnumRepresentation.Integer(_) = item.representation {} else {
        let present(ty) = program.types.enumeration_id_type(id) else { return false }
        let kind = program.types.product(ty).layout.kind
        match kind {
            nylon_types.store.records.LayoutKind.C | nylon_types.store.records.LayoutKind.Integer => {},
            _ => { return false }
        }
    }
    for variant in item.variants.as_slice() {
        if !variant.types.is_empty() { return false }
    }
    true
}

fn data_layout(read program: Program, value_type: DataType, mut layouts: Map<(usize, usize, usize), (u64, u64)>): (u64, u64) {
    let pointer = (program.types.pointer_bits / 8u32) as u64
    let alignment = program.types.pointer_alignment
    if let present((id, _)) = program.types.product_place(value_type) {
            let present(item) = nylon_ir.nominal_product(program, id) else {
                return (pointer, alignment)
            }
            if item.byte_tail { (pointer * 2u64, alignment) } else { (pointer, alignment) }
        } else if let present(_) = program.types.pointer_of(value_type) { (pointer, alignment) } else if let present((_, _)) = program.types.place_of(value_type) { (pointer, alignment) } else if let present(id) = program.types.product_of(value_type) {
            let present(item) = nylon_ir.nominal_product(program, id) else {
                return (0u64, 1u64)
            }
            if item.byte_tail { return (pointer * 2u64, alignment) }
            if let present(known) = layouts.get((0usize, id.module_index, id.index)) { return (known.0, known.1) }
            var layout = (0u64, 1u64)
            for field in item.fields.as_slice() { layout = add_field(layout, data_layout(program, field, mut layouts)) }
            let result = finish_struct(layout)
            let _ = layouts.insert((0usize, id.module_index, id.index), (result.0, result.1))
            result
        } else if let present(id) = program.types.enumeration_of(value_type) {
            let present(item) = enumeration(program, id) else {
                return (0u64, 1u64)
            }
            if enum_scalar_storage(program, id) {
                let present(tag) = item.representation.tag() else {
                    return (0u64, 1u64)
                }
                return scalar_layout(tag, program.types.pointer_bits, alignment)
            }
            if item.variants.is_empty() { return (0u64, 1u64) }
            let (count, align) = enum_storage(program, id, mut layouts)
            let tag = scalar_layout(enum_tag(program, id), program.types.pointer_bits, alignment)
            (round_up(round_up(tag.0, align) + count * align, align), align)
        } else if let present(outcome) = program.types.outcome_of(value_type) {
            let ok = program.types.effect_value_type(outcome.ok)
            var layout = add_field((0u64, 1u64), (1u64, 1u64))
            if !is_never_type(ok) { layout = add_field(layout, data_layout(program, ok, mut layouts)) }
            finish_struct(add_field(layout, data_layout(program, program.types.effect_value_type(outcome.err), mut layouts)))
        } else if let present(payload) = program.types.optional_payload_of(value_type) {
            finish_struct(add_field((4u64, 4u64), data_layout(program, program.types.copy_value_type(payload), mut layouts)))
        } else if let present((id, _)) = program.types.region_product_of(value_type) {
            let present(item) = nylon_ir.nominal_product(program, id) else {
                return (0u64, 1u64)
            }
            if item.byte_tail { return (pointer * 2u64, alignment) }
            if let present(known) = layouts.get((0usize, id.module_index, id.index)) { return (known.0, known.1) }
            var layout = (0u64, 1u64)
            for field in item.fields.as_slice() { layout = add_field(layout, data_layout(program, field, mut layouts)) }
            let result = finish_struct(layout)
            let _ = layouts.insert((0usize, id.module_index, id.index), (result.0, result.1))
            result
        } else { match value_type {
        DataType.Store(id) => {
            if let present(scalar) = store_scalar(id) { return scalar_layout(scalar, program.types.pointer_bits, alignment) }
            let present(stored) = nylon_types.store.layout.object_layout(program.types, id) else {
                return (0u64, 1u64)
            }
            (stored.size, stored.alignment)
        }
    } }
}

// The storage after an enum's tag: `count` integers of `align` bytes, enough for every variant.
fn enum_storage(read program: Program, id: EnumId, mut layouts: Map<(usize, usize, usize), (u64, u64)>): (u64, u64) {
    if let present(known) = layouts.get((1usize, id.module_index, id.index)) { return (known.0, known.1) }
    let present(item) = enumeration(program, id) else {
        return (0u64, 4u64)
    }
    let tag = scalar_layout(enum_tag(program, id), program.types.pointer_bits, program.types.pointer_alignment)
    var size = 0u64
    var align = tag.1
    for variant in item.variants.as_slice() {
        var layout = (0u64, 1u64)
        for field in variant.types.as_slice() { layout = add_field(layout, data_layout(program, field, mut layouts)) }
        if layout.0 > size { size = layout.0 }
        if layout.1 > align { align = layout.1 }
    }
    let count = round_up(size, align) / align
    let result = (count, align)
    let _ = layouts.insert((1usize, id.module_index, id.index), (result.0, result.1))
    result
}

fn append_data_type(mut out: String, read program: Program, value_type: DataType): Unit {
    if let present((_, _)) = program.types.array_place(value_type) { out.push_str("ptr") } else if let present((id, _)) = program.types.product_place(value_type) {
            let present(item) = nylon_ir.nominal_product(program, id) else {
                out.push_str("ptr"); return
            }
            if item.byte_tail {
                append_fat_pointer_type(mut out, program.types.pointer_bits)
            } else {
                out.push_str("ptr")
            }
        } else if let present(_) = program.types.pointer_of(value_type) { out.push_str("ptr") } else if let present((_, _)) = program.types.place_of(value_type) { out.push_str("ptr") } else if let present(id) = program.types.product_of(value_type) {
            let present(item) = nylon_ir.nominal_product(program, id) else {
                out.push_str("{}"); return
            }
            if item.byte_tail {
                append_fat_pointer_type(mut out, program.types.pointer_bits)
            } else {
                append_product_type(mut out, id)
            }
        } else if let present(id) = program.types.enumeration_of(value_type) {
            let present(item) = enumeration(program, id) else {
                out.push_str("{}"); return
            }
            if enum_scalar_storage(program, id) {
                let present(tag) = item.representation.tag() else {
                    out.push_str("{}"); return
                }
                out.push_str(llvm_type(tag))
            } else if item.variants.is_empty() { out.push_str("{}") }
            else { append_enum_type(mut out, id) }
        } else if let present(outcome) = program.types.outcome_of(value_type) {
            append_result_type(mut out, program, program.types.effect_value_type(outcome.ok), present(program.types.effect_value_type(outcome.err)))
        } else if let present(payload) = program.types.optional_payload_of(value_type) {
            out.push_str("{ i32, ")
            append_data_type(mut out, program, program.types.copy_value_type(payload))
            out.push_str(" }")
        } else if let present((id, _)) = program.types.region_product_of(value_type) {
            let present(item) = nylon_ir.nominal_product(program, id) else {
                out.push_str("{}"); return
            }
            if item.byte_tail {
                append_fat_pointer_type(mut out, program.types.pointer_bits)
            } else {
                append_product_type(mut out, id)
            }
        } else { match value_type {
        DataType.Store(id) => append_store_type(mut out, program, id)
    } }
}

internal fn store_scalar(id: nylon_types.TypeId): Scalar? {
    match id.index {
        1u32 => present(Scalar.I32),
        2u32 => present(Scalar.Bool),
        3u32 => present(Scalar.Unit),
        4u32 => present(Scalar.Never),
        5u32 => present(Scalar.Char),
        6u32 => present(Scalar.U8),
        7u32 => present(Scalar.I8),
        8u32 => present(Scalar.I16),
        9u32 => present(Scalar.I64),
        10u32 => present(Scalar.I128),
        11u32 => present(Scalar.Isize),
        12u32 => present(Scalar.U16),
        13u32 => present(Scalar.U32),
        14u32 => present(Scalar.U64),
        15u32 => present(Scalar.U128),
        16u32 => present(Scalar.Usize),
        17u32 => present(Scalar.F32),
        18u32 => present(Scalar.F64),
        _ => none
    }
}

internal fn data_scalar(ty: DataType): Scalar? {
    ty.scalar()
}

internal fn is_unit_type(ty: DataType): bool {
    if let present(sc) = data_scalar(ty) { sc.is(Scalar.Unit) } else { false }
}

internal fn is_never_type(ty: DataType): bool {
    if let present(sc) = data_scalar(ty) { sc.is(Scalar.Never) } else { false }
}

internal fn is_bool_type(ty: DataType): bool {
    if let present(sc) = data_scalar(ty) { sc.is(Scalar.Bool) } else { false }
}

internal fn unwrap_store_wrapper(read program: Program, id: nylon_types.TypeId): nylon_types.TypeId {
    let types = read program.types
    var cur = id
    var depth = 0usize
    while depth < 16usize {
        if !types.contains(cur) || !types.is_product(cur) { return cur }
        let record = types.product(cur)
        if let nylon_types.store.records.AggregateKind.Opaque = record.kind {
            if record.fields.is_empty() { return cur }
            cur = record.fields[0usize].ty
            depth += 1usize
            continue
        }
        if let nylon_types.store.records.LayoutKind.Transparent = record.layout.kind {
            let first = if let nylon_types.store.records.AggregateKind.Enumeration = record.kind { 1usize } else { 0usize }
            var found: nylon_types.TypeId? = none
            var relevant = 0usize
            for pos in first..record.fields.len() {
                let fty = record.fields[pos].ty
                if let present(fl) = nylon_types.store.layout.object_layout(types, fty), fl.size != 0u64 || fl.alignment != 1u64 {
                    found = present(fty)
                    relevant += 1usize
                }
            }
            if relevant == 1usize, let present(inner) = found {
                cur = inner
                depth += 1usize
                continue
            }
        }
        return cur
    }
    cur
}

internal fn store_array_count(read program: Program, ty: DataType): usize? {
    let DataType.Store(id) = ty else { return none }
    let cur = unwrap_store_wrapper(program, id)
    if let present((_, count)) = program.types.array_parts(cur) { present(count as usize) } else { none }
}

fn store_pointee_type(read program: Program, ty: DataType): DataType? {
    if let present(st) = program.types.stored_type(ty) { return present(st) }
    if let present(pt) = program.types.pointer_of(ty) { return present(program.types.pointee_value_type(pt.pointee)) }
    if let DataType.Store(id) = ty {
        let cur = unwrap_store_wrapper(program, id)
        if let present((pointee, _)) = program.types.pointee_of(cur) {
            return present(DataType.Store(pointee))
        }
    }
    none
}

internal fn append_store_type(mut out: String, read program: Program, id: nylon_types.TypeId): Unit {
    let types = read program.types
    let cur = unwrap_store_wrapper(program, id)
    if cur.same(nylon_types.TypeId.unit()) || cur.same(nylon_types.TypeId.never()) { out.push_str("{}"); return }
    if cur.same(nylon_types.TypeId.bool()) { out.push_str("i1"); return }
    if cur.same(nylon_types.TypeId.char()) { out.push_str("i32"); return }
    if nylon_types.store.numeric.is_integer(cur) {
        let bits = nylon_types.store.numeric.integer_width_on(cur, types.pointer_bits)
        append_format(mut out, f"i{bits}")
        return
    }
    if cur.same(nylon_types.TypeId.f32()) { out.push_str("float"); return }
    if cur.same(nylon_types.TypeId.f64()) { out.push_str("double"); return }
    if types.is_function_pointer(cur) { out.push_str("ptr"); return }
    if types.is_view(cur) || types.is_pointer(cur) {
        match types.pointer_metadata(types.view(cur).payload) {
            nylon_types.store.records.PointerMetadata.None => out.push_str("ptr"),
            nylon_types.store.records.PointerMetadata.ElementCount => append_fat_pointer_type(mut out, types.pointer_bits),
            nylon_types.store.records.PointerMetadata.Witness => out.push_str("{ ptr, ptr, ptr }"),
            nylon_types.store.records.PointerMetadata.Dependent => out.push_str("ptr")
        }
        return
    }
    let present(stored) = nylon_types.store.layout.object_layout(types, cur) else {
        out.push_str("{}"); return
    }
    if stored.size == 0u64 { out.push_str("{}"); return }
    if types.is_product(cur) {
        let record = types.product(cur)
        if let present(vec) = record.vector, vec.lanes > 0u32,
            let present(el_layout) = nylon_types.store.layout.object_layout(types, vec.element),
            el_layout.size * (vec.lanes as u64) == stored.size && (vec.alignment as u64) == stored.size {
            let lanes = vec.lanes
            append_format(mut out, f"<{lanes} x ")
            append_store_type(mut out, program, vec.element)
            out.push_str(">")
            return
        }
        match record.kind {
            nylon_types.store.records.AggregateKind.Ordering => {
                out.push_str("i32")
                return
            },
            nylon_types.store.records.AggregateKind.Array => {
                if !record.components.is_empty(), let present(count) = types.array_length(cur) {
                    append_format(mut out, f"[{count} x ")
                    append_store_type(mut out, program, record.components[0usize])
                    out.push_str("]")
                    return
                }
            },
            nylon_types.store.records.AggregateKind.Optional => {
                if let present(payload) = types.optional_payload(cur) {
                    out.push_str("{ i32, ")
                    append_store_type(mut out, program, payload)
                    out.push_str(" }")
                    return
                }
            },
            nylon_types.store.records.AggregateKind.Outcome => {
                if let present((ok, err)) = types.outcome_parts(cur) {
                    out.push_str("{ i32, ")
                    append_store_type(mut out, program, ok)
                    out.push_str(", ")
                    append_store_type(mut out, program, err)
                    out.push_str(" }")
                    return
                }
            },
            nylon_types.store.records.AggregateKind.Enumeration => {
                if !record.variants.is_empty() && nylon_types.store.layout.fieldless_enumeration(types, cur),
                    let present(tag_layout) = nylon_types.store.layout.object_layout(types, record.layout.tag),
                    tag_layout.size == stored.size && tag_layout.alignment == stored.alignment {
                    append_store_type(mut out, program, record.layout.tag)
                    return
                }
            },
            nylon_types.store.records.AggregateKind.Coroutine => {},
            _ => {
                let standard_layout = match record.layout.kind {
                    nylon_types.store.records.LayoutKind.Native | nylon_types.store.records.LayoutKind.C => true,
                    _ => false
                }
                if standard_layout && !record.layout.union_type && record.layout.packing == 0u64 &&
                    record.layout.alignment == 0u64 && !stored.unaligned && stored.alignment <= 16u64 {
                    out.push_str("{ ")
                    for member in 0usize..record.fields.len() {
                        if member != 0usize { out.push_str(", ") }
                        append_store_type(mut out, program, record.fields[member].ty)
                    }
                    out.push_str(" }")
                    return
                }
            }
        }
    }
    let unit = if stored.alignment >= 16u64 && stored.size % 16u64 == 0u64 { 16u64 }
        else if stored.alignment >= 8u64 && stored.size % 8u64 == 0u64 { 8u64 }
        else if stored.alignment >= 4u64 && stored.size % 4u64 == 0u64 { 4u64 }
        else if stored.alignment >= 2u64 && stored.size % 2u64 == 0u64 { 2u64 }
        else { 1u64 }
    let count = stored.size / unit
    let bits = unit * 8u64
    append_format(mut out, f"[{count} x i{bits}]")
}

fn append_result_type(mut out: String, read program: Program, result: DataType, error: DataType? = none): Unit {
    if let present(error) = error {
        out.push_str("{ i1, ")
        if is_never_type(result) { out.push_str("{}") }
        else { append_data_type(mut out, program, result) }
        out.push_str(", ")
        append_data_type(mut out, program, error)
        out.push_str(" }")
    } else if is_unit_type(result) || is_never_type(result) { out.push_str("void") }
    else { append_data_type(mut out, program, result) }
}

fn append_value(mut out: String, value: Value): Unit {
    match value {
        Value.Integer(number) => append_format(mut out, f"{number}"),
        Value.Boolean(true) => out.push_str("true"),
        Value.Boolean(false) => out.push_str("false"),
        Value.Address(target) => {
            let module_index = target.module_index
            let index = target.index
            append_format(mut out, f"@nylon.{module_index}.{index}")
        },
        Value.Parameter(index) => append_format(mut out, f"%p{index}"),
        Value.BlockParameter(block, index) => append_format(mut out, f"%arg{block}.{index}"),
        Value.Register(index) => append_format(mut out, f"%v{index}"),
        Value.Boxed(index) => append_format(mut out, f"%boxed{index}"),
        Value.Subscript(index) => append_format(mut out, f"%subscript{index}"),
        Value.SliceEnd(index) => append_format(mut out, f"%end{index}"),
        Value.FieldAddress(index, member) => append_format(mut out, f"%field{index}.{member}"),
        Value.StaticAddress(index) => append_format(mut out, f"@nylon.static.{index}"),
        Value.ZeroInitializer => out.push_str("zeroinitializer"),
        Value.NullPointer => out.push_str("null"),
        Value.OwnedRoot(root) => append_format(mut out, f"%root{root}"),
        Value.Invoked(block) => append_format(mut out, f"%invoke.{block}"),
        Value.SwitchDeref(block) => append_format(mut out, f"%sw.deref.{block}"),
        Value.Coerced(index, which) => append_format(mut out, f"%coerce.{index}.{which}"),
        Value.Unit => out.push_str("zeroinitializer")
    }
}

fn append_operands(mut out: String, left: Value, right: Value): Unit {
    append_value(mut out, left)
    out.push_str(", ")
    append_value(mut out, right)
}

fn append_guard(mut out: String, index: usize, read panic_label: Text): Unit {
    append_format(mut out, f"  br i1 %bad{index}, label %{panic_label}, label %checked{index}\n")
    append_format(mut out, f"checked{index}:\n")
}

fn append_division(mut out: String, index: usize, operation: Arithmetic, scalar: Scalar,
    left: Value, right: Value): Unit {
    let ty = llvm_type(scalar)
    let signed = scalar.is_signed()
    let divide = if let Arithmetic.Divide = operation { true } else { false }
    let opcode = if signed { if divide { "sdiv" } else { "srem" } }
        else { if divide { "udiv" } else { "urem" } }
    if signed {
        let minimum = 1u128 << (scalar.integer_width() - 1u32)
        append_format(mut out, f"  %zero{index} = icmp eq {ty} ")
        append_value(mut out, right)
        append_format(mut out, f", 0\n  %min{index} = icmp eq {ty} ")
        append_value(mut out, left)
        append_format(mut out, f", {minimum}\n  %negone{index} = icmp eq {ty} ")
        append_value(mut out, right)
        append_format(mut out, f", -1\n  %edge{index} = and i1 %min{index}, %negone{index}\n")
        append_format(mut out, f"  %bad{index} = or i1 %zero{index}, %edge{index}\n")
    } else {
        append_format(mut out, f"  %bad{index} = icmp eq {ty} ")
        append_value(mut out, right)
        out.push_str(", 0\n")
    }
    append_guard(mut out, index, "panic")
    append_format(mut out, f"  %v{index} = {opcode} {ty} ")
    append_operands(mut out, left, right)
    out.push_str("\n")
}

fn append_arithmetic(mut out: String, index: usize, operation: Arithmetic, scalar: Scalar,
    left: Value, right: Value, checks: OverflowChecks): Unit {
    if scalar.is_float() {
        let opcode = match operation {
            Arithmetic.Add => "fadd",
            Arithmetic.Subtract => "fsub",
            Arithmetic.Multiply => "fmul",
            Arithmetic.Divide => "fdiv",
            Arithmetic.Remainder => "frem"
        }
        let ty = llvm_type(scalar)
        append_format(mut out, f"  %v{index} = {opcode} {ty} ")
        append_operands(mut out, left, right)
        out.push_str("\n")
        return
    }
    let opcode = match operation {
        Arithmetic.Add => "add",
        Arithmetic.Subtract => "sub",
        Arithmetic.Multiply => "mul",
        Arithmetic.Divide | Arithmetic.Remainder =>
            { return append_division(mut out, index, operation, scalar, left, right) }
    }
    let ty = llvm_type(scalar)
    if let OverflowChecks.On = checks {
        let sign = if scalar.is_signed() { "s" } else { "u" }
        append_format(mut out, f"  %pair{index} = call {{ {ty}, i1 }} @llvm.{sign}{opcode}.with.overflow.{ty}({ty} ")
        append_value(mut out, left)
        append_format(mut out, f", {ty} ")
        append_value(mut out, right)
        append_format(mut out, f")\n  %bad{index} = extractvalue {{ {ty}, i1 }} %pair{index}, 1\n")
        append_guard(mut out, index, "panic")
        append_format(mut out, f"  %v{index} = extractvalue {{ {ty}, i1 }} %pair{index}, 0\n")
        return
    }
    append_format(mut out, f"  %v{index} = {opcode} {ty} ")
    append_operands(mut out, left, right)
    out.push_str("\n")
}

fn append_shift(mut out: String, index: usize, shift: Shift, scalar: Scalar, count: Scalar,
    left: Value, right: Value, checks: OverflowChecks): Unit {
    let ty = llvm_type(scalar)
    let count_ty = llvm_type(count)
    let width = scalar.integer_width()
    let count_width = count.integer_width()
    var masked = false
    if let OverflowChecks.On = checks {
        append_format(mut out, f"  %bad{index} = icmp uge {count_ty} ")
        append_value(mut out, right)
        append_format(mut out, f", {width}\n")
        append_guard(mut out, index, "panic")
    } else {
        let mask = width - 1u32
        append_format(mut out, f"  %mask{index} = and {count_ty} ")
        append_value(mut out, right)
        append_format(mut out, f", {mask}\n")
        masked = true
    }
    if width != count_width {
        let convert = if width > count_width { "zext" } else { "trunc" }
        append_format(mut out, f"  %count{index} = {convert} {count_ty} ")
        if masked { append_format(mut out, f"%mask{index}") }
        else { append_value(mut out, right) }
        append_format(mut out, f" to {ty}\n")
    }
    let opcode = match shift {
        Shift.Left => "shl",
        Shift.Right => if scalar.is_signed() { "ashr" } else { "lshr" }
    }
    append_format(mut out, f"  %v{index} = {opcode} {ty} ")
    append_value(mut out, left)
    out.push_str(", ")
    if width != count_width { append_format(mut out, f"%count{index}") }
    else if masked { append_format(mut out, f"%mask{index}") }
    else { append_value(mut out, right) }
    out.push_str("\n")
}

fn unit_comparison(comparison: Comparison): bool {
    match comparison {
        Comparison.Equal | Comparison.LessEqual | Comparison.GreaterEqual => true,
        Comparison.NotEqual | Comparison.Less | Comparison.Greater => false
    }
}

fn append_compare(mut out: String, index: usize, comparison: Comparison, scalar: Scalar,
    left: Value, right: Value): Unit {
    let ty = llvm_type(scalar)
    if scalar.is_float() {
        let predicate: read Text = match comparison {
            Comparison.Equal => "oeq",
            Comparison.NotEqual => "une",
            Comparison.Less => "olt",
            Comparison.LessEqual => "ole",
            Comparison.Greater => "ogt",
            Comparison.GreaterEqual => "oge"
        }
        append_format(mut out, f"  %v{index} = fcmp {predicate} {ty} ")
        append_operands(mut out, left, right)
        out.push_str("\n")
        return
    }
    let signed = scalar.is_signed()
    let predicate: read Text = match comparison {
        Comparison.Equal => "eq",
        Comparison.NotEqual => "ne",
        Comparison.Less => if signed { "slt" } else { "ult" },
        Comparison.LessEqual => if signed { "sle" } else { "ule" },
        Comparison.Greater => if signed { "sgt" } else { "ugt" },
        Comparison.GreaterEqual => if signed { "sge" } else { "uge" }
    }
    append_format(mut out, f"  %v{index} = icmp {predicate} {ty} ")
    append_operands(mut out, left, right)
    out.push_str("\n")
}

fn value_at(read program: Program, read block: Block, block_id: usize, base: usize, index: usize): Value {
    let parameters = block.parameters.len()
    var slot = index
    while slot >= parameters {
        let instruction = slot - parameters
        if instruction >= block.instructions.len() { return Value.Unit }
        match read block.instructions[instruction].operation {
            Operation.ProjectOptionalCell(operand) | Operation.ProjectByteTail(_, operand) | Operation.ByteFromRef(operand) | Operation.ByteTransmute(_, operand) | Operation.ByteReborrow(_, operand) | Operation.TextBytes(operand) | Operation.ByteSliceReborrow(_, operand, _, _) | Operation.ByteSliceToRaw(_, operand) | Operation.RawToByteSlice(operand) => {
                if operand >= slot { return Value.Unit }
                slot = operand
            },
            Operation.Ext(ext) => {
                if ext.kind == 3u8 {
                    if ext.a >= slot { return Value.Unit }
                    slot = ext.a
                }
                else if ext.kind == 23u8 { return Value.Address(FunctionId(ext.mod_idx, ext.type_idx)) }
                else if ext.kind == 6u8 || ext.kind == 7u8 || ext.kind == 17u8 || ext.kind == 19u8 || ext.kind == 24u8 ||
                    ext.kind == 50u8 || ext.kind == 52u8 || ext.kind == 53u8 || ext.kind == 54u8 || ext.kind == 56u8 ||
                    (ext.kind == 55u8 && ext.flags == 1u8) || (ext.kind == 91u8 && ext.flags == 1u8) || (ext.kind == 5u8 && is_unit_type(ext.decode_type())) { return Value.Unit }
                else { return Value.Register(base + instruction) }
            },
            Operation.Integer(_, number) => { return Value.Integer(number) },
            Operation.AtomicOrder(order) => { return Value.Integer(order as u32 as u128) },
            Operation.Boolean(flag) => { return Value.Boolean(flag) },
            Operation.NullPointer(_) => { return Value.NullPointer },
            Operation.Unit | Operation.ErasedDrop(_) | Operation.InlineAssembly(_) | Operation.StoreStorage(_, _) | Operation.InitOwned(_, _) | Operation.DropOwned(_) | Operation.SplitOwned(_, _, _) | Operation.StoreOptionalField(_, _, _, _) | Operation.DropOptionalField(_, _, _) | Operation.ReplaceOptionalCell(_, _, _) => { return Value.Unit },
            Operation.BlackBox(ty, _) => {
                if is_unit_type(ty) { return Value.Unit }
                if program.types.array_of(ty).is_present() { return Value.Register(base + instruction) }
                return Value.Boxed(base + instruction)
            },
            Operation.BorrowOwned(root, _) => { return Value.OwnedRoot(root) },
            Operation.ConstructOptional(_, none) => { return Value.ZeroInitializer },
            Operation.Parameter(parameter) => { return Value.Parameter(parameter) },
            Operation.FunctionAddress(target, _) => { return Value.Address(target) },
            Operation.StaticAddress(id) => { return Value.StaticAddress(id.index) },
            Operation.Compare(comparison, scalar, _, _) => {
                if scalar.is(Scalar.Unit) { return Value.Boolean(unit_comparison(comparison)) }
                return Value.Register(base + instruction)
            },
            Operation.Construct(_, arguments) => {
                if arguments.is_empty() { return Value.ZeroInitializer }
                return Value.Register(base + instruction)
            },
            Operation.AssemblyOutput(source, output) => {
                if source < parameters || source >= slot { return Value.Unit }
                let assembly = source - parameters
                let present(count) = match read block.instructions[assembly].operation {
                    Operation.InlineAssembly(asm) => if output < asm.outputs.len() { present(asm.outputs.len()) } else { none },
                    _ => none
                } else { return Value.Unit }
                return Value.Register(base + (if count == 1usize { assembly } else { instruction }))
            },
            _ => { return Value.Register(base + instruction) }
        }
    }
    Value.BlockParameter(block_id, slot)
}

fn is_byte_tail_product(read program: Program, id: ProductId): bool {
    if let present(item) = nylon_ir.nominal_product(program, id) { item.byte_tail } else { false }
}

fn is_llvm_ptr_type(read program: Program, value_type: DataType): bool {
    if let present((id, _)) = program.types.product_place(value_type) { !is_byte_tail_product(program, id) } else if let present(_) = program.types.pointer_of(value_type) { true } else if let present((_, _)) = program.types.place_of(value_type) { true } else {
        let id = value_type.id()
        let cur = unwrap_store_wrapper(program, id)
        program.types.is_function_pointer(cur) ||
            ((program.types.is_view(cur) || program.types.is_pointer(cur)) &&
                (if let nylon_types.store.records.PointerMetadata.None = program.types.pointer_metadata(program.types.view(cur).payload) { true } else { false }))
    }
}

fn is_llvm_fat_ptr_type(read program: Program, value_type: DataType): bool {
    if let present((id, _)) = program.types.product_place(value_type) { is_byte_tail_product(program, id) }
    else if let present(id) = program.types.product_of(value_type) { is_byte_tail_product(program, id) }
    else if let present((id, _)) = program.types.region_product_of(value_type) { is_byte_tail_product(program, id) }
    else if program.types.read_byte_product_of(value_type).is_present() || program.types.is_raw_byte_pointer(value_type) ||
        program.types.text_backing_of(value_type).is_present() || program.types.mutable_bytes_of(value_type).is_present() ||
        program.types.tracked_slice_of(value_type).is_present() || program.types.exclusive_byte_descriptor_of(value_type).is_present() { true }
    else { match value_type {
        DataType.Store(id) => {
            let cur = unwrap_store_wrapper(program, id)
            (program.types.is_view(cur) || program.types.is_pointer(cur)) &&
                (if let nylon_types.store.records.PointerMetadata.ElementCount = program.types.pointer_metadata(program.types.view(cur).payload) { true } else { false })
        }
    } }
}

fn is_llvm_ptr_slot(read program: Program, read function: Function, read block: Block, index: usize): bool {
    let count = block.parameters.len()
    var slot = index
    while slot >= count {
        let instruction = slot - count
        if instruction >= block.instructions.len() { return false }
        match read block.instructions[instruction].operation {
            Operation.ProjectOptionalCell(operand) | Operation.ProjectByteTail(_, operand) | Operation.ByteFromRef(operand) | Operation.ByteTransmute(_, operand) | Operation.ByteReborrow(_, operand) | Operation.TextBytes(operand) | Operation.ByteSliceReborrow(_, operand, _, _) | Operation.ByteSliceToRaw(_, operand) | Operation.RawToByteSlice(operand) => {
                if operand >= slot { return false }
                slot = operand
            },
            Operation.Ext(ext) => {
                if ext.kind == 3u8 {
                    if ext.a >= slot { return false }
                    slot = ext.a
                } else if ext.kind == 0u8 || ext.kind == 4u8 || ext.kind == 20u8 || ext.kind == 21u8 || ext.kind == 23u8 || ext.kind == 25u8 || (ext.kind == 91u8 && ext.flags > 1u8) {
                    return true
                } else if ext.kind == 5u8 || ext.kind == 51u8 {
                    return is_llvm_ptr_type(program, ext.decode_type())
                } else { return false }
            },
            Operation.Parameter(p) => { return p < function.parameters.len() && (is_llvm_ptr_type(program, function.parameters[p]) ||
                program.types.array_of(function.parameters[p]).is_present()) },
            Operation.LocalStorage(_, _) | Operation.ConstructStorage(_, _) | Operation.BorrowOwned(_, _) | Operation.BorrowOptionalField(_, _, _) | Operation.ProjectStorage(_, _, _) | Operation.ProjectOptionalField(_, _, _, _) | Operation.FinishResult | Operation.IndexArray(_, _, _, _) | Operation.StaticAddress(_) | Operation.NullPointer(_) | Operation.PointerAdd(_, _, _) | Operation.PointerCast(_, _) | Operation.ErasedData(_, _) | Operation.FunctionAddress(_, _) | Operation.ConstructArray(_, _) | Operation.IntegerBigEndianBytes(_, _) | Operation.RepeatArray(_, _) => { return true },
            Operation.AtomicLoad(addr, _) => {
                return program.types.read_atomic_of(slot_data_type(program, function, block, addr)).is_present()
            },
            Operation.SliceIndex(_, _, _, element, writable) => {
                return writable || program.types.is_read_place(element) || (if let present((_, PointerAccess.Mut)) = program.types.optional_cell_of(element) { true } else { false })
            },
            Operation.ReadResultField(id, member) => { return data_scalar(product_field_type(program, id, member)).is_none() },
            Operation.LoadField(id, member, _) => {
                let field_ty = product_field_type(program, id, member)
                if program.types.array_of(field_ty).is_present() { return true }
                if nylon_ir.is_owned(program, field_ty) { return true }
                return is_llvm_ptr_type(program, field_ty)
            },
            Operation.Project(id, member, _) => { return is_llvm_ptr_type(program, product_field_type(program, id, member)) },
            Operation.LoadStorage(place) => {
                let ty = storage_type(program, function, block, place)
                if program.types.array_of(ty).is_present() { return true }
                return is_llvm_ptr_type(program, ty)
            },
            Operation.MoveOwned(root) => { return root < function.owned.len() && is_llvm_ptr_type(program, function.owned[root].value_type) },
            Operation.Call(target, _) | Operation.CallVariadic(target, _, _) | Operation.RawWitnessCall(target, _, _) | Operation.CaptureCall(target, _) | Operation.CallWithArrays(target, _, _) => {
                if let present(callee) = lookup_function(program, target) {
                    return callee.constructed_result(program.types).is_present() ||
                        (callee.error.is_none() && (is_llvm_ptr_type(program, callee.result) || program.types.array_of(callee.result).is_present()))
                }
                return false
            },
            Operation.BlackBox(ty, _) => {
                if program.types.array_of(ty).is_present() { return true }
                return is_llvm_ptr_type(program, ty)
            },
            _ => { return false }
        }
    }
    is_llvm_ptr_type(program, block.parameters[slot])
}

fn is_llvm_fat_ptr_slot(read program: Program, read function: Function, read block: Block, index: usize): bool {
    let count = block.parameters.len()
    var slot = index
    while slot >= count {
        let instruction = slot - count
        if instruction >= block.instructions.len() { return false }
        match read block.instructions[instruction].operation {
            Operation.ProjectOptionalCell(operand) | Operation.ProjectByteTail(_, operand) | Operation.ByteFromRef(operand) | Operation.ByteTransmute(_, operand) | Operation.ByteReborrow(_, operand) | Operation.TextBytes(operand) | Operation.ByteSliceReborrow(_, operand, _, _) | Operation.ByteSliceToRaw(_, operand) | Operation.RawToByteSlice(operand) => {
                if operand >= slot { return false }
                slot = operand
            },
            Operation.Ext(ext) => {
                if ext.kind == 3u8 {
                    if ext.a >= slot { return false }
                    slot = ext.a
                } else if ext.kind == 8u8 {
                    return true
                } else if ext.kind == 5u8 {
                    return is_llvm_fat_ptr_type(program, ext.decode_type())
                } else { return false }
            },
            Operation.Parameter(p) => { return p < function.parameters.len() && is_llvm_fat_ptr_type(program, function.parameters[p]) },
            Operation.StaticView(_, _) | Operation.StaticArrayView(_) | Operation.ByteArrayView(_, _, _, _, _) | Operation.SliceRange(_, _, _, _, _) | Operation.StackSlice(_, _, _) | Operation.SliceLiteral(_, _) => { return true },
            Operation.LoadField(id, member, _) | Operation.Project(id, member, _) => { return is_llvm_fat_ptr_type(program, product_field_type(program, id, member)) },
            Operation.LoadStorage(place) => { return is_llvm_fat_ptr_type(program, storage_type(program, function, block, place)) },
            Operation.MoveOwned(root) => { return root < function.owned.len() && is_llvm_fat_ptr_type(program, function.owned[root].value_type) },
            Operation.Call(target, _) | Operation.CallVariadic(target, _, _) | Operation.RawWitnessCall(target, _, _) | Operation.CaptureCall(target, _) | Operation.CallWithArrays(target, _, _) => {
                if let present(callee) = lookup_function(program, target) {
                    return callee.constructed_result(program.types).is_none() && callee.error.is_none() && is_llvm_fat_ptr_type(program, callee.result)
                }
                return false
            },
            Operation.BlackBox(ty, _) => { return is_llvm_fat_ptr_type(program, ty) },
            _ => { return false }
        }
    }
    is_llvm_fat_ptr_type(program, block.parameters[slot])
}

fn slot_is_i32(read block: Block, read parameters: List<DataType>, slot: usize): bool {
    let count = block.parameters.len()
    if slot < count {
        return if let present(sc) = data_scalar(block.parameters[slot]) { sc.is(Scalar.I32) || sc.is(Scalar.U32) } else { false }
    }
    let instruction = slot - count
    if instruction >= block.instructions.len() { return false }
    match read block.instructions[instruction].operation {
        Operation.Parameter(p) => p < parameters.len() &&
            (if let present(sc) = data_scalar(parameters[p]) { sc.is(Scalar.I32) || sc.is(Scalar.U32) } else { false }),
        Operation.Arithmetic(_, sc, _, _) | Operation.WrappingSub(sc, _, _) | Operation.WrappingAdd(sc, _, _) | Operation.WrappingMul(sc, _, _) | Operation.RotateRight(sc, _, _) | Operation.Bitwise(_, sc, _, _) | Operation.Shift(_, sc, _, _, _) | Operation.Cast(_, sc, _) => sc.is(Scalar.I32) || sc.is(Scalar.U32),
        Operation.TrailingZeros(_, _) => true,
        _ => false
    }
}

fn slot_data_type(read program: Program, read function: Function, read block: Block, index: usize): DataType {
    let count = block.parameters.len()
    var slot = index
    while slot >= count {
        let instruction = slot - count
        if instruction >= block.instructions.len() { return DataType.from_scalar(Scalar.Unit) }
        match read block.instructions[instruction].operation {
            Operation.ProjectOptionalCell(operand) | Operation.ProjectByteTail(_, operand) | Operation.ByteFromRef(operand) | Operation.ByteTransmute(_, operand) | Operation.ByteReborrow(_, operand) | Operation.TextBytes(operand) | Operation.ByteSliceReborrow(_, operand, _, _) | Operation.ByteSliceToRaw(_, operand) | Operation.RawToByteSlice(operand) => {
                if operand >= slot { return DataType.from_scalar(Scalar.Unit) }
                slot = operand
            },
            Operation.PointerCast(target, _) => {
                return program.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, nylon_types.Pointee.Scalar(target)))
            },
            Operation.NullPointer(pt) => { return program.types.thin_pointer(pt) },
            Operation.PointerAdd(_, base_slot, _) => {
                if base_slot >= slot { return DataType.from_scalar(Scalar.Unit) }
                slot = base_slot
            },
            Operation.EraseView(table, _) => { return program.types.erased_data(table.shape) },
            Operation.ErasedData(_, pointer) => { return program.types.thin_pointer(pointer) },
            Operation.ErasedSize(_) | Operation.ErasedAlign(_) => { return DataType.from_scalar(Scalar.Usize) },
            Operation.ErasedDrop(_) => { return DataType.from_scalar(Scalar.Unit) },
            Operation.ErasedCall(subject, method, _) => {
                let present(shape) = program.types.erased_of(slot_data_type(program, function, block, subject)) else {
                    return DataType.from_scalar(Scalar.Unit)
                }
                if shape >= program.erased.len() || method >= program.erased[shape].methods.len() { return DataType.from_scalar(Scalar.Unit) }
                return program.erased[shape].methods[method].result
            },
            Operation.ErasedUpcast(subject, parent) => {
                let present(shape) = program.types.erased_of(slot_data_type(program, function, block, subject)) else {
                    return DataType.from_scalar(Scalar.Unit)
                }
                if shape >= program.erased.len() || parent >= program.erased[shape].parents.len() { return DataType.from_scalar(Scalar.Unit) }
                return program.types.erased_data(program.erased[shape].parents[parent])
            },
            Operation.FunctionAddress(_, contract) => { return program.types.callable_data(contract) },
            Operation.Ext(ext) => {
                if ext.kind == 3u8 {
                    if ext.a >= slot { return DataType.from_scalar(Scalar.Unit) }
                    slot = ext.a
                } else if ext.kind == 4u8 {
                    if ext.a >= slot { return DataType.from_scalar(Scalar.Unit) }
                    slot = ext.a
                } else if ext.kind == 5u8 || ext.kind == 8u8 || ext.kind == 0u8 || ext.kind == 25u8 || ext.kind == 42u8 || ext.kind == 43u8 || ext.kind == 44u8 || ext.kind == 45u8 || ext.kind == 51u8 || ext.kind == 91u8 {
                    return ext.decode_type()
                } else if ext.kind == 1u8 || ext.kind == 90u8 {
                    return DataType.from_scalar(Scalar.Usize)
                } else if ext.kind == 2u8 {
                    return DataType.from_scalar(Scalar.Bool)
                } else if ext.kind == 6u8 || ext.kind == 7u8 || ext.kind == 17u8 || ext.kind == 19u8 || ext.kind == 24u8 || ext.kind == 50u8 || ext.kind == 52u8 || ext.kind == 53u8 || ext.kind == 54u8 || ext.kind == 56u8 {
                    return DataType.from_scalar(Scalar.Unit)
                } else if ext.kind == 55u8 {
                    return DataType.from_scalar(if ext.flags == 1u8 { Scalar.Unit } else { ext.scalar })
                } else if ext.kind >= 9u8 && ext.kind <= 11u8 {
                    if ext.flags == 1u8 { return ext.decode_type() }
                    return program.types.find_optional_data(nylon_types.CopyPayload.Scalar(ext.scalar)).or_panic()
                } else if (ext.kind >= 12u8 && ext.kind <= 14u8) || ext.kind == 16u8 || ext.kind == 22u8 {
                    return DataType.from_scalar(ext.scalar)
                } else if ext.kind == 15u8 {
                    return DataType.from_scalar(if ext.flags == 0u8 || ext.flags == 1u8 { Scalar.U32 } else { ext.scalar })
                } else if ext.kind == 20u8 {
                    return program.types.optional_cell(ProductId(ext.mod_idx, ext.type_idx), PointerAccess.Mut)
                } else if ext.kind == 21u8 {
                    return if ext.flags == 1u8 { program.types.optional_cell(ProductId(ext.mod_idx, ext.type_idx), PointerAccess.Mut) }
                        else { program.types.place(Pointee.Product(ProductId(ext.mod_idx, ext.type_idx)), PointerAccess.Read) }
                } else if ext.kind == 23u8 {
                    return program.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, nylon_types.Pointee.Scalar(Scalar.U8)))
                } else if ext.kind == 26u8 {
                    if ext.flags == 1u8 {
                        return program.types.find_optional_data(nylon_types.CopyPayload.ReadEnumeration(EnumId(ext.mod_idx, ext.type_idx))).or_panic()
                    }
                    return program.types.find_optional_data(nylon_types.CopyPayload.ReadProduct(ProductId(ext.mod_idx, ext.type_idx))).or_panic()
                } else {
                    return DataType.from_scalar(Scalar.Unit)
                }
            },
            Operation.Parameter(p) => {
                if p >= function.parameters.len() { return DataType.from_scalar(Scalar.Unit) }
                return function.parameters[p]
            },
            Operation.Integer(s, _) | Operation.Float(s, _) | Operation.Arithmetic(_, s, _, _) | Operation.WrappingSub(s, _, _) | Operation.WrappingAdd(s, _, _) | Operation.WrappingMul(s, _, _) | Operation.RotateRight(s, _, _) | Operation.Bitwise(_, s, _, _) | Operation.Shift(_, s, _, _, _) | Operation.Negate(s, _) | Operation.Cast(_, s, _) | Operation.PointerReadUnaligned(s, _) => { return DataType.from_scalar(s) },
            Operation.Boolean(_) | Operation.Compare(_, _, _, _) | Operation.EnumTest(_, _, _) | Operation.PointerEqual(_, _, _) | Operation.OwnedOptionalPresent(_) => { return DataType.from_scalar(Scalar.Bool) },
            Operation.TrailingZeros(_, _) => { return DataType.from_scalar(Scalar.U32) },
            Operation.TypeIdentity(_) | Operation.SliceLength(_) => { return DataType.from_scalar(Scalar.Usize) },
            Operation.AtomicOrder(_) => { return program.types.ordering_data() },
            Operation.AtomicLoad(addr, _) => {
                let addr_ty = slot_data_type(program, function, block, addr)
                return if let present((sc, _)) = program.types.scalar_place(addr_ty) { DataType.from_scalar(sc) }
                    else if let present(sc) = program.types.read_atomic_of(addr_ty) {
                        program.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, nylon_types.Pointee.Scalar(sc)))
                    } else { DataType.from_scalar(Scalar.Unit) }
            },
            Operation.AtomicCompareExchange(addr, _, _, _, _) => {
                let addr_ty = slot_data_type(program, function, block, addr)
                return if let present((sc, _)) = program.types.scalar_place(addr_ty) {
                        let p = nylon_types.EffectPayload.Value(nylon_types.CopyPayload.Scalar(sc))
                        program.types.find_outcome_data(nylon_types.OutcomeType(p, p)).or_panic()
                    } else if let present(sc) = program.types.read_atomic_of(addr_ty) {
                        let p = program.types.effect_thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, nylon_types.Pointee.Scalar(sc)))
                        program.types.find_outcome_data(nylon_types.OutcomeType(p, p)).or_panic()
                    } else { DataType.from_scalar(Scalar.Unit) }
            },
            Operation.EnumVariant(id, _) | Operation.ConstructVariant(id, _, _) => { return program.types.enumeration_data(id) },
            Operation.Construct(id, _) | Operation.CallerLocation(id) | Operation.ByteParts(id, _) => { return program.types.product_data(id) },
            Operation.ConstructStorage(id, _) => { return program.types.place(Pointee.Product(id), PointerAccess.Mut) },
            Operation.LocalStorage(ty, _) => {
                if let present(place) = program.types.as_place(ty) { return place }
                if let DataType.Store(sid) = ty {
                    return program.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, nylon_types.Pointee.Store(sid)))
                }
                return DataType.from_scalar(Scalar.Unit)
            },
            Operation.StaticAddress(id) => {
                if id.index >= program.statics.len() { return DataType.from_scalar(Scalar.Unit) }
                return match program.statics[id.index].initializer {
                    nylon_types.StaticInitializer.Scalar(scalar, _) | nylon_types.StaticInitializer.MutableScalar(scalar, _) => program.types.place(Pointee.Scalar(scalar), PointerAccess.Read),
                    nylon_types.StaticInitializer.AtomicNull(scalar) | nylon_types.StaticInitializer.AtomicAddress(scalar, _) | nylon_types.StaticInitializer.AtomicRelocation(scalar, _) => program.types.read_atomic_pointer(scalar),
                    nylon_types.StaticInitializer.EmptyOptionalCell(payload) => program.types.optional_cell(payload, PointerAccess.Read),
                    nylon_types.StaticInitializer.Aggregate(ty) => program.types.as_place(ty).or(ty)
                }
            },
            Operation.ProjectStorage(id, member, _) => {
                let fty = product_field_type(program, id, member)
                if let present(p) = program.types.as_place(fty) { return p }
                if let DataType.Store(sid) = fty {
                    return program.types.thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Mut, nylon_types.Pointee.Store(sid)))
                }
                return fty
            },
            Operation.ProjectOptionalField(payload_prod, _, _, _) => { return program.types.optional_cell(payload_prod, PointerAccess.Mut) },
            Operation.BorrowOptionalField(id, member, _) => {
                let fty = product_field_type(program, id, member)
                let present(nylon_types.CopyPayload.Product(target)) = program.types.optional_payload_of(fty) else {
                    return DataType.from_scalar(Scalar.Unit)
                }
                return program.types.place(Pointee.Product(target), PointerAccess.Mut)
            },
            Operation.ReadResultField(id, member) => {
                let fty = product_field_type(program, id, member)
                return if let present(arr) = program.types.array_of(fty) { program.types.place(Pointee.Array(arr), PointerAccess.Read) } else { fty }
            },
            Operation.ConstructArray(arr, _) | Operation.RepeatArray(arr, _) => { return program.types.find_array_data(arr).or_panic() },
            Operation.IndexArray(arr, base_slot, _, _) => {
                let base_ty = slot_data_type(program, function, block, base_slot)
                return if let present((_, access)) = program.types.array_place(base_ty), let PointerAccess.Mut = access { program.types.place(Pointee.Scalar(arr.element), PointerAccess.Mut) }
                    else { program.types.place(Pointee.Scalar(arr.element), PointerAccess.Read) }
            },
            Operation.IntegerBigEndianBytes(sc, _) => {
                return program.types.find_array_data(ScalarArray(Scalar.U8, (sc.integer_width() / 8u32) as usize)).or_panic()
            },
            Operation.ConstructOutcome(o, _, _) => { return program.types.find_outcome_data(o).or_panic() },
            Operation.ConstructOptional(p, _) => { return program.types.find_optional_data(p).or_panic() },
            Operation.StaticView(_, _) | Operation.StaticArrayView(_) | Operation.ByteArrayView(_, _, _, _, _) | Operation.SliceRange(_, _, _, _, _) | Operation.StackSlice(_, _, _) | Operation.SliceLiteral(_, _) => { return program.types.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic() },
            Operation.SliceIndex(_, _, _, element, writable) => {
                return if writable { program.types.as_place(element).or(element) } else { element }
            },
            Operation.LoadField(id, member, _) | Operation.Project(id, member, _) => { return product_field_type(program, id, member) },
            Operation.LoadStorage(place) => { return storage_type(program, function, block, place) },
            Operation.MoveOwned(root) => {
                if root >= function.owned.len() { return DataType.from_scalar(Scalar.Unit) }
                return function.owned[root].value_type
            },
            Operation.BorrowOwned(root, writable) => {
                if root >= function.owned.len() { return DataType.from_scalar(Scalar.Unit) }
                let ty = function.owned[root].value_type
                if writable {
                    if let present(p) = program.types.as_place(ty) { return p }
                    if let present((id, _)) = program.types.region_product_of(ty) { return program.types.place(Pointee.Product(id), PointerAccess.Mut) }
                    return ty
                }
                if let present(p) = program.types.as_read_place(ty) { return p }
                if let present((id, _)) = program.types.region_product_of(ty) { return program.types.place(Pointee.Product(id), PointerAccess.Read) }
                return ty
            },
            Operation.BlackBox(ty, _) => { return ty },
            Operation.StaticArrayIndex(array, _, _) => {
                if array >= program.static_arrays.len() { return DataType.from_scalar(Scalar.Unit) }
                return DataType.from_scalar(program.static_arrays[array].element)
            },
            Operation.CaptureCall(target, _) => {
                let present(callee) = lookup_function(program, target) else {
                    return DataType.from_scalar(Scalar.Unit)
                }
                let present(error) = callee.error else {
                    return DataType.from_scalar(Scalar.Unit)
                }
                let ok = if let present(p) = program.types.effect_payload(callee.result) { p }
                    else if is_never_type(callee.result) { nylon_types.EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.Unit)) }
                    else if program.types.stored_type(callee.result).is_present() {
                        program.types.effect_thin_pointer(nylon_types.ThinPointer(nylon_types.PointerAccess.Read, nylon_types.Pointee.Scalar(Scalar.U8)))
                    } else { nylon_types.EffectPayload.Value(nylon_types.CopyPayload.Text) }
                let present(err_p) = program.types.effect_payload(error) else {
                    return DataType.from_scalar(Scalar.Unit)
                }
                return program.types.find_outcome_data(nylon_types.OutcomeType(ok, err_p)).or_panic()
            },
            Operation.Call(target, _) | Operation.CallVariadic(target, _, _) | Operation.RawWitnessCall(target, _, _) | Operation.CallWithArrays(target, _, _) => {
                let present(callee) = lookup_function(program, target) else {
                    return DataType.from_scalar(Scalar.Unit)
                }
                return callee.result
            },
            Operation.IndirectCall(_, contract, _, _) => {
                if contract >= program.callables.len() {
                    return DataType.from_scalar(Scalar.Unit)
                }
                let sig = read program.callables[contract]
                return if let present(o) = sig.outcome { program.types.find_outcome_data(o).or_panic() } else { sig.result }
            },
            Operation.AssemblyOutput(source, output) => {
                if source < count || source >= slot { return DataType.from_scalar(Scalar.Unit) }
                match read block.instructions[source - count].operation {
                    Operation.InlineAssembly(asm) => {
                        if output >= asm.outputs.len() { return DataType.from_scalar(Scalar.Unit) }
                        return DataType.from_scalar(asm.outputs[output].0)
                    },
                    _ => { return DataType.from_scalar(Scalar.Unit) }
                }
            },
            Operation.Unit | Operation.StoreStorage(_, _) | Operation.InitOwned(_, _) | Operation.DropOwned(_) | Operation.SplitOwned(_, _, _) | Operation.StoreOptionalField(_, _, _, _) | Operation.DropOptionalField(_, _, _) | Operation.ReplaceOptionalCell(_, _, _) | Operation.InitializeResultField(_, _, _) | Operation.FinishResult | Operation.InlineAssembly(_) => {
                return DataType.from_scalar(Scalar.Unit)
            }
        }
    }
    block.parameters[slot]
}

fn underlying_place_value(read program: Program, read function: Function, read block: Block, block_id: usize, base: usize, index: usize): Value? {
    let count = block.parameters.len()
    var slot = index
    while slot >= count {
        let instruction = slot - count
        if instruction >= block.instructions.len() { return none }
        match read block.instructions[instruction].operation {
            Operation.ProjectOptionalCell(operand) | Operation.ProjectByteTail(_, operand) | Operation.ByteFromRef(operand) | Operation.ByteTransmute(_, operand) | Operation.ByteReborrow(_, operand) | Operation.TextBytes(operand) | Operation.ByteSliceReborrow(_, operand, _, _) | Operation.ByteSliceToRaw(_, operand) | Operation.RawToByteSlice(operand) => {
                if operand >= slot { return none }
                slot = operand
            },
            Operation.Ext(ext) => {
                if ext.kind == 3u8 {
                    if ext.a >= slot { return none }
                    slot = ext.a
                } else if ext.kind == 5u8 {
                    if is_llvm_ptr_slot(program, function, block, ext.a) {
                        return present(value_at(program, block, block_id, base, ext.a))
                    }
                    return none
                } else { return none }
            },
            Operation.LoadStorage(place) => {
                if is_llvm_ptr_slot(program, function, block, place) {
                    return present(value_at(program, block, block_id, base, place))
                }
                return none
            },
            Operation.LoadField(id, member, operand) => {
                if !is_llvm_fat_ptr_slot(program, function, block, operand) && !nylon_ir.is_owned(program, product_field_type(program, id, member)) {
                    return present(Value.FieldAddress(base + instruction, member))
                }
                return none
            },
            Operation.MoveOwned(root) => {
                if root < function.owned.len() { return present(Value.OwnedRoot(root)) }
                return none
            },
            _ => { return none }
        }
    }
    none
}

copy enum FatPtrConversion { ProductField(ProductId, usize, usize), ProductPtrLen(ProductId, usize), ArrayPtr(usize), ArrayValue(DataType, usize) }

fn needs_place_deref(read program: Program, read function: Function, read block: Block, expected: DataType, slot: usize): bool {
    if is_unit_type(expected) || is_never_type(expected) { return false }
    if is_llvm_ptr_type(program, expected) { return false }
    if is_llvm_fat_ptr_type(program, expected) {
        let actual = slot_data_type(program, function, block, slot)
        if program.types.array_place(actual).is_present() || program.types.array_of(actual).is_present() ||
            store_array_count(program, actual).is_present() { return false }
    }
    is_llvm_ptr_slot(program, function, block, slot)
}

fn needs_place_spill(read program: Program, read function: Function, read block: Block, expected: DataType, slot: usize): bool {
    is_llvm_ptr_type(program, expected) && !is_llvm_ptr_slot(program, function, block, slot)
}

fn check_product_to_fat_ptr(read program: Program, read function: Function, read block: Block, expected: DataType, slot: usize, span: Span): FatPtrConversion? throws EmitError {
    if !is_llvm_fat_ptr_type(program, expected) { return none }
    let actual = slot_data_type(program, function, block, slot)
    let arr_opt: (DataType, usize)? = if let present((arr, place_access)) = program.types.array_place(actual), let PointerAccess.Mut = place_access { present((program.types.find_array_data(arr).or_panic(), arr.count)) } else if let present((arr, place_access)) = program.types.array_place(actual), let PointerAccess.Read = place_access { present((program.types.find_array_data(arr).or_panic(), arr.count)) } else if let present(arr) = program.types.array_of(actual) {
        present((actual, arr.count))
    } else if let present(count) = store_array_count(program, actual) {
        present((actual, count))
    } else { none }
    if let present((arr_ty, count)) = arr_opt {
        if is_llvm_ptr_slot(program, function, block, slot) { return present(FatPtrConversion.ArrayPtr(count)) }
        return present(FatPtrConversion.ArrayValue(arr_ty, count))
    }
    if is_llvm_fat_ptr_slot(program, function, block, slot) || is_llvm_ptr_slot(program, function, block, slot) { return none }
    let root_pid = if let present(id) = program.types.product_of(actual) { id }
        else if let present((id, _)) = program.types.region_product_of(actual) { id }
        else { return none }
    var cur = root_pid
    var depth = 0usize
    var seen_products = Set<(usize, usize)>()
    while depth < 64usize {
        if !seen_products.insert((cur.module_index, cur.index)) { throw invalid_ir(span) }
        let present(item) = nylon_ir.nominal_product(program, cur) else { throw invalid_ir(span) }
        if item.byte_tail { return none }
        for m in 0usize..item.fields.len() {
            if is_llvm_fat_ptr_type(program, item.fields[m]) { return present(FatPtrConversion.ProductField(root_pid, depth, m)) }
        }
        if item.fields.len() >= 2usize && is_llvm_ptr_type(program, item.fields[0usize]) &&
            (if let present(sc) = data_scalar(item.fields[1usize]) { sc.is(Scalar.Usize) } else { false }) {
            return present(FatPtrConversion.ProductPtrLen(root_pid, depth))
        }
        if item.fields.len() == 1usize {
            let next_pid = if let present(id) = program.types.product_of(item.fields[0usize]) { id }
                else if let present((id, _)) = program.types.region_product_of(item.fields[0usize]) { id }
                else { throw invalid_ir(span) }
            cur = next_pid
            depth += 1usize
        } else {
            throw invalid_ir(span)
        }
    }
    throw invalid_ir(span)
}

fn append_product_to_fat_ptr(mut out: String, mut allocas: String, read program: Program, conv: FatPtrConversion, value: Value, read tag: Text): Unit {
    let integer = llvm_pointer_type(program.types.pointer_bits)
    match conv {
        FatPtrConversion.ProductField(pid, depth, member) => {
            append_format(mut out, f"  %{tag} = extractvalue ")
            append_product_type(mut out, pid)
            out.push_str(" ")
            append_value(mut out, value)
            for _ in 0usize..depth { out.push_str(", 0") }
            append_format(mut out, f", {member}\n")
        },
        FatPtrConversion.ProductPtrLen(pid, depth) => {
            append_format(mut out, f"  %{tag}.p = extractvalue ")
            append_product_type(mut out, pid)
            out.push_str(" ")
            append_value(mut out, value)
            for _ in 0usize..depth { out.push_str(", 0") }
            append_format(mut out, f", 0\n  %{tag}.l = extractvalue ")
            append_product_type(mut out, pid)
            out.push_str(" ")
            append_value(mut out, value)
            for _ in 0usize..depth { out.push_str(", 0") }
            append_format(mut out, f", 1\n  %{tag}.0 = insertvalue {{ ptr, {integer} }} zeroinitializer, ptr %{tag}.p, 0\n  %{tag} = insertvalue {{ ptr, {integer} }} %{tag}.0, {integer} %{tag}.l, 1\n")
        },
        FatPtrConversion.ArrayPtr(count) => {
            append_format(mut out, f"  %{tag}.0 = insertvalue {{ ptr, {integer} }} zeroinitializer, ptr ")
            append_value(mut out, value)
            append_format(mut out, f", 0\n  %{tag} = insertvalue {{ ptr, {integer} }} %{tag}.0, {integer} {count}, 1\n")
        },
        FatPtrConversion.ArrayValue(arr_ty, count) => {
            append_format(mut allocas, f"  %{tag}.arr = alloca ")
            append_data_type(mut allocas, program, arr_ty)
            allocas.push_str("\n")
            out.push_str("  store ")
            append_data_type(mut out, program, arr_ty)
            out.push_str(" ")
            append_value(mut out, value)
            append_format(mut out, f", ptr %{tag}.arr\n  %{tag}.0 = insertvalue {{ ptr, {integer} }} zeroinitializer, ptr %{tag}.arr, 0\n  %{tag} = insertvalue {{ ptr, {integer} }} %{tag}.0, {integer} {count}, 1\n")
        }
    }
}

fn storage_type(read program: Program, read function: Function, read block: Block, index: usize): DataType {
    let count = block.parameters.len()
    if index < count {
        let present(ty) = store_pointee_type(program, block.parameters[index]) else {
            return DataType.from_scalar(Scalar.Unit)
        }
        return ty
    }
    let instruction = index - count
    if instruction >= block.instructions.len() { return DataType.from_scalar(Scalar.Unit) }
    match read block.instructions[instruction].operation {
        Operation.LocalStorage(value, _) => value,
        Operation.ConstructStorage(id, _) => program.types.product_data(id),
        Operation.BorrowOwned(root, _) => {
            if root >= function.owned.len() { return DataType.from_scalar(Scalar.Unit) }
            function.owned[root].value_type
        },
        Operation.BorrowOptionalField(id, member, _) => {
            let present(payload) = program.types.optional_payload_of(product_field_type(program, id, member)) else {
                return DataType.from_scalar(Scalar.Unit)
            }
            program.types.copy_value_type(payload)
        },
        Operation.ReadResultField(id, member) => product_field_type(program, id, member),
        Operation.Parameter(parameter) => {
            if parameter >= function.parameters.len() { return DataType.from_scalar(Scalar.Unit) }
            let present(st) = store_pointee_type(program, function.parameters[parameter]) else {
                return DataType.from_scalar(Scalar.Unit)
            }
            st
        },
        Operation.BlackBox(ty, _) => {
            let present(st) = store_pointee_type(program, ty) else { return DataType.from_scalar(Scalar.Unit) }
            st
        },
        Operation.Call(target, _) | Operation.CallWithArrays(target, _, _) => {
            let present(callee) = lookup_function(program, target) else {
                return DataType.from_scalar(Scalar.Unit)
            }
            let present(st) = store_pointee_type(program, callee.result) else {
                return DataType.from_scalar(Scalar.Unit)
            }
            st
        },
        Operation.StaticAddress(id) => {
            if id.index >= program.statics.len() { return DataType.from_scalar(Scalar.Unit) }
            match program.statics[id.index].initializer {
                nylon_types.StaticInitializer.Scalar(scalar, _) | nylon_types.StaticInitializer.MutableScalar(scalar, _) => DataType.from_scalar(scalar),
                nylon_types.StaticInitializer.EmptyOptionalCell(id) => program.types.find_optional_data(nylon_types.CopyPayload.Product(id)).or(DataType.from_scalar(Scalar.Unit)),
                nylon_types.StaticInitializer.AtomicNull(_) | nylon_types.StaticInitializer.AtomicAddress(_, _) | nylon_types.StaticInitializer.AtomicRelocation(_, _) => DataType.from_scalar(Scalar.Unit),
                nylon_types.StaticInitializer.Aggregate(ty) => ty
            }
        },
        Operation.ProjectStorage(id, member, _) => product_field_type(program, id, member),
        Operation.ProjectOptionalField(payload_prod, _, _, _) => program.types.find_optional_data(nylon_types.CopyPayload.Product(payload_prod)).or_panic(),
        Operation.IndexArray(array, _, _, _) => DataType.from_scalar(array.element),
        Operation.SliceIndex(_, _, _, element, true) => element,
        Operation.Ext(ext) => {
            let dt = ext.decode_type()
            if let present(st) = store_pointee_type(program, dt) { st } else { dt }
        },
        _ => {
            // Any other value that is itself a place (a pointer loaded from a closure
            // environment field, a projected place, a loaded place) stores through its pointee.
            let present(st) = store_pointee_type(program, slot_data_type(program, function, block, index)) else {
                return DataType.from_scalar(Scalar.Unit)
            }
            st
        }
    }
}

fn append_function_result_type(mut out: String, read program: Program, read function: Function): Unit {
    if function.constructed_result(program.types).is_present() { out.push_str("void") }
    else { append_result_type(mut out, program, function.result, function.error) }
}

fn foreign_boundary(read function: Function): bool {
    if let present(symbol) = function.c_symbol.as_view() { !symbol.unwind } else { false }
}

fn foreign_aggregate(read program: Program, read function: Function): bool {
    function.c_symbol.is_present() &&
        (c_indirect_aggregate(program, function.result).is_present() || c_indirect_parameters(program, function))
}

fn append_result_slot(mut out: String, read program: Program, ty: DataType): Unit {
    out.push_str("ptr sret(")
    append_data_type(mut out, program, ty)
    out.push_str(") ")
}

fn append_native_parameters(mut out: String, read program: Program, read function: Function, foreign: bool = false): bool {
    var first = true
    let c_result = if foreign { c_indirect_aggregate(program, function.result) } else { none }
    if let present(ty) = c_result {
        append_result_slot(mut out, program, ty)
        out.push_str("%result.slot")
        first = false
    } else if let present(id) = function.constructed_result(program.types) {
        append_result_slot(mut out, program, program.types.product_data(id))
        out.push_str("%result.slot")
        first = false
    }
    for index in 0usize..function.parameters.len() {
        let parameter = function.parameters[index]
        if is_unit_type(parameter) { continue }
        if !first { out.push_str(", ") }
        first = false
        if foreign { append_c_parameter(mut out, program, parameter) }
        else { append_data_type(mut out, program, parameter) }
        append_format(mut out, f" %p{index}")
        // Array values are addresses inside a body; the by-value argument is spilled at entry.
        if !foreign && program.types.array_of(parameter).is_present() { out.push_str(".val") }
        else if foreign && c_indirect_aggregate(program, parameter).is_present() { out.push_str(".val") }
    }
    if foreign, let present(symbol) = function.c_symbol.as_view(), symbol.variadic {
        if !first { out.push_str(", ") }
        out.push_str("...")
        first = false
    }
    if function.track_caller {
        if !first { out.push_str(", ") }
        out.push_str("ptr %caller")
        return false
    }
    first
}

fn returns_construction(read program: Program, read function: Function, read block: Block, slot: usize): bool {
    if function.constructed_result(program.types).is_none() { return false }
    match read block.terminator {
        Terminator.Return(result) => result == slot,
        _ => false
    }
}

fn append_function<region r>(mut out: String, read program: Program, id: FunctionId,
    read function: Function, checks: OverflowChecks, mut callers: CallerArguments<region r>,
    mut cttz_widths: Set<u32>, mut rotate_widths: Set<u32>, mut float_casts: Set<(u32, u32)>, mut identities: Set<(usize, usize, usize)>, mut repeat_types: Set<u32>,
    mut array_copy: bool, mut atomic_load: bool, mut atomic_compare_exchange: bool,
    mut cell_replacements: Set<(usize, usize)>, mut opt_drops: Set<(u8, usize, usize)>,
    mut outcome_drop_keys: Set<(usize, usize, usize, usize, usize, usize)>, mut outcome_drops: List<nylon_types.OutcomeType>,
    mut store_drop_seen: Set<u32>, mut store_drops: List<nylon_types.TypeId>, sanitize: bool = false): (bool, bool, bool) throws EmitError {
    var storage = List<(usize, DataType)>()
    var storage_aligns = Map<usize, u64>()
    // Enums whose payloads pass through memory in this function; each gets one scratch slot.
    var enum_slots = List<EnumId>()
    var enum_seen = Set<(usize, usize)>()
    var array_storage = List<(usize, usize, usize, ProductId)>()
    var slice_storage = List<(usize, usize, nylon_types.SliceElement)>()
    var uses_overflow = false
    for root in 0usize..function.owned.len() {
        collect_store_drops(program, function.owned[root].value_type, mut store_drop_seen, mut store_drops)
    }
    let (blocks, arithmetic_panic, bounds_panic) = plan_blocks(function, checks)
    for block_id in 0usize..function.blocks.len() {
        if !blocks[block_id].reachable { continue }
        let block = read function.blocks[block_id]
        let instructions = read block.instructions
        let base = blocks[block_id].base
        if let Terminator.BranchVariant(eid, _, _, _, _) = block.terminator {
            if !enum_scalar_storage(program, eid) && enum_seen.insert((eid.module_index, eid.index)) { enum_slots.push(eid) }
        }
        for offset in 0usize..instructions.len() {
            match read instructions[offset].operation {
                Operation.ConstructVariant(eid, _, _) => {
                    if !enum_scalar_storage(program, eid) && enum_seen.insert((eid.module_index, eid.index)) { enum_slots.push(eid) }
                },
                Operation.AtomicLoad(_, _) => { atomic_load = true },
                Operation.AtomicCompareExchange(_, _, _, _, _) => { atomic_compare_exchange = true },
                Operation.ReplaceOptionalCell(id, _, _) => { let _ = cell_replacements.insert((id.module_index, id.index)) },
                Operation.StaticView(bytes, _) =>
                    append_byte_global(mut out, id, base + offset, bytes.as_slice()),
                Operation.EraseView(table, place) => {
                    let place_ty = slot_data_type(program, function, block, place)
                    // Ext(3) changes the place type but aliases the original thin pointer.
                    let payload = if let present(pointer) = program.types.pointer_of(place_ty) { program.types.pointee_value_type(pointer.pointee) }
                        else if let present((p, _)) = program.types.product_place(place_ty) { program.types.product_data(p) }
                        else if let present((s, _)) = program.types.scalar_place(place_ty) { DataType.from_scalar(s) }
                        else if let present(e) = program.types.read_enumeration_place(place_ty) { program.types.enumeration_data(e) }
                        else {
                            let sid = place_ty.id()
                            let cur = unwrap_store_wrapper(program, sid)
                            if let present((pointee, _)) = program.types.pointee_of(cur) { DataType.Store(pointee) }
                            else { DataType.Store(sid) }
                        }
                    collect_store_drops(program, payload, mut store_drop_seen, mut store_drops)
                    var cache = Map<(usize, usize, usize), (u64, u64)>()
                    let (size, alignment) = data_layout(program, payload, mut cache)
                    var tag = new()
                    let module_index = id.module_index
                    let function_index = id.index
                    let site = base + offset
                    append_format(mut tag, f"{module_index}.{function_index}.{site}")
                    append_erased_table(mut out, program, tag.as_text(), table, payload, nylon_ir.is_owned(program, payload), size, alignment)
                },
                Operation.TypeIdentity(identity) => {
                    if identities.insert(identity.key()) {
                        append_identity_symbol(mut out, identity)
                        out.push_str(" = private constant i8 0\n")
                    }
                },
                Operation.LocalStorage(value, _) => {
                    storage.push((base + offset, value))
                    if program.types.array_of(value).is_present() { array_copy = true }
                },
                Operation.BlackBox(value, _) => {
                    storage.push((base + offset, value))
                    if program.types.array_of(value).is_present() { array_copy = true }
                },
                Operation.ConstructStorage(id, _) => {
                    if !returns_construction(program, function, block, block.parameters.len() + offset) {
                        storage.push((base + offset, program.types.product_data(id)))
                    }
                    let present(item) = nylon_ir.nominal_product(program, id) else {
                        throw invalid_ir(instructions[offset].span)
                    }
                    for field in item.fields.as_slice() {
                        if program.types.array_of(field).is_present() { array_copy = true; break }
                    }
                },
                Operation.InitializeResultField(id, member, _) => {
                    if program.types.array_of(try require_product_field_type(program, id, member, instructions[offset].span)).is_present() {
                        array_copy = true
                    }
                },
                Operation.LoadField(id, member, _) => {
                    let field = try require_product_field_type(program, id, member, instructions[offset].span)
                    if program.types.array_of(field).is_present() {
                        storage.push((base + offset, field))
                        array_copy = true
                    }
                },
                Operation.LoadStorage(place) => {
                    let value = storage_type(program, function, function.blocks[block_id], place)
                    if program.types.array_of(value).is_present() {
                        storage.push((base + offset, value))
                        array_copy = true
                    }
                },
                Operation.StoreStorage(place, _) => {
                    if program.types.array_of(storage_type(program, function, function.blocks[block_id], place)).is_present() {
                        array_copy = true
                    }
                },
                Operation.ConstructArray(array, _) => storage.push((base + offset, try require_array(program, array, instructions[offset].span))),
                Operation.IntegerBigEndianBytes(scalar, _) => storage.push((base + offset,
                    try require_array(program, nylon_types.ScalarArray(Scalar.U8, (scalar.integer_width() / 8u32) as usize), instructions[offset].span))),
                Operation.RepeatArray(array, _) => {
                    storage.push((base + offset, try require_array(program, array, instructions[offset].span)))
                    if array.count != 0usize {
                        if repeat_types.insert(array.element as u32) { append_array_fill(mut out, array.element) }
                    }
                },
                Operation.StackSlice(_, element, operands) =>
                    array_storage.push((base + offset, 0usize, operands.len(), element)),
                Operation.SliceLiteral(element, operands) =>
                    slice_storage.push((base + offset, operands.len(), element)),
                Operation.Call(target, _) => {
                    if let present(callee) = lookup_function(program, target), let present(result) = callee.constructed_result(program.types) {
                        storage.push((base + offset, program.types.product_data(result)))
                    }
                },
                Operation.CallWithArrays(target, _, arrays) => {
                    if let present(callee) = lookup_function(program, target), let present(result) = callee.constructed_result(program.types) {
                        storage.push((base + offset, program.types.product_data(result)))
                    }
                    for array in arrays.as_slice() {
                        array_storage.push((base + offset, array.position, array.values.len(), array.element))
                    }
                },
                Operation.TrailingZeros(scalar, _) => {
                    if cttz_widths.insert(scalar.integer_width()) {
                        let ty = llvm_type(scalar)
                        append_format(mut out, f"declare {ty} @llvm.cttz.{ty}({ty}, i1 immarg)\n")
                    }
                },
                Operation.RotateRight(scalar, _, _) => {
                    if rotate_widths.insert(scalar.integer_width()) {
                        let ty = llvm_type(scalar)
                        append_format(mut out, f"declare {ty} @llvm.fshr.{ty}({ty}, {ty}, {ty})\n")
                    }
                },
                Operation.Ext(ext) => {
                    if (ext.kind == 5u8 || (ext.kind == 6u8 && ext.flags == 2u8)) && ext.a >= block.parameters.len() {
                        let ext_ty = ext.decode_type()
                        if let present(lay) = nylon_types.store.layout.object_layout(program.types, ext_ty.id()),
                            lay.alignment > 16u64 {
                            let target_idx = base + (ext.a - block.parameters.len())
                            let prev_align = if let present(cur) = storage_aligns.get(target_idx) { *cur } else { 0u64 }
                            if lay.alignment > prev_align {
                                let _ = storage_aligns.insert(target_idx, lay.alignment)
                            }
                        }
                    }
                    if ext.kind == 16u8 {
                        if rotate_widths.insert(ext.scalar.integer_width() + 1000u32) {
                            let ty = llvm_type(ext.scalar)
                            append_format(mut out, f"declare {ty} @llvm.fshl.{ty}({ty}, {ty}, {ty})\n")
                        }
                    } else if ext.kind == 15u8 {
                        let key = (ext.flags as u32 + 2u32) * 1000u32 + ext.scalar.integer_width()
                        if rotate_widths.insert(key) {
                            let ty = llvm_type(ext.scalar)
                            if ext.flags == 0u8 { append_format(mut out, f"declare {ty} @llvm.ctpop.{ty}({ty})\n") }
                            else if ext.flags == 1u8 { append_format(mut out, f"declare {ty} @llvm.ctlz.{ty}({ty}, i1 immarg)\n") }
                            else if ext.flags == 2u8 && ext.scalar.integer_width() > 8u32 { append_format(mut out, f"declare {ty} @llvm.bswap.{ty}({ty})\n") }
                            else if ext.flags == 3u8 { append_format(mut out, f"declare {ty} @llvm.bitreverse.{ty}({ty})\n") }
                        }
                    } else if ext.kind == 7u8 {
                        if ext.flags == 2u8 {
                            if rotate_widths.insert(9998u32) {
                                out.push_str("declare void @llvm.memset.p0.i64(ptr, i8, i64, i1 immarg)\n")
                            }
                        } else if ext.flags != 0u8 {
                            if rotate_widths.insert(9999u32) {
                                out.push_str("declare void @llvm.memmove.p0.p0.i64(ptr, ptr, i64, i1 immarg)\n")
                            }
                        } else { array_copy = true }
                    } else if ext.kind >= 9u8 && ext.kind <= 14u8 {
                        if ext.scalar.is_signed() && (ext.kind == 12u8 || ext.kind == 13u8) {
                            let key = (if ext.kind == 12u8 { 10000u32 } else { 20000u32 }) + ext.scalar.integer_width()
                            if rotate_widths.insert(key) {
                                let ty = llvm_type(ext.scalar)
                                let name = if ext.kind == 12u8 { "sadd.sat" } else { "ssub.sat" }
                                append_format(mut out, f"declare {ty} @llvm.{name}.{ty}({ty}, {ty})\n")
                            }
                        } else {
                            uses_overflow = true
                        }
                    } else if ext.kind == 19u8 {
                        let target_ty = ext.decode_type()
                        collect_store_drops(program, target_ty, mut store_drop_seen, mut store_drops)
                        if let present(payload) = program.types.optional_payload_of(target_ty), nylon_ir.is_owned(program, program.types.copy_value_type(payload)) {
                            match payload {
                                nylon_types.CopyPayload.Product(pid) => { let _ = opt_drops.insert((0u8, pid.module_index, pid.index)) },
                                nylon_types.CopyPayload.Enumeration(eid) => { let _ = opt_drops.insert((1u8, eid.module_index, eid.index)) },
                                nylon_types.CopyPayload.Store(tid) => { let _ = opt_drops.insert((2u8, 0usize, tid.index as usize)) },
                                _ => {}
                            }
                        } else if let present(outcome) = program.types.outcome_of(target_ty), nylon_ir.is_owned(program, target_ty) {
                            for arm_ty in [program.types.effect_value_type(outcome.ok), program.types.effect_value_type(outcome.err)] {
                                if let present(payload) = program.types.optional_payload_of(arm_ty), nylon_ir.is_owned(program, program.types.copy_value_type(payload)) {
                                    match payload {
                                        nylon_types.CopyPayload.Product(pid) => { let _ = opt_drops.insert((0u8, pid.module_index, pid.index)) },
                                        nylon_types.CopyPayload.Enumeration(eid) => { let _ = opt_drops.insert((1u8, eid.module_index, eid.index)) },
                                        nylon_types.CopyPayload.Store(tid) => { let _ = opt_drops.insert((2u8, 0usize, tid.index as usize)) },
                                        _ => {}
                                    }
                                }
                            }
                            let (ok_t, ok_a, ok_b) = outcome.ok.identity_key()
                            let (err_t, err_a, err_b) = outcome.err.identity_key()
                            if outcome_drop_keys.insert((ok_t, ok_a, ok_b, err_t, err_a, err_b)) {
                                outcome_drops.push(outcome)
                            }
                        }
                    } else if ext.kind == 42u8 {
                        if let present(src_sc) = data_scalar(slot_data_type(program, function, block, ext.a)),
                            src_sc.is_float(),
                            let present(dst_payload) = program.types.optional_payload_of(ext.decode_type()),
                            let present(dst_sc) = data_scalar(program.types.copy_value_type(dst_payload)) {
                            let from = llvm_type(src_sc)
                            let src = llvm_float_name(src_sc)
                            let trunc_key = if src_sc.is(Scalar.F32) { 30001u32 } else { 30002u32 }
                            if rotate_widths.insert(trunc_key) {
                                append_format(mut out, f"declare {from} @llvm.trunc.{src}({from})\n")
                            }
                            let key = (src_sc as u32, dst_sc.integer_width() * 2u32 + (dst_sc.is_signed() as u32))
                            if float_casts.insert(key) {
                                let to = llvm_type(dst_sc)
                                let kind = if dst_sc.is_signed() { "si" } else { "ui" }
                                append_format(mut out, f"declare {to} @llvm.fpto{kind}.sat.{to}.{src}({from})\n")
                            }
                        }
                    } else if ext.kind == 43u8 {
                        let key = if ext.scalar.is(Scalar.F32) { 30003u32 } else { 30004u32 }
                        if rotate_widths.insert(key) {
                            let ty = llvm_type(ext.scalar)
                            let name = llvm_float_name(ext.scalar)
                            append_format(mut out, f"declare {ty} @llvm.fma.{name}({ty}, {ty}, {ty})\n")
                        }
                    } else if ext.kind == 44u8 {
                        if let present(sc) = data_scalar(slot_data_type(program, function, block, ext.a)), sc.is_float() {
                            let is_f32 = sc.is(Scalar.F32)
                            let ty = llvm_type(sc)
                            let fname = llvm_float_name(sc)
                            let sfx = if is_f32 { "f" } else { "" }
                            let fbit: u32 = if is_f32 { 0u32 } else { 1u32 }
                            let f = ext.flags
                            if f == 11u8 || f == 34u8 || f == 48u8 {
                                let tkey = if is_f32 { 30001u32 } else { 30002u32 }
                                if rotate_widths.insert(tkey) {
                                    append_format(mut out, f"declare {ty} @llvm.trunc.{fname}({ty})\n")
                                }
                            } else if f == 7u8 || f == 49u8 || (f == 50u8 && !is_f32) {
                                if rotate_widths.insert(40000u32 + fbit) {
                                    append_format(mut out, f"declare {ty} @llvm.fabs.{fname}({ty})\n")
                                }
                            } else if f == 36u8 || f == 41u8 {
                                if rotate_widths.insert(40082u32 + fbit) {
                                    append_format(mut out, f"declare {ty} @llvm.copysign.{fname}({ty}, {ty})\n")
                                }
                            } else if f == 18u8 || f == 43u8 {
                                if rotate_widths.insert(40020u32 + fbit) {
                                    append_format(mut out, f"declare {ty} @llvm.log.{fname}({ty})\n")
                                }
                            } else if f >= 8u8 && f <= 20u8 {
                                let (id, iname) = match f {
                                    8u8 => (1u32, "sqrt"),
                                    9u8 => (2u32, "floor"),
                                    10u8 => (3u32, "ceil"),
                                    12u8 => (4u32, "round"),
                                    13u8 => (5u32, "roundeven"),
                                    14u8 => (6u32, "sin"),
                                    15u8 => (7u32, "cos"),
                                    16u8 => (8u32, "exp"),
                                    17u8 => (9u32, "exp2"),
                                    19u8 => (11u32, "log2"),
                                    _ => (12u32, "log10")
                                }
                                if rotate_widths.insert(40000u32 + id * 2u32 + fbit) {
                                    append_format(mut out, f"declare {ty} @llvm.{iname}.{fname}({ty})\n")
                                }
                            } else if f >= 21u8 && f <= 33u8 {
                                let cname = match f {
                                    21u8 => "tan",
                                    22u8 => "asin",
                                    23u8 => "acos",
                                    24u8 => "atan",
                                    25u8 => "sinh",
                                    26u8 => "cosh",
                                    27u8 => "tanh",
                                    28u8 => "asinh",
                                    29u8 => "acosh",
                                    30u8 => "atanh",
                                    31u8 => "expm1",
                                    32u8 => "log1p",
                                    _ => "cbrt"
                                }
                                if rotate_widths.insert(40000u32 + (f as u32) * 2u32 + fbit) {
                                    append_format(mut out, f"declare {ty} @{cname}{sfx}({ty})\n")
                                }
                            } else if f == 42u8 || f == 46u8 || f == 47u8 {
                                let iname = if f == 42u8 { "pow" } else if f == 46u8 { "minnum" } else { "maxnum" }
                                if rotate_widths.insert(40000u32 + (f as u32) * 2u32 + fbit) {
                                    append_format(mut out, f"declare {ty} @llvm.{iname}.{fname}({ty}, {ty})\n")
                                }
                            } else if f == 44u8 || f == 45u8 {
                                let cname = if f == 44u8 { "atan2" } else { "hypot" }
                                if rotate_widths.insert(40000u32 + (f as u32) * 2u32 + fbit) {
                                    append_format(mut out, f"declare {ty} @{cname}{sfx}({ty}, {ty})\n")
                                }
                            } else if f == 51u8 {
                                if rotate_widths.insert(40102u32 + fbit) {
                                    append_format(mut out, f"declare {ty} @llvm.powi.{fname}.i32({ty}, i32)\n")
                                }
                            }
                        }
                    } else if ext.kind == 45u8 {
                        if ext.flags == 0u8, let present(sc) = data_scalar(ext.decode_type()) {
                            let width = if sc.is_float() { sc.float_width() } else { sc.integer_width() }
                            if width > 8u32 && rotate_widths.insert(4000u32 + width) {
                                let ity = if width == 16u32 { "i16" } else if width == 32u32 { "i32" } else if width == 64u32 { "i64" } else { "i128" }
                                append_format(mut out, f"declare {ity} @llvm.bswap.{ity}({ity})\n")
                            }
                        }
                    }
                },
                Operation.Cast(source, target, _) => {
                    if source.is_float() && !target.is_float() {
                        // Pointer-sized integers share an LLVM intrinsic with the corresponding fixed width.
                        let key = (source as u32, target.integer_width() * 2u32 + (target.is_signed() as u32))
                        if float_casts.insert(key) {
                            let from = llvm_type(source)
                            let to = llvm_type(target)
                            let src = llvm_float_name(source)
                            let kind = if target.is_signed() { "si" } else { "ui" }
                            append_format(mut out, f"declare {to} @llvm.fpto{kind}.sat.{to}.{src}({from})\n")
                        }
                    }
                },
                _ => {}
            }
        }
    }
    let owned = !function.owned.is_empty() || foreign_boundary(function) || foreign_aggregate(program, function)
    if owned { try append_owned_wrapper(mut out, program, id, function) }
    let first = append_definition(mut out, program, id, function, owned)
    if owned {
        if !first { out.push_str(", ") }
        out.push_str("ptr %frame")
    }
    out.push_str(") uwtable")
    if is_never_type(function.result) && function.error.is_none() { out.push_str(" noreturn") }
    match function.inline_hint {
        InlineHint.Default => (),
        InlineHint.Hint => out.push_str(" inlinehint"),
        InlineHint.Always => out.push_str(" alwaysinline"),
        InlineHint.Never => out.push_str(" noinline")
    }
    out.push_str(" {\n")
    var can_abort = false
    var entry_allocas = new()
    var body_out = new()
    for block_id in 0usize..function.blocks.len() {
        let info = read blocks[block_id]
        if !info.reachable { continue }
        let block = read function.blocks[block_id]
        if block_id == 0usize {
            append_format(mut out, f"b{block_id}:\n")
            for parameter_index in 0usize..function.parameters.len() {
                let parameter = function.parameters[parameter_index]
                if program.types.array_of(parameter).is_none() { continue }
                append_format(mut out, f"  %p{parameter_index} = alloca ")
                append_data_type(mut out, program, parameter)
                out.push_str("\n  store ")
                append_data_type(mut out, program, parameter)
                append_format(mut out, f" %p{parameter_index}.val, ptr %p{parameter_index}\n")
            }
            if owned { append_root_addresses(mut out, id, function) }
            for (index, position, count, element) in array_storage.as_slice() {
                append_format(mut out, f"  %array.{index}.{position} = alloca ")
                append_product_array_type(mut out, count, element)
                out.push_str("\n")
            }
            for (index, count, element) in slice_storage.as_slice() {
                let alloc_count = if count == 0usize { 1usize } else { count }
                append_format(mut out, f"  %sarray.{index} = alloca [{alloc_count} x ")
                append_data_type(mut out, program, program.types.slice_element_value_type(element))
                out.push_str("]\n")
            }
            for (index, value) in storage.as_slice() {
                append_format(mut out, f"  %v{index} = alloca ")
                append_data_type(mut out, program, value)
                if let present(align) = storage_aligns.get(index) {
                    append_format(mut out, f", align {*align}")
                }
                out.push_str("\n")
            }
            for eid in enum_slots.as_slice() {
                let owner = eid.module_index
                let item_index = eid.index
                append_format(mut out, f"  %enum.tmp.{owner}.{item_index} = alloca ")
                append_enum_type(mut out, eid)
                out.push_str("\n")
            }
        } else {
            append_format(mut body_out, f"b{block_id}:\n")
        }
        try append_phis(mut body_out, program, function, blocks, block_id)
        try append_instructions(mut body_out, mut entry_allocas, program, id, function, block, block_id, info.base, checks, mut callers, sanitize)
        match read block.terminator {
            Terminator.Return(returned) => {
                let _ = try check_product_to_fat_ptr(program, function, block, function.result, returned, block.span)
            },
            _ => {}
        }
        try append_terminator(mut body_out, mut entry_allocas, program, function, block, block_id, info.base, mut callers)
        match read block.terminator {
            Terminator.Abort => {
                let assembly_noreturn = if block.instructions.is_empty() { false } else {
                    match read block.instructions[block.instructions.len() - 1usize].operation {
                        Operation.InlineAssembly(assembly) => assembly.options.noreturn,
                        _ => false
                    }
                }
                if !assembly_noreturn { can_abort = true }
            },
            _ => {}
        }
    }
    out.push_str(entry_allocas.as_text())
    out.push_str(body_out.as_text())
    if arithmetic_panic {
        out.push_str("panic:\n  call void @nylon_rt_panic(i32 1)\n  unreachable\n")
    }
    if bounds_panic {
        out.push_str("bounds:\n  call void @nylon_rt_panic(i32 2)\n  unreachable\n")
    }
    out.push_str("}\n\n")
    (arithmetic_panic || bounds_panic, uses_overflow, can_abort)
}

fn append_byte_global(mut out: String, function: FunctionId, index: usize, read bytes: [u8]): Unit {
    let module_index = function.module_index
    let function_index = function.index
    let length = bytes.len()
    append_format(mut out, f"@nylon.bytes.{module_index}.{function_index}.{index} = private constant [{length} x i8] ")
    append_byte_initializer(mut out, bytes)
}

fn append_array_global(mut out: String, index: usize, read array: nylon_ir.StaticArray): Unit {
    let elements = array.values.as_slice()
    let length = elements.len()
    let ty = llvm_type(array.element)
    append_format(mut out, f"@nylon.array.{index} = private ")
    if !array.static_storage { out.push_str("unnamed_addr ") }
    append_format(mut out, f"constant [{length} x {ty}] ")
    if elements.is_empty() {
        out.push_str("zeroinitializer\n")
        return
    }
    out.push('[')
    for position in 0usize..length {
        if position != 0usize { out.push_str(", ") }
        let bits = elements[position]
        if array.element.is_float() {
            append_format(mut out, f"{ty} ")
            append_float_constant(mut out, array.element, bits)
        } else {
            append_format(mut out, f"{ty} {bits}")
        }
    }
    out.push_str("]\n")
}

fn append_array_fill(mut out: String, element: Scalar): Unit {
    let ty = llvm_type(element)
    let id = element as u32
    append_format(mut out, f"define internal void @nylon.array.fill.{id}(ptr %base, i64 %count, {ty} %value) alwaysinline {{\n")
    out.push_str("entry:\n  br label %loop\nloop:\n  %i = phi i64 [ 0, %entry ], [ %next, %loop ]\n")
    append_format(mut out, f"  %slot = getelementptr inbounds {ty}, ptr %base, i64 %i\n  store {ty} %value, ptr %slot\n")
    out.push_str("  %next = add i64 %i, 1\n  %done = icmp eq i64 %next, %count\n  br i1 %done, label %exit, label %loop\nexit:\n  ret void\n}\n")
}

fn append_array_copy(mut out: String, target: Value, source: Value, bytes: u64): Unit {
    if bytes == 0u64 { return }
    out.push_str("  call void @llvm.memcpy.p0.p0.i64(ptr ")
    append_value(mut out, target)
    out.push_str(", ptr ")
    append_value(mut out, source)
    append_format(mut out, f", i64 {bytes}, i1 false)\n")
}

fn append_byte_initializer(mut out: String, read bytes: [u8]): Unit {
    if bytes.is_empty() {
        out.push_str("zeroinitializer\n")
    } else {
        out.push_str("c\"")
        for byte in bytes { append_hex_byte(mut out, byte) }
        out.push_str("\"\n")
    }
}

fn append_hex_byte(mut out: String, byte: u8): Unit {
    let hex = ['0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'A', 'B', 'C', 'D', 'E', 'F']
    out.push('\\')
    out.push(hex[(byte >> 4u8) as usize])
    out.push(hex[(byte & 15u8) as usize])
}

fn append_assembly_type(mut out: String, read assembly: Assembly): Unit {
    let count = assembly.outputs.len()
    if count == 0usize { out.push_str("void"); return }
    if count != 1usize { out.push_str("{ ") }
    for output in 0usize..count {
        if output != 0usize { out.push_str(", ") }
        out.push_str(llvm_type(assembly.outputs[output].0))
    }
    if count != 1usize { out.push_str(" }") }
}

fn append_assembly_constraint(mut out: String, register: AssemblyRegister, target: nylon_types.target.Target): Unit {
    if target.is_aarch64() {
        match register {
            AssemblyRegister.Aarch64General(index) => {
                if index == 255u8 { out.push('r') } else { append_format(mut out, f"{{x{index}}}") }
            },
            AssemblyRegister.Aarch64Vector(index) => {
                if index == 255u8 { out.push('w') } else { append_format(mut out, f"{{v{index}}}") }
            },
            _ => out.push(if register.is_vector() { 'w' } else { 'r' })
        }
    } else { out.push(if register.is_vector() { 'x' } else { 'r' }) }
}

fn append_assembly(mut out: String, read program: Program, read block: Block, block_id: usize, base: usize, index: usize,
    read assembly: Assembly): Unit {
    let target = program.types.target()
    let count = assembly.outputs.len()
    if count == 0usize { out.push_str("  call ") }
    else { append_format(mut out, f"  %v{index} = call ") }
    append_assembly_type(mut out, assembly)
    out.push_str(" asm ")
    if !assembly.options.pure { out.push_str("sideeffect ") }
    if !assembly.options.nostack { out.push_str("alignstack ") }
    if !target.is_aarch64() && !assembly.options.att_syntax { out.push_str("inteldialect ") }
    out.push_str("\"")
    for piece in assembly.template.as_slice() {
        match piece {
            AssemblyPiece.Byte(byte) => {
                if byte == b'$' { out.push_str("$$") } else { append_hex_byte(mut out, byte) }
            },
            AssemblyPiece.Operand(operand, modifier) => {
                let (constraint, vector, scalar) = match operand {
                    AssemblyOperand.Input(input) => (count + input, assembly.inputs[input].2.is_vector(), assembly.inputs[input].1),
                    AssemblyOperand.Output(output) => (output, assembly.outputs[output].1.is_vector(), assembly.outputs[output].0)
                }
                out.push_str("${")
                append_format(mut out, f"{constraint}")
                if vector && !target.is_aarch64() { out.push_str(":x}") }
                else if target.is_aarch64() && modifier != 0u8 {
                    out.push(':')
                    out.push(modifier as char)
                    out.push('}')
                }
                else if modifier == b'e' { out.push_str(":k}") }
                else if modifier != 0u8 {
                    out.push(':')
                    out.push(modifier as char)
                    out.push('}')
                } else if target.is_aarch64() {
                    if !vector && (scalar.integer_width() == 32u32 || scalar.is(Scalar.Char)) { out.push_str(":w}") }
                    else if !vector && scalar.integer_width() == 64u32 { out.push_str(":x}") }
                    else { out.push('}') }
                } else if scalar.integer_width() == 8u32 || scalar.is(Scalar.Bool) { out.push_str(":b}") }
                else if scalar.integer_width() == 16u32 { out.push_str(":w}") }
                else if scalar.integer_width() == 32u32 || scalar.is(Scalar.Char) { out.push_str(":k}") }
                else { out.push_str(":q}") }
            }
        }
    }
    out.push_str("\", \"")
    var early = List<bool>()
    early.resize(count, false)
    for (_, _, _, target) in assembly.inputs.as_slice() {
        if let present(output) = target { early[output] = true }
    }
    for output in 0usize..count {
        if output != 0usize { out.push(',') }
        out.push('=')
        if early[output] { out.push('&') }
        append_assembly_constraint(mut out, assembly.outputs[output].1, target)
    }
    var constrained = count != 0usize
    for (_, _, register, tied) in assembly.inputs.as_slice() {
        if constrained { out.push(',') }
        constrained = true
        if let present(output) = tied { append_format(mut out, f"{output}") }
        else { append_assembly_constraint(mut out, register, target) }
    }
    if !assembly.options.preserves_flags {
        if constrained { out.push(',') }
        if target.is_aarch64() { out.push_str("~{cc}") }
        else { out.push_str("~{dirflag},~{fpsr},~{flags}") }
        constrained = true
    }
    if !assembly.options.nomem {
        if constrained { out.push(',') }
        out.push_str("~{memory}")
    }
    out.push_str("\"(")
    for input in 0usize..assembly.inputs.len() {
        let (slot, scalar, _, _) = assembly.inputs[input]
        if input != 0usize { out.push_str(", ") }
        out.push_str(llvm_type(scalar))
        out.push(' ')
        append_value(mut out, value_at(program, block, block_id, base, slot))
    }
    out.push_str(")")
    if assembly.options.noreturn { out.push_str(" noreturn nounwind") } else { out.push_str(" nounwind") }
    if assembly.options.nomem { out.push_str(" memory(none)") }
    else if assembly.options.readonly { out.push_str(" memory(read)") }
    out.push('\n')
}

pub fn atomic_scalar_bits(sc: Scalar): u32? {
    if sc.is(Scalar.Bool) { return present(8u32) }
    if sc.is(Scalar.Usize) || sc.is(Scalar.Isize) { return present(hosted_target().pointer_bits) }
    let w = sc.integer_width()
    if w == 8u32 || w == 16u32 || w == 32u32 || w == 64u32 { present(w) } else { none }
}

fn scalar_atomic_bit(bits: u32): u8 {
    if bits == 8u32 { 1u8 } else if bits == 16u32 { 2u8 } else if bits == 32u32 { 4u8 } else if bits == 64u32 { 8u8 } else { 0u8 }
}

fn append_scalar_atomic_load(mut out: String, bits: u32): Unit {
    let align = bits / 8u32
    append_format(mut out, f"define private i{bits} @nylon.atomic.load.i{bits}(ptr %address, i32 %order) uwtable {{\nentry:\n")
    out.push_str("  switch i32 %order, label %invalid [i32 0, label %relaxed i32 2, label %acquire i32 4, label %seqcst]\n")
    append_format(mut out, f"relaxed:\n  %r = load atomic i{bits}, ptr %address monotonic, align {align}\n  ret i{bits} %r\n")
    append_format(mut out, f"acquire:\n  %a = load atomic i{bits}, ptr %address acquire, align {align}\n  ret i{bits} %a\n")
    append_format(mut out, f"seqcst:\n  %s = load atomic i{bits}, ptr %address seq_cst, align {align}\n  ret i{bits} %s\n")
    out.push_str("invalid:\n  call void @nylon_rt_panic(i32 1)\n  unreachable\n}\n\n")
}

fn append_scalar_atomic_store(mut out: String, bits: u32): Unit {
    let align = bits / 8u32
    append_format(mut out, f"define private void @nylon.atomic.store.i{bits}(ptr %address, i{bits} %value, i32 %order) uwtable {{\nentry:\n")
    out.push_str("  switch i32 %order, label %invalid [i32 0, label %relaxed i32 1, label %release i32 4, label %seqcst]\n")
    append_format(mut out, f"relaxed:\n  store atomic i{bits} %value, ptr %address monotonic, align {align}\n  ret void\n")
    append_format(mut out, f"release:\n  store atomic i{bits} %value, ptr %address release, align {align}\n  ret void\n")
    append_format(mut out, f"seqcst:\n  store atomic i{bits} %value, ptr %address seq_cst, align {align}\n  ret void\n")
    out.push_str("invalid:\n  call void @nylon_rt_panic(i32 1)\n  unreachable\n}\n\n")
}

fn append_scalar_atomic_rmw(mut out: String, op_name: read Text, bits: u32): Unit {
    let align = bits / 8u32
    append_format(mut out, f"define private i{bits} @nylon.atomic.rmw.{op_name}.i{bits}(ptr %address, i{bits} %value, i32 %order) uwtable {{\nentry:\n")
    out.push_str("  switch i32 %order, label %invalid [i32 0, label %relaxed i32 1, label %release i32 2, label %acquire i32 3, label %acqrel i32 4, label %seqcst]\n")
    append_format(mut out, f"relaxed:\n  %r = atomicrmw {op_name} ptr %address, i{bits} %value monotonic, align {align}\n  ret i{bits} %r\n")
    append_format(mut out, f"release:\n  %l = atomicrmw {op_name} ptr %address, i{bits} %value release, align {align}\n  ret i{bits} %l\n")
    append_format(mut out, f"acquire:\n  %a = atomicrmw {op_name} ptr %address, i{bits} %value acquire, align {align}\n  ret i{bits} %a\n")
    append_format(mut out, f"acqrel:\n  %ar = atomicrmw {op_name} ptr %address, i{bits} %value acq_rel, align {align}\n  ret i{bits} %ar\n")
    append_format(mut out, f"seqcst:\n  %s = atomicrmw {op_name} ptr %address, i{bits} %value seq_cst, align {align}\n  ret i{bits} %s\n")
    out.push_str("invalid:\n  call void @nylon_rt_panic(i32 1)\n  unreachable\n}\n\n")
}

fn append_scalar_atomic_compare_exchange(mut out: String, bits: u32): Unit {
    let align = bits / 8u32
    let success_orders = [nylon_types.AtomicOrdering.Relaxed, nylon_types.AtomicOrdering.Release,
        nylon_types.AtomicOrdering.Acquire, nylon_types.AtomicOrdering.AcqRel, nylon_types.AtomicOrdering.SeqCst]
    let failure_orders = [nylon_types.AtomicOrdering.Relaxed, nylon_types.AtomicOrdering.Acquire, nylon_types.AtomicOrdering.SeqCst]
    append_format(mut out, f"define private {{ i1, i{bits}, i{bits} }} @nylon.atomic.cmpxchg.i{bits}(ptr %address, i{bits} %expected, i{bits} %desired, i32 %success, i32 %failure) uwtable {{\nentry:\n")
    out.push_str("  %success.valid = icmp ult i32 %success, 5\n  %failure.valid = icmp ult i32 %failure, 5\n")
    out.push_str("  %valid = and i1 %success.valid, %failure.valid\n  br i1 %valid, label %dispatch, label %invalid\n")
    out.push_str("dispatch:\n  %row = mul i32 %success, 5\n  %key = add i32 %row, %failure\n  switch i32 %key, label %invalid [\n")
    for on_success in success_orders {
        for on_failure in failure_orders {
            let key = (on_success as u32) * 5u32 + (on_failure as u32)
            append_format(mut out, f"    i32 {key}, label %order{key}\n")
        }
    }
    out.push_str("  ]\n")
    for on_success in success_orders {
        for on_failure in failure_orders {
            let key = (on_success as u32) * 5u32 + (on_failure as u32)
            let joined = match (on_success, on_failure) {
                (_, nylon_types.AtomicOrdering.SeqCst) => nylon_types.AtomicOrdering.SeqCst,
                (nylon_types.AtomicOrdering.Relaxed, nylon_types.AtomicOrdering.Acquire) => nylon_types.AtomicOrdering.Acquire,
                (nylon_types.AtomicOrdering.Release, nylon_types.AtomicOrdering.Acquire) => nylon_types.AtomicOrdering.AcqRel,
                _ => on_success
            }
            let success_name = atomic_order_name(joined)
            let failure_name = atomic_order_name(on_failure)
            append_format(mut out, f"order{key}:\n  %pair{key} = cmpxchg ptr %address, i{bits} %expected, i{bits} %desired {success_name} {failure_name}, align {align}\n  br label %done\n")
        }
    }
    append_format(mut out, f"done:\n  %pair = phi {{ i{bits}, i1 }} ")
    var first = true
    for on_success in success_orders {
        for on_failure in failure_orders {
            if !first { out.push_str(", ") }
            first = false
            let key = (on_success as u32) * 5u32 + (on_failure as u32)
            append_format(mut out, f"[ %pair{key}, %order{key} ]")
        }
    }
    append_format(mut out, f"\n  %old = extractvalue {{ i{bits}, i1 }} %pair, 0\n  %matched = extractvalue {{ i{bits}, i1 }} %pair, 1\n")
    append_format(mut out, f"  %failed = xor i1 %matched, true\n  %tag = insertvalue {{ i1, i{bits}, i{bits} }} poison, i1 %failed, 0\n")
    append_format(mut out, f"  %ok = insertvalue {{ i1, i{bits}, i{bits} }} %tag, i{bits} %old, 1\n  %result = insertvalue {{ i1, i{bits}, i{bits} }} %ok, i{bits} %old, 2\n")
    append_format(mut out, f"  ret {{ i1, i{bits}, i{bits} }} %result\ninvalid:\n  call void @nylon_rt_panic(i32 1)\n  unreachable\n}}\n\n")
}

fn append_atomic_fence(mut out: String): Unit {
    out.push_str("define private void @nylon.atomic.fence(i32 %order) uwtable {\nentry:\n")
    out.push_str("  switch i32 %order, label %invalid [i32 1, label %release i32 2, label %acquire i32 3, label %acqrel i32 4, label %seqcst]\n")
    out.push_str("release:\n  fence release\n  ret void\n")
    out.push_str("acquire:\n  fence acquire\n  ret void\n")
    out.push_str("acqrel:\n  fence acq_rel\n  ret void\n")
    out.push_str("seqcst:\n  fence seq_cst\n  ret void\n")
    out.push_str("invalid:\n  call void @nylon_rt_panic(i32 1)\n  unreachable\n}\n\n")
}

fn append_pointer_atomic(mut out: String, flag: u8): Unit {
    let operation = if flag == 1u8 { "store" } else if flag == 2u8 { "swap" } else if flag == 3u8 { "and" } else if flag == 4u8 { "or" } else { "xor" }
    let ty = if flag == 1u8 { "void" } else { "ptr" }
    let target = hosted_target()
    let integer = llvm_pointer_type(target.pointer_bits)
    let alignment = target.pointer_alignment
    let value_ty = if flag <= 2u8 { "ptr" } else { integer }
    append_format(mut out, f"define private {ty} @nylon.atomic.pointer.{operation}(ptr %address, {value_ty} %value, i32 %order) uwtable {{\nentry:\n")
    out.push_str("  switch i32 %order, label %invalid [ i32 0, label %relaxed i32 1, label %release i32 2, label %acquire i32 3, label %acqrel i32 4, label %seqcst ]\ninvalid:\n  call void @nylon_rt_panic(i32 1)\n  unreachable\n")
    for code in 0u8..5u8 {
        let block_name = if code == 0u8 { "relaxed" } else if code == 1u8 { "release" } else if code == 2u8 { "acquire" } else if code == 3u8 { "acqrel" } else { "seqcst" }
        let order = if code == 0u8 { "monotonic" } else if code == 1u8 { "release" } else if code == 2u8 { "acquire" } else if code == 3u8 { "acq_rel" } else { "seq_cst" }
        append_format(mut out, f"{block_name}:\n")
        if flag == 1u8 {
            if code == 2u8 || code == 3u8 { out.push_str("  br label %invalid\n"); continue }
            append_format(mut out, f"  store atomic ptr %value, ptr %address {order}, align {alignment}\n  ret void\n")
        } else if flag == 2u8 {
            append_format(mut out, f"  %r{code} = atomicrmw xchg ptr %address, ptr %value {order}, align {alignment}\n  ret ptr %r{code}\n")
        } else {
            append_format(mut out, f"  %i{code} = atomicrmw {operation} ptr %address, {integer} %value {order}, align {alignment}\n  %p{code} = inttoptr {integer} %i{code} to ptr\n  ret ptr %p{code}\n")
        }
    }
    out.push_str("}\n")
}

fn atomic_order_name(order: nylon_types.AtomicOrdering): read Text from static {
    match order {
        nylon_types.AtomicOrdering.Relaxed => "monotonic",
        nylon_types.AtomicOrdering.Release => "release",
        nylon_types.AtomicOrdering.Acquire => "acquire",
        nylon_types.AtomicOrdering.AcqRel => "acq_rel",
        nylon_types.AtomicOrdering.SeqCst => "seq_cst"
    }
}

fn append_atomic_compare_exchange(mut out: String): Unit {
    let alignment = hosted_target().pointer_alignment
    let success_orders = [nylon_types.AtomicOrdering.Relaxed, nylon_types.AtomicOrdering.Release,
        nylon_types.AtomicOrdering.Acquire, nylon_types.AtomicOrdering.AcqRel, nylon_types.AtomicOrdering.SeqCst]
    let failure_orders = [nylon_types.AtomicOrdering.Relaxed, nylon_types.AtomicOrdering.Acquire, nylon_types.AtomicOrdering.SeqCst]
    out.push_str("define private { i1, ptr, ptr } @nylon.atomic.compare_exchange(ptr %address, ptr %expected, ptr %desired, i32 %success, i32 %failure) uwtable {\nentry:\n")
    out.push_str("  %success.valid = icmp ult i32 %success, 5\n  %failure.valid = icmp ult i32 %failure, 5\n")
    out.push_str("  %valid = and i1 %success.valid, %failure.valid\n  br i1 %valid, label %dispatch, label %invalid\n")
    out.push_str("dispatch:\n  %row = mul i32 %success, 5\n  %key = add i32 %row, %failure\n  switch i32 %key, label %invalid [\n")
    for on_success in success_orders {
        for on_failure in failure_orders {
            let key = (on_success as u32) * 5u32 + (on_failure as u32)
            append_format(mut out, f"    i32 {key}, label %order{key}\n")
        }
    }
    out.push_str("  ]\n")
    for on_success in success_orders {
        for on_failure in failure_orders {
            let key = (on_success as u32) * 5u32 + (on_failure as u32)
            let joined = match (on_success, on_failure) {
                (_, nylon_types.AtomicOrdering.SeqCst) => nylon_types.AtomicOrdering.SeqCst,
                (nylon_types.AtomicOrdering.Relaxed, nylon_types.AtomicOrdering.Acquire) => nylon_types.AtomicOrdering.Acquire,
                (nylon_types.AtomicOrdering.Release, nylon_types.AtomicOrdering.Acquire) => nylon_types.AtomicOrdering.AcqRel,
                _ => on_success
            }
            let success_name = atomic_order_name(joined)
            let failure_name = atomic_order_name(on_failure)
            append_format(mut out, f"order{key}:\n  %pair{key} = cmpxchg ptr %address, ptr %expected, ptr %desired {success_name} {failure_name}, align {alignment}\n  br label %done\n")
        }
    }
    out.push_str("done:\n  %pair = phi { ptr, i1 } ")
    var first = true
    for on_success in success_orders {
        for on_failure in failure_orders {
            if !first { out.push_str(", ") }
            first = false
            let key = (on_success as u32) * 5u32 + (on_failure as u32)
            append_format(mut out, f"[ %pair{key}, %order{key} ]")
        }
    }
    out.push_str("\n  %old = extractvalue { ptr, i1 } %pair, 0\n  %matched = extractvalue { ptr, i1 } %pair, 1\n")
    out.push_str("  %failed = xor i1 %matched, true\n  %tag = insertvalue { i1, ptr, ptr } poison, i1 %failed, 0\n")
    out.push_str("  %ok = insertvalue { i1, ptr, ptr } %tag, ptr %old, 1\n  %result = insertvalue { i1, ptr, ptr } %ok, ptr %old, 2\n")
    out.push_str("  ret { i1, ptr, ptr } %result\ninvalid:\n  call void @nylon_rt_panic(i32 1)\n  unreachable\n}\n\n")
}

fn report_emit_error(module_index: usize, index: usize, error: EmitError): Unit {
    // Opt-in, so ordinary diagnostics stay unchanged: set NYLON_LOWERING_NOTES.
    if std.env.var_os(std.ffi.os_str_from_text("NYLON_LOWERING_NOTES")).is_none() { return }
    let kind = emit_error_message(error)
    if let present(span) = emit_error_location(error) {
        std.io.eprint(f"nylon: note: code generation {kind} in function {module_index}.{index} at source {span.source}:{span.begin}..{span.end}\n")
    } else { std.io.eprint(f"nylon: note: code generation {kind} in function {module_index}.{index}\n") }
}

pub fn emit_ir(read verified: VerifiedProgram, checks: OverflowChecks,
    read paths: List<List<u8>>, read sites: List<CallerSite>, sanitize: bool = false): String throws EmitError {
    let program = verified.program()
    try validate_emit_inputs(program)
    var out = new()
    var callers = CallerArguments(sites.as_slice(), 0usize)
    let target = program.types.target()
    let triple = target.triple
    let pointer_alignment = target.pointer_alignment
    let pointer_integer = llvm_pointer_type(target.pointer_bits)
    append_format(mut out, f"target triple = \"{triple}\"\n")
    out.push_str("%nylon.caller.location = type { ptr, i64, i64, i64 }\n")
    if !sites.is_empty() {
        for index in 0usize..paths.len() {
            let bytes = paths[index].as_slice()
            if bytes.is_empty() { continue }
            let length = bytes.len()
            append_format(mut out, f"@nylon.caller.file.{index} = private unnamed_addr constant [{length} x i8] ")
            append_byte_initializer(mut out, bytes)
        }
        for index in 0usize..sites.len() {
            let site = sites[index]
            let source = site.span.source as usize
            if source >= paths.len() || paths[source].is_empty() || site.line == 0usize || site.column == 0usize {
                throw EmitError.MissingCallerSite(site.span)
            }
            let length = paths[source].len()
            let line = site.line
            let column = site.column
            append_format(mut out, f"@nylon.caller.site.{index} = private unnamed_addr constant %nylon.caller.location {{ ptr @nylon.caller.file.{source}, i64 {length}, i64 {line}, i64 {column} }}\n")
        }
    }
    if sanitize { sanitizer.declarations(mut out, program, checks, paths, sites) }
    var can_panic = false
    var message_panic = false
    var has_overflow = false
    var has_drop_glue = false
    var has_frame = false
    var first_error: EmitError? = none
    var can_abort = false
    var imports = Set<List<u8>>()
    for module_ir in program.modules.as_slice() {
        for function in module_ir.functions.as_slice() {
            if !function.blocks.is_empty(), let present(symbol) = function.c_symbol.as_view() {
                let _ = imports.insert(symbol.name.as_slice().to_vec())
            }
        }
    }
    var cttz_widths = Set<u32>()
    var rotate_widths = Set<u32>()
    var float_casts = Set<(u32, u32)>()
    var repeat_types = Set<u32>()
    var array_copy = false
    var atomic_load = false
    var atomic_compare_exchange = false
    var cell_replacements = Set<(usize, usize)>()
    var opt_drops = Set<(u8, usize, usize)>()
    var outcome_drop_keys = Set<(usize, usize, usize, usize, usize, usize)>()
    var outcome_drops = List<nylon_types.OutcomeType>()
    var store_drop_seen = Set<u32>()
    var store_drops = List<nylon_types.TypeId>()
    for index in 0usize..program.static_arrays.len() {
        append_array_global(mut out, index, program.static_arrays[index])
    }
    for index in 0usize..program.statics.len() {
        match program.statics[index].initializer {
            nylon_types.StaticInitializer.Scalar(scalar, bits) => {
                let ty = llvm_type(scalar)
                if scalar.is_float() {
                    append_format(mut out, f"@nylon.static.{index} = private constant {ty} ")
                    append_float_constant(mut out, scalar, bits)
                    out.push('\n')
                } else {
                    append_format(mut out, f"@nylon.static.{index} = private constant {ty} {bits}\n")
                }
            },
            nylon_types.StaticInitializer.MutableScalar(scalar, bits) => {
                let ty = llvm_type(scalar)
                if scalar.is_float() {
                    append_format(mut out, f"@nylon.static.{index} = private global {ty} ")
                    append_float_constant(mut out, scalar, bits)
                    out.push('\n')
                } else {
                    append_format(mut out, f"@nylon.static.{index} = private global {ty} {bits}\n")
                }
            },
            nylon_types.StaticInitializer.AtomicNull(_) =>
                append_format(mut out, f"@nylon.static.{index} = private global ptr null, align {pointer_alignment}\n"),
            nylon_types.StaticInitializer.AtomicAddress(_, bits) =>
                append_format(mut out, f"@nylon.static.{index} = private global ptr inttoptr ({pointer_integer} {bits} to ptr), align {pointer_alignment}\n"),
            nylon_types.StaticInitializer.AtomicRelocation(_, slot) =>
                append_format(mut out, f"@nylon.static.{index} = private global ptr @nylon.static.{slot}, align {pointer_alignment}\n"),
            nylon_types.StaticInitializer.Aggregate(ty) => {
                append_format(mut out, f"@nylon.static.{index} = private global ")
                append_data_type(mut out, program, ty)
                out.push(' ')
                var field = 0usize
                try append_static_value(mut out, program, ty, program.statics[index].values, mut field, program.statics[index].span)
                if field != program.statics[index].values.len() { throw invalid_ir(program.statics[index].span) }
                out.push('\n')
            },
            nylon_types.StaticInitializer.EmptyOptionalCell(id) => {
                append_format(mut out, f"@nylon.static.{index} = private global ")
                append_data_type(mut out, program, try require_optional(program, nylon_types.CopyPayload.Product(id), program.statics[index].span))
                out.push_str(" zeroinitializer\n")
            },
        }
    }
    var identities = Set<(usize, usize, usize)>()
    out.push_str("define internal void @nylon.erased.noop(ptr %object, i32 %unwinding) {\n  ret void\n}\n")
    var layouts = Map<(usize, usize, usize), (u64, u64)>()
    for module_index in 0usize..program.modules.len() {
        for index in 0usize..program.modules[module_index].products.len() {
            let id = ProductId(module_index, index)
            let present(item) = nylon_ir.nominal_product(program, id) else { continue }
            if item.byte_tail { continue }
            append_product_type(mut out, id)
            out.push_str(" = type {")
            for member in 0usize..item.fields.len() {
                if member != 0usize { out.push_str(", ") }
                append_data_type(mut out, program, item.fields[member])
            }
            out.push_str("}\n")
        }
        for index in 0usize..program.modules[module_index].enumerations.len() {
            let id = EnumId(module_index, index)
            let present(item) = enumeration(program, id) else { continue }
            if item.variants.is_empty() || enum_scalar_storage(program, id) { continue }
            let (count, align) = enum_storage(program, id, mut layouts)
            let bits = align * 8u64
            let tag = llvm_type(enum_tag(program, id))
            append_enum_type(mut out, id)
            append_format(mut out, f" = type {{{tag}, [{count} x i{bits}]}}\n")
            for ordinal in 0usize..item.variants.len() {
                if item.variants[ordinal].types.is_empty() { continue }
                append_variant_type(mut out, id, ordinal)
                append_format(mut out, f" = type {{{tag}, [0 x i{bits}]")
                for field in item.variants[ordinal].types.as_slice() {
                    out.push_str(", ")
                    append_data_type(mut out, program, field)
                }
                out.push_str("}\n")
            }
        }
    }
    var referenced_c_addr = Set<(usize, usize)>()
    for module_ir in program.modules.as_slice() {
        for function in module_ir.functions.as_slice() {
            if function.blocks.is_empty() { continue }
            for block in function.blocks.as_slice() {
                for instruction in block.instructions.as_slice() {
                    let addr_target: FunctionId? = match read instruction.operation {
                        Operation.FunctionAddress(id, _) => present(id),
                        Operation.Ext(ext) => if ext.kind == 23u8 { present(FunctionId(ext.mod_idx, ext.type_idx)) } else { none },
                        _ => none
                    }
                    if let present(id) = addr_target, let present(callee) = lookup_function(program, id), callee.c_symbol.is_present() {
                        let _ = referenced_c_addr.insert((id.module_index, id.index))
                    }
                }
                match read block.terminator { Terminator.Panic(_) => { message_panic = true }, _ => {} }
            }
        }
    }
    for module_index in 0usize..program.modules.len() {
        let module_ir = read program.modules[module_index]
        for index in 0usize..module_ir.functions.len() {
            let function = read module_ir.functions[index]
            if referenced_c_addr.contains((module_index, index)), let present(symbol) = function.c_symbol.as_view() {
                out.push_str("define internal ")
                append_c_result(mut out, program, function.result)
                append_format(mut out, f" @nylon.{module_index}.{index}(")
                let _ = append_native_parameters(mut out, program, function, true)
                out.push_str(") uwtable")
                if is_never_type(function.result) { out.push_str(" noreturn") }
                out.push_str(" {\nentry:\n")
                let indirect_result = c_indirect_aggregate(program, function.result)
                let is_void = is_unit_type(function.result) || is_never_type(function.result) || indirect_result.is_present()
                if is_void { out.push_str("  call void ") }
                else {
                    out.push_str("  %r = call ")
                    append_c_result(mut out, program, function.result)
                    out.push_str(" ")
                }
                append_c_symbol(mut out, symbol.name)
                out.push_str("(")
                var first = true
                if let present(ty) = indirect_result {
                    append_result_slot(mut out, program, ty)
                    out.push_str("%result.slot")
                    first = false
                }
                for pi in 0usize..function.parameters.len() {
                    let parameter = function.parameters[pi]
                    if is_unit_type(parameter) { continue }
                    if !first { out.push_str(", ") }
                    first = false
                    append_c_parameter(mut out, program, parameter)
                    append_format(mut out, f" %p{pi}")
                    if c_indirect_aggregate(program, parameter).is_present() { out.push_str(".val") }
                }
                out.push_str(")")
                if !symbol.unwind { out.push_str(" nounwind") }
                if is_never_type(function.result) { out.push_str(" noreturn") }
                out.push_str("\n")
                if is_never_type(function.result) { out.push_str("  unreachable\n}\n\n") }
                else if is_void { out.push_str("  ret void\n}\n\n") }
                else {
                    out.push_str("  ret ")
                    append_data_type(mut out, program, function.result)
                    out.push_str(" %r\n}\n\n")
                }
            }
            if function.blocks.is_empty() {
                if let present(symbol) = function.c_symbol.as_view(), imports.insert(symbol.name.as_slice().to_vec()) {
                    append_c_declaration(mut out, program, function, symbol)
                }
                continue
            }
            has_frame = has_frame || !function.owned.is_empty() || foreign_boundary(function) || foreign_aggregate(program, function)
            // Keep going after a failed function so one run reports every one.
            let (panics, overflow_ops, aborts) = match take capture append_function(mut out, program, FunctionId(module_index, index),
                function, checks, mut callers, mut cttz_widths, mut rotate_widths, mut float_casts, mut identities, mut repeat_types, mut array_copy,
                mut atomic_load, mut atomic_compare_exchange, mut cell_replacements, mut opt_drops, mut outcome_drop_keys, mut outcome_drops,
                mut store_drop_seen, mut store_drops, sanitize) {
                success(flags) => flags,
                failure(error) => {
                    report_emit_error(module_index, index, error)
                    if first_error.is_none() { first_error = present(error) }
                    continue
                }
            }
            can_panic = can_panic || panics
            has_overflow = has_overflow || overflow_ops
            can_abort = can_abort || aborts
        }
    }
    if let present(error) = first_error { throw error }
    for owner in 0usize..program.modules.len() {
        let products = read program.modules[owner].products
        for index in 0usize..products.len() {
            let id = ProductId(owner, index)
            if let present(item) = nominal_product(program, id), !item.copyable && !item.byte_tail {
                has_drop_glue = true
                for field in item.fields.as_slice() {
                    collect_store_drops(program, field, mut store_drop_seen, mut store_drops)
                }
                append_product_drop(mut out, program, id, item)
                if cell_replacements.contains((owner, index)) { append_cell_replace(mut out, program, id) }
                if opt_drops.contains((0u8, owner, index)) {
                    append_format(mut out, f"define internal void @nylon.drop.opt.product.{owner}.{index}(ptr %object, i32 %unwinding) uwtable {{\nentry:\n")
                    append_optional_drop(mut out, program, nylon_types.CopyPayload.Product(id), 0usize)
                    out.push_str("done:\n  ret void\n}\n\n")
                }
            }
        }
    }
    for owner in 0usize..program.modules.len() {
        let enumerations = read program.modules[owner].enumerations
        for index in 0usize..enumerations.len() {
            if let present(item) = enumerations[index].as_view(), !item.copyable {
                has_drop_glue = true
                for variant in item.variants.as_slice() {
                    for field in variant.types.as_slice() {
                        collect_store_drops(program, field, mut store_drop_seen, mut store_drops)
                    }
                }
                let eid = EnumId(owner, index)
                try append_enum_drop(mut out, program, eid, item.span)
                if opt_drops.contains((1u8, owner, index)) {
                    append_format(mut out, f"define internal void @nylon.drop.opt.enum.{owner}.{index}(ptr %object, i32 %unwinding) uwtable {{\nentry:\n")
                    append_optional_drop(mut out, program, nylon_types.CopyPayload.Enumeration(eid), 0usize)
                    out.push_str("done:\n  ret void\n}\n\n")
                }
            }
        }
    }
    for outcome in outcome_drops.as_slice() {
        has_drop_glue = true
        append_outcome_drop_helper(mut out, program, outcome)
    }
    for tid in store_drops.as_slice() {
        has_drop_glue = true
        let at = if let present(entry) = program.entry, let present(function) = lookup_function(program, entry) { function.span }
            else if !program.modules.is_empty() && !program.modules[0usize].functions.is_empty() { program.modules[0usize].functions[0usize].span }
            else { Span.no_source() }
        try append_store_drop(mut out, program, tid, at)
        if opt_drops.contains((2u8, 0usize, tid.index as usize)) {
            let idx = tid.index
            append_format(mut out, f"define internal void @nylon.drop.opt.store.0.{idx}(ptr %object, i32 %unwinding) uwtable {{\nentry:\n")
            append_optional_drop(mut out, program, nylon_types.CopyPayload.Store(tid), 0usize)
            out.push_str("done:\n  ret void\n}\n\n")
        }
    }
    if has_drop_glue { out.push_str("declare void @nylon_rt_cleanup(ptr, ptr, i32)\n") }
    if !cell_replacements.is_empty() { out.push_str("declare void @nylon_rt_replace(ptr, ptr, ptr)\n") }
    if array_copy { out.push_str("declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1 immarg)\n") }
    if has_frame {
        let personality = target.personality
        append_format(mut out, f"declare i32 @{personality}(...)\n")
        out.push_str("declare void @nylon_rt_unwind_begin() nounwind\n")
        out.push_str("declare void @nylon_rt_unwind_end() nounwind\n")
        out.push_str("declare void @nylon_rt_unwind_failed() noreturn nounwind\n")
    }
    if atomic_load {
        can_panic = true
        out.push_str("define private ptr @nylon.atomic.load(ptr %address, i32 %order) uwtable {\nentry:\n")
        out.push_str("  switch i32 %order, label %invalid [i32 0, label %relaxed i32 2, label %acquire i32 4, label %seqcst]\n")
        append_format(mut out, f"relaxed:\n  %r = load atomic ptr, ptr %address monotonic, align {pointer_alignment}\n  ret ptr %r\n")
        append_format(mut out, f"acquire:\n  %a = load atomic ptr, ptr %address acquire, align {pointer_alignment}\n  ret ptr %a\n")
        append_format(mut out, f"seqcst:\n  %s = load atomic ptr, ptr %address seq_cst, align {pointer_alignment}\n  ret ptr %s\n")
        out.push_str("invalid:\n  call void @nylon_rt_panic(i32 1)\n  unreachable\n}\n\n")
    }
    if atomic_compare_exchange {
        can_panic = true
        append_atomic_compare_exchange(mut out)
    }
    var atomic_fence = false
    var scalar_atomic_loads = 0u8
    var scalar_atomic_stores = 0u8
    var scalar_atomic_adds = 0u8
    var scalar_atomic_subs = 0u8
    var scalar_atomic_xchgs = 0u8
    // Widths used by each of and, or, xor, nand, max, min, umax, umin.
    var scalar_atomic_masks = [0u8; 8]
    var scalar_atomic_cmpxchg = 0u8
    var pointer_atomics = 0u8
    for module_index in 0usize..program.modules.len() {
        let functions = read program.modules[module_index].functions
        for fn_index in 0usize..functions.len() {
            let func = read functions[fn_index]
            for bi in 0usize..func.blocks.len() {
                let blk = read func.blocks[bi]
                for ii in 0usize..blk.instructions.len() {
                    match read blk.instructions[ii].operation {
                        Operation.AtomicLoad(addr, _) => {
                            if let present((sc, _)) = program.types.scalar_place(slot_data_type(program, func, blk, addr)) {
                                let present(bits) = atomic_scalar_bits(sc) else { throw invalid_ir(blk.instructions[ii].span) }
                                scalar_atomic_loads |= scalar_atomic_bit(bits)
                            }
                        },
                        Operation.AtomicCompareExchange(addr, _, _, _, _) => {
                            if let present((sc, _)) = program.types.scalar_place(slot_data_type(program, func, blk, addr)) {
                                let present(bits) = atomic_scalar_bits(sc) else { throw invalid_ir(blk.instructions[ii].span) }
                                scalar_atomic_cmpxchg |= scalar_atomic_bit(bits)
                            }
                        },
                        Operation.Ext(ext) => {
                            if ext.kind == 54u8 {
                                atomic_fence = true
                            } else if ext.kind == 91u8 {
                                pointer_atomics |= 1u8 << (ext.flags - 1u8)
                            } else if ext.kind == 55u8 {
                                let present(bits) = atomic_scalar_bits(ext.scalar) else { throw invalid_ir(blk.instructions[ii].span) }
                                let bit = scalar_atomic_bit(bits)
                                if ext.flags == 1u8 { scalar_atomic_stores |= bit }
                                else if ext.flags == 2u8 { scalar_atomic_adds |= bit }
                                else if ext.flags == 3u8 { scalar_atomic_subs |= bit }
                                else if ext.flags == 4u8 { scalar_atomic_xchgs |= bit }
                                else if ext.flags >= 10u8 {
                                    let unsigned_order = ext.flags >= 14u8 && !ext.scalar.is_signed()
                                    let slot = (ext.flags - 10u8) as usize + (if unsigned_order { 2usize } else { 0usize })
                                    scalar_atomic_masks[slot] |= bit
                                }
                            }
                        },
                        _ => {}
                    }
                }
            }
        }
    }
    if atomic_fence {
        can_panic = true
        append_atomic_fence(mut out)
    }
    for flag in 1u8..6u8 {
        if (pointer_atomics & (1u8 << (flag - 1u8))) != 0u8 { can_panic = true; append_pointer_atomic(mut out, flag) }
    }
    for bits in [8u32, 16u32, 32u32, 64u32] {
        let bit = scalar_atomic_bit(bits)
        if (scalar_atomic_loads & bit) != 0u8 { can_panic = true; append_scalar_atomic_load(mut out, bits) }
        if (scalar_atomic_stores & bit) != 0u8 { can_panic = true; append_scalar_atomic_store(mut out, bits) }
        if (scalar_atomic_adds & bit) != 0u8 { can_panic = true; append_scalar_atomic_rmw(mut out, "add", bits) }
        if (scalar_atomic_subs & bit) != 0u8 { can_panic = true; append_scalar_atomic_rmw(mut out, "sub", bits) }
        if (scalar_atomic_xchgs & bit) != 0u8 { can_panic = true; append_scalar_atomic_rmw(mut out, "xchg", bits) }
        for slot in 0usize..8usize {
            if (scalar_atomic_masks[slot] & bit) == 0u8 { continue }
            let op_name = if slot == 0usize { "and" } else if slot == 1usize { "or" } else if slot == 2usize { "xor" }
                else if slot == 3usize { "nand" } else if slot == 4usize { "max" } else if slot == 5usize { "min" }
                else if slot == 6usize { "umax" } else { "umin" }
            can_panic = true
            append_scalar_atomic_rmw(mut out, op_name, bits)
        }
        if (scalar_atomic_cmpxchg & bit) != 0u8 { can_panic = true; append_scalar_atomic_compare_exchange(mut out, bits) }
    }
    if can_abort { out.push_str("declare void @llvm.trap()\n\n") }
    out.push_str("declare void @llvm.va_start.p0(ptr)\ndeclare void @llvm.va_copy.p0(ptr, ptr)\ndeclare void @llvm.va_end.p0(ptr)\n")
    if has_overflow || (can_panic && (if let OverflowChecks.On = checks { true } else { false })) {
        for scalar in [Scalar.I8, Scalar.I16, Scalar.I32, Scalar.I64, Scalar.I128, Scalar.U8, Scalar.U16, Scalar.U32, Scalar.U64, Scalar.U128] {
            let ty = llvm_type(scalar)
            let sign = if scalar.is_signed() { "s" } else { "u" }
            for opcode in ["add", "sub", "mul"] {
                append_format(mut out, f"declare {{ {ty}, i1 }} @llvm.{sign}{opcode}.with.overflow.{ty}({ty}, {ty})\n")
            }
        }
    }
    if can_panic {
        out.push_str("declare void @nylon_rt_panic(i32) noreturn\n")
    }
    if message_panic {
        out.push_str("declare void @nylon_rt_panic_message(ptr, i64, ptr, i64, i64, i64) noreturn\n")
    }
    let present(entry) = program.entry else { return take out }
    let module_index = entry.module_index
    let function_index = entry.index
    let present(entry_function) = lookup_function(program, entry) else {
        let at = if entry.module_index < program.modules.len() {
            let module_ir = read program.modules[entry.module_index]
            if !module_ir.functions.is_empty() { module_ir.functions[0usize].span } else { Span.no_source() }
        } else { Span.no_source() }
        throw invalid_ir(at)
    }
    var argument = new()
    if entry_function.track_caller {
        argument.push_str("ptr ")
        try callers.append(mut argument, entry_function.span, false)
    }
    let unit_entry = is_unit_type(entry_function.result)
    let operand = argument.as_text()
    if can_panic || message_panic || has_frame {
        out.push_str("declare i32 @nylon_rt_main(ptr, ptr)\n\n")
        out.push_str("define internal void @nylon.entry(ptr %slot) uwtable {\nentry:\n")
        if unit_entry {
            append_format(mut out, f"  call void @nylon.{module_index}.{function_index}({operand})\n")
            out.push_str("  ret void\n}\n\n")
        } else {
            append_format(mut out, f"  %result = call i32 @nylon.{module_index}.{function_index}({operand})\n")
            out.push_str("  store i32 %result, ptr %slot\n  ret void\n}\n\n")
        }
        out.push_str("define i32 @main() uwtable {\nentry:\n  %slot = alloca i32\n")
        out.push_str("  store i32 0, ptr %slot\n  %status = call i32 @nylon_rt_main(ptr %slot, ptr @nylon.entry)\n")
        out.push_str("  %result = load i32, ptr %slot\n  %failed = icmp ne i32 %status, 0\n")
        out.push_str("  %exit = select i1 %failed, i32 %status, i32 %result\n  ret i32 %exit\n}\n")
    } else {
        out.push_str("define i32 @main() {\nentry:\n")
        if unit_entry {
            append_format(mut out, f"  call void @nylon.{module_index}.{function_index}({operand})\n")
            out.push_str("  ret i32 0\n}\n")
        } else {
            append_format(mut out, f"  %result = call i32 @nylon.{module_index}.{function_index}({operand})\n")
            out.push_str("  ret i32 %result\n}\n")
        }
    }
    out
}

// Port of bootstrap/lowering/erasure.cpp table emission: `[methods..., parent tables..., drop, size, align] x ptr`.
fn append_erased_table(mut out: String, read program: Program, read tag: Text, read table: nylon_types.ErasedTable,
    payload: DataType, needs_drop: bool, size: u64, alignment: u64): Unit {
    let integer = llvm_pointer_type(program.types.pointer_bits)
    for position in 0usize..table.parents.len() {
        var nested = new()
        nested.push_str(tag)
        append_format(mut nested, f".p{position}")
        append_erased_table(mut out, program, nested.as_text(), table.parents[position], payload, needs_drop, size, alignment)
    }
    let count = table.functions.len() + table.parents.len() + 3usize
    out.push_str("@nylon.erased.")
    out.push_str(tag)
    append_format(mut out, f" = private constant [{count} x ptr] [")
    var first = true
    for function in table.functions.as_slice() {
        if !first { out.push_str(", ") }
        first = false
        out.push_str("ptr ")
        append_value(mut out, Value.Address(FunctionId(function.module_index, function.index)))
    }
    for position in 0usize..table.parents.len() {
        if !first { out.push_str(", ") }
        first = false
        out.push_str("ptr @nylon.erased.")
        out.push_str(tag)
        append_format(mut out, f".p{position}")
    }
    if !first { out.push_str(", ") }
    out.push_str("ptr ")
    if needs_drop { append_drop_address(mut out, program, payload, false) }
    else { out.push_str("@nylon.erased.noop") }
    append_format(mut out, f", ptr inttoptr ({integer} {size} to ptr), ptr inttoptr ({integer} {alignment} to ptr)]\n")
}
