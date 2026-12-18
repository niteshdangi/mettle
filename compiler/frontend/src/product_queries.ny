import alloc.hash_map.{ Set }
import alloc.vec.{ List }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import nylon_types.{ DataType, EffectPayload, Pointee, ProductId, Scalar, SliceBacking }
import nylon_types.TypeIdentity
import super.declaration.declaration_syntax.{ enumeration }
import super.resolution.intrinsics.{ operator_span }
import super.checking.places.{ checked_fact }
import super.{ Binding, Body, CheckError, Declarations, GenericArgument, ProductState }
import super.syntax_access.{ child, node }

internal fn byte_input_source(read bytes: [u8], read parsed: Parsed, read body: Body, id: NodeId): usize? throws CheckError {
    var cursor = id
    loop {
        let item = node(parsed, cursor)
        if item.kind.is(NodeKind.Group) {
            cursor = child(parsed, item, 0u32)
            continue
        }
        if item.kind.is(NodeKind.Unary) {
            let access = try operator_span(parsed, item)
            if read bytes[access.begin as usize..access.end as usize] != b"read" { return none }
            cursor = child(parsed, item, 0u32)
            continue
        }
        let present(fact) = checked_fact(body, cursor) else { return none }
        match fact.binding {
            present(Binding.Parameter(index)) => { return present(index) },
            present(Binding.SliceRange(_, _, _)) => { cursor = child(parsed, item, 0u32) },
            _ => { return none }
        }
    }
}

internal fn has_byte_tail(read store: nylon_types.TypeStore, read state: ProductState): bool {
    !state.fields.is_empty() && store.is_byte_tail_field(state.fields[0usize].field_type)
}

internal fn ref_cell_payload(read store: nylon_types.TypeStore, read declarations: List<Declarations>, read layouts: List<List<ProductState>>, id: ProductId): Pointee? {
    let cells = read declarations[id.module_index].ref_cells
    if cells.is_empty() { return none }
    let fields = read layouts[id.module_index][id.index].fields
    if fields.len() != 2usize { return none }
    let ftid = fields[1usize].field_type.id()
    let dt = DataType.Store(ftid)
    let payload = if let present(scalar) = dt.scalar() {
        Pointee.Scalar(scalar)
    } else if let present(product) = store.product_of(dt) {
        Pointee.Product(product)
    } else if let present(enumeration) = store.enumeration_of(dt) {
        Pointee.Enumeration(enumeration)
    } else if store.array_parts(ftid).is_present() {
        store.pointee_form(ftid)
    } else { return none }
    if let present(cell) = cells.get(payload.identity_key()), cell.is(id) { return present(payload) }
    if let present(cell) = cells.get(Pointee.Store(ftid).identity_key()), cell.is(id) { return present(payload) }
    none
}

internal fn ref_cell_instance(read store: nylon_types.TypeStore, read declarations: List<Declarations>, owner: usize, argument: GenericArgument): ProductId? {
    let GenericArgument.Store(tid) = argument else { return none }
    let present(payload) = store.identity_pointee(TypeIdentity.Store(tid)) else { return none }
    let present(cell) = declarations[owner].ref_cells.get(payload.identity_key()) else { return none }
    present(*cell)
}

internal fn owned_effect_payload(read declarations: List<Declarations>, read layouts: List<List<ProductState>>,
    payload: EffectPayload, structural: bool, mut seen: Set<(usize, usize)>, mut pending: List<ProductId>): bool {
    match payload {
        EffectPayload.Value(nylon_types.CopyPayload.Scalar(scalar)) => !scalar.is(Scalar.Never),
        EffectPayload.Value(nylon_types.CopyPayload.Product(target)) => {
            if layouts[target.module_index][target.index].value_eligible { true }
            else if structural {
                if seen.insert((target.module_index, target.index)) { pending.push(target) }
                true
            } else { false }
        },
        EffectPayload.Value(nylon_types.CopyPayload.Enumeration(target)) => declarations[target.module_index].enumerations[target.index].copyable &&
            declarations[target.module_index].enumerations[target.index].value_eligible,
        _ => true
    }
}

internal fn owned_product_value(read store: nylon_types.TypeStore, read declarations: List<Declarations>, read layouts: List<List<ProductState>>, id: ProductId): bool {
    var pending = List<ProductId>()
    var seen = Set<(usize, usize)>()
    var product = id
    while true {
        let header = read declarations[product.module_index].products[product.index]
        let state = read layouts[product.module_index][product.index]
        if header.copyable || !state.read_eligible || state.layout.is_none() { return false }
        let structural = (header.application.is_present() && header.destructor.is_none()) ||
            header.members.kind.is(NodeKind.TypeTuple) ||
            ref_cell_payload(store, declarations, layouts, product).is_present()
        for member in state.fields.as_slice() {
            let supported = if store.field_erased_pointer_of(member.field_type).is_present() {
                true
            } else if let present((_, 0usize, _)) = store.field_region_product_of(member.field_type) {
                true
            } else if let present((_, 0usize)) = store.field_erased_mut_write_of(member.field_type) {
                true
            } else if let present((Pointee.Scalar(Scalar.U8), SliceBacking.Static)) = store.field_slice_of(member.field_type) {
                true
            } else if store.is_byte_tail_field(member.field_type) || store.is_mutable_region_bytes_field(member.field_type) ||
                store.field_region_product_of(member.field_type).is_present() ||
                store.field_erased_mut_write_of(member.field_type).is_present() ||
                store.field_slice_of(member.field_type).is_present() {
                false
            } else {
                let ftid = member.field_type.id()
                let dt = DataType.Store(ftid)
                if let present(scalar) = dt.scalar() {
                    !scalar.is(Scalar.Never)
                } else if store.is_text_data(dt) {
                    match store.text_backing_of(dt) {
                        present(SliceBacking.Static) | present(SliceBacking.Anonymous) | present(SliceBacking.Parameter(0usize)) => true,
                        _ => false
                    }
                } else if store.is_callable(ftid) || store.optional_payload_of(dt).is_present() ||
                    store.array_of(dt).is_present() || store.byte_slice_pointer_of(dt).is_present() {
                    true
                } else if let present(target) = store.product_of(dt) {
                    if layouts[target.module_index][target.index].value_eligible { true }
                    else {
                        if seen.insert((target.module_index, target.index)) { pending.push(target) }
                        true
                    }
                } else if let present(outcome) = store.outcome_of(dt) {
                    owned_effect_payload(declarations, layouts, outcome.ok, structural, mut seen, mut pending) &&
                    owned_effect_payload(declarations, layouts, outcome.err, structural, mut seen, mut pending)
                } else if let present(target) = store.enumeration_of(dt) {
                    let e = read declarations[target.module_index].enumerations[target.index]
                    (e.copyable && e.value_eligible) || (!e.copyable && e.payload_layout.is_present())
                } else {
                    true
                }
            }
            if !supported { return false }
        }
        let present(next) = pending.pop() else { return true }
        product = next
    }
}
