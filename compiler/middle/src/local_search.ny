import alloc.vec.{ List }
import nylon_foundation.{ Diagnostics, Span }
import nylon_frontend.{ Binding, BodyFacts, CheckedModule, MutArgument, SourceFile, SourceModule, source_file }
import nylon_ir.{ FunctionId, Operation, Product }
import nylon_syntax.{ NodeId, NodeKind, Parsed, byte_string, text_literal }
import nylon_types.{ CopyPayload, DataType, Pointee, PointerAccess, ProductId, SliceBacking }
import super.{ Builder, LoweringError }
import super.value_helpers.{ child, value_type }

internal fn emit_literal_view<region r>(mut builder: Builder<region r>, read source: SourceFile, literal: Span, view: DataType, span: Span): Unit throws LoweringError {
    var diagnostics = Diagnostics()
    let spelling = read source.bytes.as_slice()[literal.begin as usize..literal.end as usize]
    let text = if let present(SliceBacking.Static) = builder.types.text_backing_of(view) { true } else { false }
    let bytes = if text { text_literal(spelling, literal, mut diagnostics) }
        else if builder.types.is_static_bytes_data(view) { byte_string(spelling, literal, mut diagnostics) }
        else { throw LoweringError.Inconsistent(span) }
    let present(bytes) = take bytes else { throw LoweringError.Inconsistent(literal) }
    builder.emit_value(Operation.StaticView(take bytes, text), view, span)
}

internal fn find_local_slot_in_subtree<region r>(read source: SourceFile, read parsed: Parsed, read expressions: BodyFacts,
    read builder: Builder<region r>, root_id: NodeId, read target_name: [u8], min_byte: u32 = 0u32): usize? {
    var stack = List<NodeId>()
    stack.push(root_id)
    while let present(nid) = stack.pop() {
        let n = parsed.nodes[nid.index as usize]
        if n.span.end < min_byte { continue }
        if n.kind.is(NodeKind.Name) && n.span.begin >= min_byte {
            let sp = read source.bytes.as_slice()[n.span.begin as usize..n.span.end as usize]
            if sp == target_name {
                if let present(f) = expressions.expression(nid) {
                    let found: usize? = match f.binding {
                        present(Binding.Local(slot)) | present(Binding.TakeLocal(slot)) | present(Binding.TakeOwned(false, slot)) => present(slot),
                        _ => none
                    }
                    if let present(slot) = found, slot < builder.local_indices.len(), builder.local_indices[slot].is_none() {
                        return present(slot)
                    }
                }
                if let present(MutArgument.Local(slot, _)) = expressions.mutable_argument(nid),
                    slot < builder.local_indices.len(), builder.local_indices[slot].is_none() {
                    return present(slot)
                }
            }
        }
        if n.kind.is(NodeKind.Unary) && n.span.begin >= min_byte, let present(f) = expressions.expression(nid) {
            let found: usize? = match f.binding {
                present(Binding.TakeLocal(slot)) | present(Binding.TakeOwned(false, slot)) => present(slot),
                _ => none
            }
            if let present(slot) = found, n.children.end > n.children.begin,
                slot < builder.local_indices.len(), builder.local_indices[slot].is_none() {
                let ch = parsed.nodes[child(parsed, n, 0usize).index as usize]
                if ch.kind.is(NodeKind.Name) {
                    let sp = read source.bytes.as_slice()[ch.span.begin as usize..ch.span.end as usize]
                    if sp == target_name { return present(slot) }
                }
            }
        }
        var ci = n.children.end
        while ci > n.children.begin {
            ci -= 1u32
            let ch_id = parsed.children[ci as usize]
            stack.push(ch_id)
        }
    }
    none
}

internal fn find_local_type_in_subtree(mut types: nylon_types.TypeStore, read parsed: Parsed, read expressions: BodyFacts, root: NodeId, slot: usize): DataType? {
    var stack = alloc.vec.from_array([root])
    while let present(nid) = stack.pop() {
        if let present(f) = expressions.expression(nid) {
            match f.binding {
                present(Binding.Local(s)) | present(Binding.TakeLocal(s)) | present(Binding.TakeOwned(false, s)) => {
                    if s == slot, let present(vt) = value_type(mut types, f) { return present(vt) }
                },
                _ => {}
            }
        }
        let n = parsed.nodes[nid.index as usize]
        for ci in n.children.begin..n.children.end {
            let ch_id = parsed.children[ci as usize]
            stack.push(ch_id)
        }
    }
    none
}

internal fn find_iterator_next(read sources: List<SourceModule>, read checked: List<CheckedModule>, read types: nylon_types.TypeStore, iter_id: ProductId): (FunctionId, nylon_types.CopyPayload)? {
    let mod_idx = iter_id.module_index
    let src = source_file(sources, mod_idx)
    let fns = read checked[mod_idx].functions
    let bodies = read checked[mod_idx].bodies
    let target_param = types.place(Pointee.Product(iter_id), PointerAccess.Mut)
    for fi in 0usize..fns.len() {
        if bodies[fi].expression_count() == 0usize { continue }
        let f = read fns[fi]
        if f.parameters.len() != 1usize || f.error.is_present() { continue }
        if !f.parameters[0usize].is(target_param) { continue }
        let present(payload) = types.optional_payload_of(f.result) else { continue }
        let decl = src.syntax.nodes[f.declaration.index as usize]
        for ci in decl.children.begin..decl.children.end {
            let ch = src.syntax.nodes[src.syntax.children[ci as usize].index as usize]
            if ch.kind.is(NodeKind.Name) {
                let sp = read src.bytes.as_slice()[ch.span.begin as usize..ch.span.end as usize]
                if sp == b"next" { return present((FunctionId(mod_idx, fi), payload)) }
                break
            }
        }
    }
    none
}

internal fn find_product_by_name(read checked: List<CheckedModule>, read target_name: [u8]): ProductId? {
    for mi in 0usize..checked.len() {
        let prods = read checked[mi].products
        for pi in 0usize..prods.len() {
            if prods[pi].name.as_slice() == target_name { return present(ProductId(mi, pi)) }
        }
    }
    none
}
