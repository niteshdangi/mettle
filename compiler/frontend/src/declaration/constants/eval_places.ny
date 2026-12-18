import alloc.vec.{ List }
import core.text.Text
import nylon_foundation.{ Span }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import super.super.super.{ source_file, BodyFacts, CheckError, CheckPhase, Constant, SourceModule, child, integer, name, node }
import super.{ EvalState, EvalValue }
import super.eval_nodes.{ eval_node }
import super.eval_values.{ clone_eval, eval_bits }
import super.lookup.{ resolve_env }

enum PlaceStep { Index(u128), Field(List<u8>) }

type LocalPlace { slot: usize; steps: List<PlaceStep> }

pub parent fn local_place(read sources: List<SourceModule>, read declarations: List<Constant>, read bodies: List<BodyFacts>,
    mut state: EvalState, const_index: usize?, module_index: usize, id: NodeId,
    mut env: List<(List<u8>, EvalValue)>, mut returning: List<EvalValue>, depth: usize): LocalPlace? throws CheckError {
    let source = source_file(sources, module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let item = node(parsed, id)
    if item.kind.is(NodeKind.Group) {
        return try local_place(sources, declarations, bodies, mut state, const_index, module_index,
            child(parsed, item, 0u32), mut env, mut returning, depth)
    }
    if item.kind.is(NodeKind.Name) {
        let spelling = try name(bytes, parsed, item)
        if let present(slot) = resolve_env(env, spelling.as_slice()) { return present(LocalPlace(slot, List<PlaceStep>())) }
        return none
    }
    if !item.kind.is(NodeKind.Field) && !item.kind.is(NodeKind.Index) { return none }
    let base = child(parsed, item, 0u32)
    let present(place) = try local_place(sources, declarations, bodies, mut state, const_index, module_index,
        base, mut env, mut returning, depth) else { return none }
    let member = child(parsed, item, 1u32)
    if item.kind.is(NodeKind.Index) {
        let index = try eval_node(sources, declarations, bodies, mut state, const_index, module_index, member, mut env, mut returning, depth)
        if !returning.is_empty() { return none }
        let (_, bits) = try eval_bits(read index, node(parsed, member).span)
        var steps = take place.steps
        steps.push(PlaceStep.Index(bits))
        return present(LocalPlace(place.slot, take steps))
    } else {
        let member_node = node(parsed, member)
        let spelling = if member_node.kind.is(NodeKind.Name) { try name(bytes, parsed, member_node) }
            else { bytes[member_node.span.begin as usize..member_node.span.end as usize].to_vec() }
        if spelling.as_slice() == b"bytes", let EvalValue.Text(_, _) = try place_value(env, place, item.span) { return none }
        var steps = take place.steps
        steps.push(PlaceStep.Field(take spelling))
        return present(LocalPlace(place.slot, take steps))
    }
}

fn field_index(read fields: [List<u8>], read spelling: [u8], span: Span): usize throws CheckError {
    for index in 0usize..fields.len() {
        if fields[index].as_slice() == spelling { return index }
    }
    if let success((_, position)) = capture integer(spelling, span), position < fields.len() as u128 { return position as usize }
    throw CheckError(CheckPhase.Name, span, "unknown constant product field")
}

fn index_position(index: u128, length: usize, span: Span): usize throws CheckError {
    if index >= length as u128 { throw CheckError(CheckPhase.Constant, span, "array index out of bounds") }
    index as usize
}

fn array_position(read value: EvalValue, index: u128, span: Span): EvalValue throws CheckError {
    match value {
        EvalValue.Array(fields) => clone_eval(read fields[try index_position(index, fields.len(), span)]),
        EvalValue.Bytes(fields) => {
            let position = try index_position(index, fields.len(), span)
            EvalValue.Bits(nylon_types.Scalar.U8, fields[position] as u128)
        },
        _ => throw CheckError(CheckPhase.Type, span, "cannot index non-array in constant")
    }
}

pub parent fn product_field(read value: EvalValue, read spelling: [u8], span: Span): EvalValue throws CheckError {
    match value {
        EvalValue.Tuple(fields) => {
            if let success((_, index)) = capture integer(spelling, span), index < fields.len() as u128 {
                return clone_eval(read fields[index as usize])
            }
            throw CheckError(CheckPhase.Type, span, "tuple index out of bounds")
        },
        EvalValue.Product(names, fields, _) | EvalValue.NamedEnum(_, _, _, names, fields) => {
            let index = try field_index(names.as_slice(), spelling, span)
            clone_eval(read fields[index])
        },
        _ => throw CheckError(CheckPhase.Type, span, "unsupported field access in constant")
    }
}

fn place_child(read value: EvalValue, read step: PlaceStep, span: Span): EvalValue throws CheckError {
    match step {
        PlaceStep.Index(index) => try array_position(value, index, span),
        PlaceStep.Field(spelling) => try product_field(value, spelling.as_slice(), span)
    }
}

fn place_value(read env: List<(List<u8>, EvalValue)>, read place: LocalPlace, span: Span): EvalValue throws CheckError {
    var value = clone_eval(read env[place.slot].1)
    for step in place.steps.as_slice() { value = try place_child(read value, step, span) }
    value
}

pub parent fn read_local_place(read env: List<(List<u8>, EvalValue)>, read place: LocalPlace, span: Span): EvalValue throws CheckError {
    try place_value(env, place, span)
}

fn field_names(read names: [List<u8>]): List<List<u8>> {
    var result = List<List<u8>>()
    for field in names { result.push(field.as_slice().to_vec()) }
    result
}

fn replace_step(read value: EvalValue, read step: PlaceStep, take replacement: EvalValue, span: Span): EvalValue throws CheckError {
    match step {
        PlaceStep.Index(index) => {
            match value {
                EvalValue.Array(fields) => {
                    let position = try index_position(index, fields.len(), span)
                    var updated = List<EvalValue>()
                    for field in fields.as_slice() { updated.push(clone_eval(field)) }
                    updated[position] = take replacement
                    EvalValue.Array(take updated)
                },
                EvalValue.Bytes(fields) => {
                    let position = try index_position(index, fields.len(), span)
                    let (scalar, bits) = try eval_bits(read replacement, span)
                    if !scalar.is(nylon_types.Scalar.U8) { throw CheckError(CheckPhase.Type, span, "byte array element must be u8") }
                    var updated = fields.as_slice().to_vec()
                    updated[position] = bits as u8
                    EvalValue.Bytes(take updated)
                },
                _ => throw CheckError(CheckPhase.Type, span, "cannot index non-array in constant")
            }
        },
        PlaceStep.Field(spelling) => {
            match value {
                EvalValue.Tuple(fields) => {
                    if let success((_, index)) = capture integer(spelling.as_slice(), span), index < fields.len() as u128 {
                        var updated = List<EvalValue>()
                        for field in fields.as_slice() { updated.push(clone_eval(field)) }
                        updated[index as usize] = take replacement
                        return EvalValue.Tuple(take updated)
                    }
                    throw CheckError(CheckPhase.Type, span, "tuple index out of bounds")
                },
                EvalValue.Product(names, fields, drop_info) => {
                    let index = try field_index(names.as_slice(), spelling.as_slice(), span)
                    var updated = List<EvalValue>()
                    for field in fields.as_slice() { updated.push(clone_eval(field)) }
                    updated[index] = take replacement
                    EvalValue.Product(field_names(names.as_slice()), take updated, drop_info)
                },
                _ => throw CheckError(CheckPhase.Type, span, "unsupported field access in constant")
            }
        }
    }
}

fn replace_place(read value: EvalValue, read steps: [PlaceStep], position: usize, take replacement: EvalValue, span: Span): EvalValue throws CheckError {
    if position == steps.len() { return take replacement }
    let child = try place_child(value, read steps[position], span)
    let updated = try replace_place(read child, steps, position + 1usize, take replacement, span)
    try replace_step(value, read steps[position], take updated, span)
}

pub parent fn write_local_place(mut env: List<(List<u8>, EvalValue)>, read place: LocalPlace, take value: EvalValue, span: Span): Unit throws CheckError {
    let old = clone_eval(read env[place.slot].1)
    env[place.slot].1 = try replace_place(read old, place.steps.as_slice(), 0usize, take value, span)
}
