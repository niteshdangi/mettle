import alloc.hash_map.Map
import alloc.vec.{ List, with_capacity }
import nylon_foundation.Span
import nylon_syntax.{ NodeKind, Parsed, SyntaxNode }
import nylon_types.{ DataType, EffectPayload, EnumId, FieldType, ObjectLayout, Pointee, PointerAccess, ProductId, ProductLayout, Scalar, SliceBacking, SliceElement }
import nylon_types.TypeStore
import super.super.{ CheckError, CheckPhase, CheckReason, Declarations, Enumeration, NominalType, ProductApplication, ProductField, ProductHeader, ProductState, SourceModule, annotation_nominal, child, check_template_field, field_layout, has_byte_tail, name, node, nominal_bound, product_field_type, product_member, product_pointee, source_file, sourced_borrow, thin_pointee }
import super.super.syntax_access.unsupported_reason
import super.nominal_types.{ ensure_field_type, sole_view_region }
import super.super.interface_solving.interfaces
import super.type_resolution.{ effect_payload_read_eligible, effect_payload_value_eligible, store_type_copyable_resolved }

fn unsized_union_field(read bytes: [u8], read parsed: Parsed, read header: ProductHeader,
    annotation: SyntaxNode): SyntaxNode? throws CheckError {
    if annotation.kind.is(NodeKind.TypeSlice) { return present(annotation) }
    if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32 {
        let spelling = try name(bytes, parsed, node(parsed, child(parsed, annotation, 0u32)))
        for parameter in header.parameters.as_slice() {
            if parameter.name.as_slice() == spelling.as_slice() && parameter.unsized { return present(annotation) }
        }
    } else if annotation.kind.is(NodeKind.TypeGroup) || annotation.kind.is(NodeKind.TypeOptional) ||
        annotation.kind.is(NodeKind.TypeArgument) {
        if annotation.children.end - annotation.children.begin == 1u32 {
            return try unsized_union_field(bytes, parsed, header, node(parsed, child(parsed, annotation, 0u32)))
        }
    } else if annotation.kind.is(NodeKind.TypeArray) && annotation.children.end - annotation.children.begin == 2u32 {
        return try unsized_union_field(bytes, parsed, header, node(parsed, child(parsed, annotation, 0u32)))
    } else if annotation.kind.is(NodeKind.TypeTuple) || annotation.kind.is(NodeKind.TypeOutcome) ||
        annotation.kind.is(NodeKind.TypeArguments) {
        let arguments = if annotation.kind.is(NodeKind.TypeOutcome) && annotation.children.end - annotation.children.begin == 2u32 {
            node(parsed, child(parsed, annotation, 1u32))
        } else { annotation }
        for index in arguments.children.begin..arguments.children.end {
            let argument = node(parsed, parsed.children[index as usize])
            if let present(unsized) = try unsized_union_field(bytes, parsed, header, argument) { return present(unsized) }
        }
    }
    none
}

fn product_fields(mut store: TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: ProductId): List<ProductField> throws CheckError {
    let source = source_file(sources, owner.module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let header = read declarations[owner.module_index].products[owner.index]
    let members = header.members
    if members.kind.is(NodeKind.Module) { return List<ProductField>() }
    let union_type = node(parsed, header.declaration).kind.is(NodeKind.Union)
    let template = !header.parameters.is_empty()
    var names = Map<List<u8>, Span>()
    var fields = List<ProductField>()
    for index in members.children.begin..members.children.end {
        let id = parsed.children[index as usize]
        let field = node(parsed, id)
        if field.kind.is(NodeKind.Constructor) {
            if template { throw unsupported_reason(field.span, CheckReason.UnsupportedGenericConstructor) }
            continue
        }
        if field.kind.is(NodeKind.Destructor) || field.kind.is(NodeKind.Function) {
            continue
        }
        let (spelling, annotation, exported) = try product_member(bytes, parsed, field)
        if let present(first) = names.insert(spelling.as_slice().to_vec(), node(parsed, id).span) {
            throw CheckError(CheckPhase.Name, field.span, "duplicate field").with_related(present(first))
        }
        if union_type, let present(unsized) = try unsized_union_field(bytes, parsed, header, annotation) {
            throw CheckError(CheckPhase.Type, unsized.span, "union field must have a sized type")
        }
        if template {
            if !header.regions.is_empty(), let present((pointee, origin)) = try sourced_borrow(bytes, parsed, annotation, b"mut") {
                if read bytes[origin.span.begin as usize..origin.span.end as usize] != b"static" &&
                    !header.regions.contains_key(try name(bytes, parsed, origin)) {
                    throw CheckError(CheckPhase.Region, origin.span, "unknown region or view source")
                }
                if header.copyable {
                    throw CheckError(CheckPhase.Type, annotation.span, "a Copy product cannot store an exclusive view")
                }
                try check_template_field(sources, declarations, mounts, libraries, owner, pointee)
                continue
            }
            try check_template_field(sources, declarations, mounts, libraries, owner, annotation)
            continue
        }
        try ensure_field_type(mut store, sources, declarations, mounts, libraries, owner.module_index, present(owner), annotation)
        let field_type = try product_field_type(store, sources, declarations, mounts, libraries, owner.module_index, present(owner), annotation)
        let ft_tid = field_type.id()
        if store.optional_payload_of(DataType.Store(ft_tid)).is_present() || store.callable_of(DataType.Store(ft_tid)).is_present() {
            let header = read declarations[owner.module_index].products[owner.index]
            if header.c_layout { throw unsupported_reason(annotation.span, CheckReason.UnsupportedFieldLayout) }
        }
        if store.is_byte_tail_field(field_type) {
            let header = read declarations[owner.module_index].products[owner.index]
            if header.copyable || header.c_layout || members.children.end - members.children.begin != 1u32 {
                throw unsupported_reason(annotation.span, CheckReason.UnsupportedFieldLayout)
            }
        }
        fields.push(ProductField(take spelling, field_type, 0u64, exported, id))
    }
    fields
}

fn enum_borrow_payload(read bytes: [u8], read parsed: Parsed, read enumeration: Enumeration,
    annotation: SyntaxNode): SyntaxNode? throws CheckError {
    let present((pointee, origin)) = try sourced_borrow(bytes, parsed, annotation, b"read") else { return none }
    if read bytes[origin.span.begin as usize..origin.span.end as usize] == b"static" { return none }
    if !enumeration.regions.contains_key(try name(bytes, parsed, origin)) {
        throw CheckError(CheckPhase.Region, annotation.span, "unknown region or view source")
    }
    present(pointee)
}

// `Value(mut i32 from r)`: an exclusive view payload of a region-parameterized enum.
fn enum_mut_payload(read bytes: [u8], read parsed: Parsed, read enumeration: Enumeration,
    annotation: SyntaxNode): SyntaxNode? throws CheckError {
    let present((pointee, origin)) = try sourced_borrow(bytes, parsed, annotation, b"mut") else { return none }
    if read bytes[origin.span.begin as usize..origin.span.end as usize] == b"static" { return none }
    if !enumeration.regions.contains_key(try name(bytes, parsed, origin)) {
        throw CheckError(CheckPhase.Region, annotation.span, "unknown region or view source")
    }
    if enumeration.copyable {
        throw CheckError(CheckPhase.Type, annotation.span, "a Copy enum cannot store an exclusive view")
    }
    present(pointee)
}

fn check_enum_template(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, owner: usize,
    read item: Enumeration, parameter: SyntaxNode): Unit throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let parameter_name = try name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32)))
    var interface_id: interfaces.InterfaceId? = none
    var unsized = false
    for position in parameter.children.begin + 1u32..parameter.children.end {
        let bounds = node(parsed, parsed.children[position as usize])
        if !bounds.kind.is(NodeKind.Bounds) { throw unsupported_reason(bounds.span, CheckReason.UnsupportedGenericBounds) }
        for at in bounds.children.begin..bounds.children.end {
            let bound = node(parsed, parsed.children[at as usize])
            if read bytes[bound.span.begin as usize..bound.span.end as usize] == b"unsized" {
                unsized = true
            } else {
                if interface_id.is_present() { throw unsupported_reason(bound.span, CheckReason.UnsupportedGenericBounds) }
                let contract = try nominal_bound(sources, declarations, mounts, libraries, owner, bound)
                if !declarations[contract.module_index].interfaces.parent_annotations(contract.index).is_empty() {
                    throw unsupported_reason(bound.span, CheckReason.UnsupportedGenericBounds)
                }
                interface_id = present(contract)
            }
        }
    }
    for variant in item.variants.as_slice() {
        for field in variant.fields.begin..variant.fields.end {
            let annotation = node(parsed, parsed.children[field as usize])
            if let present(target) = try enum_borrow_payload(bytes, parsed, item, annotation) {
                if !target.kind.is(NodeKind.TypeName) || target.children.end - target.children.begin != 1u32 {
                    throw unsupported_reason(target.span, CheckReason.UnsupportedEnumPayload)
                }
                let identifier = node(parsed, child(parsed, target, 0u32))
                if (try name(bytes, parsed, identifier)).as_slice() != parameter_name.as_slice() {
                    throw unsupported_reason(target.span, CheckReason.UnsupportedEnumPayload)
                }
                continue
            }
            if !annotation.kind.is(NodeKind.TypeName) { throw unsupported_reason(annotation.span, CheckReason.UnsupportedEnumPayload) }
            let head = node(parsed, child(parsed, annotation, 0u32))
            if (try name(bytes, parsed, head)).as_slice() != parameter_name.as_slice() { throw unsupported_reason(head.span, CheckReason.UnsupportedEnumPayload) }
            let count = annotation.children.end - annotation.children.begin
            if count != 2u32 {
                if count == 1u32 && unsized {
                    throw CheckError(CheckPhase.Type, annotation.span, "by-value enum payload requires a sized type")
                }
                throw unsupported_reason(annotation.span, CheckReason.UnsupportedEnumPayload)
            }
            let member = node(parsed, child(parsed, annotation, 1u32))
            let present(contract) = interface_id else {
                throw CheckError(CheckPhase.Name, member.span, "associated type requires an interface bound")
            }
            let spelling = try name(bytes, parsed, member)
            let _ = try declarations[contract.module_index].interfaces.associated_index(contract.index, spelling, member.span)
        }
    }
}

fn payload_enum_layout(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut store: TypeStore, id: EnumId): (ObjectLayout, List<List<DataType>>) throws CheckError {
    let source = source_file(sources, id.module_index)
    let item = read declarations[id.module_index].enumerations[id.index]
    let package_mounts = read mounts[sources[id.module_index].package_index]
    // A payload enum is its tag followed by storage shared by every variant, aligned for the
    // most aligned payload and sized for the largest (the LLVM backend's union layout).
    var layout = ProductLayout.new()
    var widest = ObjectLayout(0u64, 1u64)
    var variants = with_capacity<List<DataType>>(item.variants.len())
    if item.application.is_present() {
        let span = node(source.syntax, item.declaration).span
        for variant in item.variants.as_slice() {
            layout = ProductLayout.new()
            var types = with_capacity<DataType>(variant.types.len())
            for field in variant.types.as_slice() {
                if let present(target) = store.product_of(field) {
                    if item.copyable && !declarations[target.module_index].products[target.index].copyable {
                        throw CheckError(CheckPhase.Type, span, "Copy enum payload is not Copy")
                    }
                    if item.copyable && !layouts[target.module_index][target.index].value_eligible {
                        throw unsupported_reason(span, CheckReason.UnsupportedEnumPayload)
                    }
                } else if let present(target) = store.enumeration_of(field) {
                    let payload = read declarations[target.module_index].enumerations[target.index]
                    if item.copyable && !payload.copyable {
                        throw CheckError(CheckPhase.Type, span, "Copy enum payload is not Copy")
                    }
                    if payload.variants.is_empty() { throw unsupported_reason(span, CheckReason.UnsupportedEnumPayload) }
                } else if store.erased_of(field).is_present() || store.read_byte_product_of(field).is_present() ||
                    store.optional_cell_of(field).is_present() || store.is_raw_byte_pointer(field) {
                    throw unsupported_reason(span, CheckReason.UnsupportedEnumPayload)
                } else if store.text_backing_of(field).is_present() {
                    if let present(SliceBacking.Static) = store.text_backing_of(field) {}
                    else { throw unsupported_reason(span, CheckReason.UnsupportedEnumPayload) }
                } else if store.tracked_slice_of(field).is_present() {
                    if !store.is_static_bytes_data(field) { throw unsupported_reason(span, CheckReason.UnsupportedEnumPayload) }
                } else if store.mutable_bytes_of(field).is_present() || store.region_product_of(field).is_present() ||
                    store.exclusive_byte_descriptor_of(field).is_present() {
                    throw unsupported_reason(span, CheckReason.UnsupportedEnumPayload)
                } else if field.scalar().is_none() && store.byte_slice_pointer_of(field).is_none() &&
                    store.callable_of(field).is_none() && store.optional_payload_of(field).is_none() &&
                    store.array_of(field).is_none() && store.outcome_of(field).is_none() {
                    let fid = field.id()
                    if item.copyable && !store.is_copy(fid) {
                        throw CheckError(CheckPhase.Type, span, "Copy enum payload is not Copy")
                    }
                }
                let field_type = FieldType.Store(field.id())
                let present(_) = layout.append(try field_layout(layouts, declarations, store, field_type, span)) else {
                    throw CheckError(CheckPhase.Type, span, "enum size exceeds target address space")
                }
                types.push(field)
            }
            widest = widest_variant(widest, layout.finish())
            variants.push(take types)
        }
        return (finish_widest(widest, item.representation.hosted_layout()), take variants)
    }
    for variant in item.variants.as_slice() {
        layout = ProductLayout.new()
        let fields = variant.fields
        var types = with_capacity<DataType>((fields.end - fields.begin) as usize)
        var field_nodes = List<SyntaxNode>()
        for field in fields.begin..fields.end {
            let entry = node(source.syntax, source.syntax.children[field as usize])
            if entry.kind.is(NodeKind.Members) {
                for member_pos in entry.children.begin..entry.children.end {
                    let member = node(source.syntax, source.syntax.children[member_pos as usize])
                    let (_, field_annotation, _) = try product_member(source.bytes.as_slice(), source.syntax, member)
                    field_nodes.push(field_annotation)
                }
            } else {
                field_nodes.push(entry)
            }
        }
        for annotation in field_nodes.as_slice() {
            if let present(pointee) = try enum_borrow_payload(source.bytes.as_slice(), source.syntax, item, annotation) {
                let is_text = if pointee.kind.is(NodeKind.TypeName),
                    let present(NominalType.Text) = try annotation_nominal(sources, declarations, package_mounts, libraries, id.module_index, pointee) {
                    true
                } else { false }
                if pointee.kind.is(NodeKind.TypeSlice) || pointee.kind.is(NodeKind.TypeErased) || is_text {
                    let present(_) = layout.append(ObjectLayout(16u64, 8u64)) else {
                        throw CheckError(CheckPhase.Type, annotation.span, "enum size exceeds target address space")
                    }
                    types.push(store.byte_slice_pointer(PointerAccess.Read))
                    continue
                }
                let target = try product_pointee(sources, declarations, package_mounts, libraries, id.module_index, none, pointee)
                // A viewed scalar payload (`Value(read i32 from r)`) is a thin read pointer.
                if let Pointee.Scalar(scalar) = target, scalar.has_scalar_storage() {
                    let present(_) = layout.append(ObjectLayout(8u64, 8u64)) else {
                        throw CheckError(CheckPhase.Type, annotation.span, "enum size exceeds target address space")
                    }
                    types.push(store.ensure_place(Pointee.Scalar(scalar), PointerAccess.Read))
                    continue
                }
                let Pointee.Product(product) = target else { throw unsupported_reason(pointee.span, CheckReason.UnsupportedEnumPayload) }
                let fat = has_byte_tail(store, layouts[product.module_index][product.index])
                let present(_) = layout.append(ObjectLayout(if fat { 16u64 } else { 8u64 }, 8u64)) else {
                    throw CheckError(CheckPhase.Type, annotation.span, "enum size exceeds target address space")
                }
                types.push(if fat { store.read_byte_product(product) } else { store.place(Pointee.Product(product), PointerAccess.Read) })
                continue
            }
            if let present(pointee) = try enum_mut_payload(source.bytes.as_slice(), source.syntax, item, annotation) {
                // A mutably viewed scalar or product payload is a thin mut pointer.
                let target = try product_pointee(sources, declarations, package_mounts, libraries, id.module_index, none, pointee)
                let exclusive = if let Pointee.Scalar(scalar) = target {
                    if !scalar.has_scalar_storage() { throw unsupported_reason(pointee.span, CheckReason.UnsupportedEnumPayload) }
                    store.ensure_place(Pointee.Scalar(scalar), PointerAccess.Mut)
                } else if let Pointee.Product(product) = target {
                    if has_byte_tail(store, layouts[product.module_index][product.index]) { throw unsupported_reason(pointee.span, CheckReason.UnsupportedEnumPayload) }
                    store.ensure_place(Pointee.Product(product), PointerAccess.Mut)
                } else { throw unsupported_reason(pointee.span, CheckReason.UnsupportedEnumPayload) }
                let present(_) = layout.append(ObjectLayout(8u64, 8u64)) else {
                    throw CheckError(CheckPhase.Type, annotation.span, "enum size exceeds target address space")
                }
                types.push(exclusive)
                continue
            }
            try ensure_field_type(mut store, sources, declarations, package_mounts, libraries, id.module_index, none, annotation)
            let ty = try product_field_type(store, sources, declarations, package_mounts, libraries, id.module_index, none, annotation, !item.copyable)
            let tid = ty.id()
            let dt = DataType.Store(tid)
            let field_type = if let present(scalar) = dt.scalar() {
                if scalar.is(Scalar.Never) { throw unsupported_reason(annotation.span, CheckReason.UnsupportedEnumPayload) }
                dt
            } else if let present(target) = store.enumeration_of(dt) {
                let payload = read declarations[target.module_index].enumerations[target.index]
                if item.copyable && !payload.copyable {
                    throw CheckError(CheckPhase.Type, annotation.span, "Copy enum payload is not Copy")
                }
                if payload.variants.is_empty() { throw unsupported_reason(annotation.span, CheckReason.UnsupportedEnumPayload) }
                dt
            } else if let present(target) = store.product_of(dt) {
                if item.copyable && !declarations[target.module_index].products[target.index].copyable {
                    throw CheckError(CheckPhase.Type, annotation.span, "Copy enum payload is not Copy")
                }
                if item.copyable && !layouts[target.module_index][target.index].value_eligible {
                    throw unsupported_reason(annotation.span, CheckReason.UnsupportedEnumPayload)
                }
                dt
            } else if let present(payload) = store.optional_payload_of(dt) {
                if let nylon_types.CopyPayload.Product(target) = payload,
                    item.copyable && !layouts[target.module_index][target.index].value_eligible { throw unsupported_reason(annotation.span, CheckReason.UnsupportedEnumPayload) }
                dt
            } else if let present((_, shape)) = store.field_erased_pointer_of(ty) {
                store.erased_data(shape)
            } else if store.text_backing_of(dt).is_present() || store.is_static_bytes_data(dt) ||
                store.byte_slice_pointer_of(dt).is_present() || store.array_of(dt).is_present() ||
                store.outcome_of(dt).is_present() || store.callable_of(dt).is_present() {
                dt
            } else if store.field_pointer_of(ty).is_present() {
                dt
            } else {
                if store.is_byte_tail_field(ty) || store.is_mutable_region_bytes_field(ty) ||
                    store.field_region_product_of(ty).is_present() || store.field_erased_mut_write_of(ty).is_present() ||
                    store.tracked_slice_of(dt).is_present() {
                    throw unsupported_reason(annotation.span, CheckReason.UnsupportedEnumPayload)
                }
                if item.copyable && !store.is_copy(tid) {
                    throw CheckError(CheckPhase.Type, annotation.span, "Copy enum payload is not Copy")
                }
                dt
            }
            let present(_) = layout.append(try field_layout(layouts, declarations, store, ty, annotation.span)) else {
                throw CheckError(CheckPhase.Type, annotation.span, "enum size exceeds target address space")
            }
            types.push(field_type)
        }
        widest = widest_variant(widest, layout.finish())
        variants.push(take types)
    }
    (finish_widest(widest, item.representation.hosted_layout()), take variants)
}

fn widest_variant(widest: ObjectLayout, variant: ObjectLayout): ObjectLayout {
    ObjectLayout(if variant.size > widest.size { variant.size } else { widest.size },
        if variant.alignment > widest.alignment { variant.alignment } else { widest.alignment })
}

// The variants' fields start at the first offset after the tag aligned for every variant.
fn finish_widest(widest: ObjectLayout, tag: ObjectLayout): ObjectLayout {
    let alignment = if tag.alignment > widest.alignment { tag.alignment } else { widest.alignment }
    let start = (tag.size + alignment - 1u64) / alignment * alignment
    ObjectLayout((start + widest.size + alignment - 1u64) / alignment * alignment, alignment)
}

internal copy type LayoutFrame {
    id: ProductId
    next: usize
    layout: ProductLayout
}

internal copy enum LayoutWork {
    StartProduct(ProductId, Span), Product(LayoutFrame), StartEnum(EnumId, Span), FinishEnum(EnumId)
}

copy enum StorageGate {
    Value(ProductId), Read(ProductId), Thin(ProductId), Enumeration(EnumId)
}

copy enum StorageUser {
    Product(ProductId, bool, bool), Enumeration(EnumId)
}

fn storage_gate_open(read store: nylon_types.TypeStore, gate: StorageGate, read states: List<List<ProductState>>,
    read declarations: List<Declarations>): bool {
    match gate {
        StorageGate.Value(id) => states[id.module_index][id.index].value_eligible,
        StorageGate.Read(id) => states[id.module_index][id.index].read_eligible,
        StorageGate.Thin(id) => thin_pointee(store, Pointee.Product(id), states),
        StorageGate.Enumeration(id) => declarations[id.module_index].enumerations[id.index].value_eligible
    }
}

fn storage_gate_key(gate: StorageGate): (usize, usize, bool) {
    match gate {
        StorageGate.Value(id) | StorageGate.Read(id) | StorageGate.Thin(id) => (id.module_index, id.index, false),
        StorageGate.Enumeration(id) => (id.module_index, id.index, true)
    }
}

fn add_storage_dependency(read store: nylon_types.TypeStore, mut users: Map<(usize, usize, bool), List<(StorageGate, StorageUser)>>,
    gate: StorageGate, user: StorageUser, read states: List<List<ProductState>>,
    read declarations: List<Declarations>): Unit {
    if !storage_gate_open(store, gate, states, declarations) { return }
    let key = storage_gate_key(gate)
    let present(edges) = users.get_mut(key) else {
        let _ = users.insert(key, alloc.vec.from_array([(gate, user)]))
        return
    }
    edges.push((gate, user))
}

fn prune_product_storage(read store: nylon_types.TypeStore, mut states: List<List<ProductState>>, mut declarations: List<Declarations>): Unit {
    var invalid = List<StorageUser>()
    for owner in 0usize..states.len() {
        for index in 0usize..states[owner].len() {
            let state = read states[owner][index]
            if !state.value_eligible && !state.read_eligible && state.region_field.is_none() { continue }
            for field in state.fields.as_slice() {
                let unsupported_reference = if let present(pointer) = store.field_pointer_of(field.field_type),
                    let Pointee.Product(target) = pointer.pointee {
                    !thin_pointee(store, Pointee.Product(target), states)
                } else if let present((target, _, PointerAccess.Read)) = store.field_region_product_of(field.field_type) {
                    !states[target.module_index][target.index].read_eligible
                } else if let present((target, _, PointerAccess.Mut)) = store.field_region_product_of(field.field_type) {
                    !thin_pointee(store, Pointee.Product(target), states)
                } else { false }
                if unsupported_reference {
                    invalid.push(StorageUser.Product(ProductId(owner, index), true, true))
                    break
                }
            }
        }
    }
    if invalid.is_empty() { return }
    var users = Map<(usize, usize, bool), List<(StorageGate, StorageUser)>>()
    for owner in 0usize..states.len() {
        for index in 0usize..states[owner].len() {
            let id = ProductId(owner, index)
            let state = read states[owner][index]
            if !state.value_eligible && !state.read_eligible && state.region_field.is_none() { continue }
            let read_needs_value = declarations[owner].products[index].destructor.is_present()
            let both = StorageUser.Product(id, true, true)
            for field in state.fields.as_slice() {
                if let present(pointer) = store.field_pointer_of(field.field_type),
                    let Pointee.Product(target) = pointer.pointee {
                    add_storage_dependency(store, mut users, StorageGate.Thin(target), both, states, declarations)
                } else if let present((target, _, PointerAccess.Read)) = store.field_region_product_of(field.field_type) {
                    add_storage_dependency(store, mut users, StorageGate.Read(target), both, states, declarations)
                } else if let present((target, _, PointerAccess.Mut)) = store.field_region_product_of(field.field_type) {
                    add_storage_dependency(store, mut users, StorageGate.Thin(target), both, states, declarations)
                } else {
                    let ft_tid = field.field_type.id()
                    let dt = DataType.Store(ft_tid)
                    if let present(nylon_types.CopyPayload.Product(target)) = store.optional_payload_of(dt) {
                        add_storage_dependency(store, mut users, StorageGate.Value(target), both, states, declarations)
                    } else if let present(target) = store.product_of(dt) {
                        add_storage_dependency(store, mut users, StorageGate.Value(target),
                            StorageUser.Product(id, true, read_needs_value), states, declarations)
                        if !read_needs_value && state.read_eligible {
                            add_storage_dependency(store, mut users, StorageGate.Read(target),
                                StorageUser.Product(id, false, true), states, declarations)
                        }
                    } else if let present(target) = store.enumeration_of(dt) {
                        add_storage_dependency(store, mut users, StorageGate.Enumeration(target), both, states, declarations)
                    } else if let present(nylon_types.CopyPayload.Enumeration(target)) = store.optional_payload_of(dt) {
                        add_storage_dependency(store, mut users, StorageGate.Enumeration(target), both, states, declarations)
                    } else if let present(outcome) = store.outcome_of(dt) {
                        for arm in [outcome.ok, outcome.err] {
                            match arm {
                                EffectPayload.Value(nylon_types.CopyPayload.Product(target)) => {
                                    add_storage_dependency(store, mut users, StorageGate.Value(target),
                                        StorageUser.Product(id, true, read_needs_value), states, declarations)
                                    if !read_needs_value && state.read_eligible {
                                        add_storage_dependency(store, mut users, StorageGate.Read(target),
                                            StorageUser.Product(id, false, true), states, declarations)
                                    }
                                },
                                EffectPayload.Optional(nylon_types.CopyPayload.Product(target)) =>
                                    add_storage_dependency(store, mut users, StorageGate.Value(target), both, states, declarations),
                                EffectPayload.Value(nylon_types.CopyPayload.Enumeration(target)) | EffectPayload.Optional(nylon_types.CopyPayload.Enumeration(target)) =>
                                    add_storage_dependency(store, mut users, StorageGate.Enumeration(target), both, states, declarations),
                                _ => {}
                            }
                        }
                    }
                }
            }
        }
        for index in 0usize..declarations[owner].enumerations.len() {
            let item = read declarations[owner].enumerations[index]
            if !item.value_eligible { continue }
            let user = StorageUser.Enumeration(EnumId(owner, index))
            for variant in item.variants.as_slice() {
                for field in variant.types.as_slice() {
                    if let present(target) = store.product_of(field) {
                        add_storage_dependency(store, mut users, StorageGate.Read(target), user, states, declarations)
                    } else if let present(target) = store.enumeration_of(field) {
                        add_storage_dependency(store, mut users, StorageGate.Enumeration(target), user, states, declarations)
                    } else if let present(payload) = store.optional_payload_of(field) {
                        let gate = match payload {
                            nylon_types.CopyPayload.Product(target) => StorageGate.Read(target),
                            nylon_types.CopyPayload.Enumeration(target) => StorageGate.Enumeration(target),
                            _ => { continue }
                        }
                        add_storage_dependency(store, mut users, gate, user, states, declarations)
                    }
                }
            }
        }
    }
    while let present(user) = invalid.pop() {
        let key = match user {
            StorageUser.Product(id, value, readable) => {
                let state = mut states[id.module_index][id.index]
                if !(value && (state.value_eligible || state.region_field.is_present())) &&
                    !(readable && state.read_eligible) { continue }
                if value { state.value_eligible = false; state.region_field = none }
                if readable { state.read_eligible = false }
                (id.module_index, id.index, false)
            },
            StorageUser.Enumeration(id) => {
                if !declarations[id.module_index].enumerations[id.index].value_eligible { continue }
                declarations[id.module_index].enumerations[id.index].value_eligible = false
                (id.module_index, id.index, true)
            }
        }
        if let present(edges) = users.get(key) {
            for (gate, dependent) in edges.as_slice() {
                if !storage_gate_open(store, gate, states, declarations) { invalid.push(dependent) }
            }
        }
    }
}

internal fn layout_products(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut store: TypeStore): List<List<ProductState>> throws CheckError {
    var states = List<List<ProductState>>()
    var enum_entered = List<List<bool>>()
    var work = List<LayoutWork>()
    for module_index in 0usize..sources.len() {
        let package_mounts = read mounts[sources[module_index].package_index]
        let parsed = read source_file(sources, module_index).syntax
        var products = List<ProductState>()
        // Starts are merged by declaration position so a recursion is reported at the field that closes it.
        var product_starts = List<(ProductId, Span)>()
        var enum_starts = List<(EnumId, Span)>()
        for index in 0usize..declarations[module_index].products.len() {
            let fields = if declarations[module_index].products[index].application.is_present() {
                product_application_fields(mut declarations[module_index].products[index])
            } else {
                let tuple = core.mem.replace(mut declarations[module_index].products[index].tuple_fields, none)
                match take tuple {
                    present(fields) => take fields,
                    none => try product_fields(mut store, sources, declarations, package_mounts, libraries, ProductId(module_index, index))
                }
            }
            let header = read declarations[module_index].products[index]
            if header.parameters.is_empty() {
                product_starts.push((ProductId(module_index, index), node(parsed, header.declaration).span))
            }
            // Several regions whose views all come from one region lay out like a one-region product;
            // the field types already name that view region as slot 0 (`sole_view_region`).
            var sole_view = false
            if header.regions.len() > 1usize {
                sole_view = (try sole_view_region(sources, declarations, ProductId(module_index, index))).is_present()
            }
            var regional = (header.regions.len() == 1usize || sole_view) && !header.c_layout && !fields.is_empty()
            var exclusive = false
            if regional {
                for field in fields.as_slice() {
                    let ft = field.field_type
                    let ft_tid = ft.id()
                    let dt = DataType.Store(ft_tid)
                    if (if let present((_, 0usize, PointerAccess.Mut)) = store.field_region_product_of(ft) { true } else { false }) ||
                        (if let present((_, 0usize)) = store.field_erased_mut_write_of(ft) { true } else { false }) {
                        exclusive = true
                    } else if let present((_, 0usize, PointerAccess.Read)) = store.field_region_product_of(ft) {
                    } else if let present((_, SliceBacking.Parameter(0usize))) = store.field_slice_of(ft) {
                    } else if let present(SliceBacking.Parameter(0usize)) = store.text_backing_of(dt) {
                    } else if store.product_of(dt).is_present() || dt.scalar().is_present() ||
                        store.enumeration_of(dt).is_present() || store.array_of(dt).is_present() ||
                        store.is_static_bytes_data(dt) ||
                        (if let present(SliceBacking.Static | SliceBacking.Anonymous) = store.text_backing_of(dt) { true } else { false }) ||
                        store.optional_payload_of(dt).is_present() ||
                        (!store.field_region_product_of(ft).is_present() && !store.field_erased_mut_write_of(ft).is_present() &&
                         !store.field_slice_of(ft).is_present() && !store.text_backing_of(dt).is_present() &&
                         !store.is_byte_tail_field(ft) && !store.is_mutable_region_bytes_field(ft) &&
                         !store.byte_slice_pointer_of(dt).is_present() && !store.outcome_of(dt).is_present() &&
                         !store.callable_of(dt).is_present() && !store.field_erased_pointer_of(ft).is_present()) {
                    } else { regional = false; break }
                }
            }
            // A destructor keeps a readonly view holder out of region products, but the holder stays
            // readable owned storage; `finish_product_layouts` settles it once the field types are known
            // (see `read_view_owner`).
            let views = regional
            regional = regional && (exclusive || header.destructor.is_none())
            products.push(ProductState(take fields, none, false,
                header.copyable && !header.c_layout && header.regions.len() <= 1usize && header.parameters.is_empty(),
                header.parameters.is_empty() && (header.readable_storage() || regional || views),
                none))
        }
        states.push(take products)
        var entered = List<bool>()
        for index in 0usize..declarations[module_index].enumerations.len() {
            let item = read declarations[module_index].enumerations[index]
            if let present(parameter) = item.type_parameter {
                try check_enum_template(sources, declarations, mounts[sources[module_index].package_index],
                    libraries, module_index, item, parameter)
            } else if item.parameters.is_empty() && item.has_payloads {
                enum_starts.push((EnumId(module_index, index), node(parsed, item.declaration).span))
            }
            entered.push(false)
        }
        enum_entered.push(take entered)
        var next_product = 0usize
        var next_enum = 0usize
        while next_product < product_starts.len() || next_enum < enum_starts.len() {
            let product_first = next_enum == enum_starts.len() || (next_product < product_starts.len() &&
                product_starts[next_product].1.begin <= enum_starts[next_enum].1.begin)
            if product_first {
                let (id, span) = product_starts[next_product]
                work.push(LayoutWork.StartProduct(id, span))
                next_product += 1usize
            } else {
                let (id, span) = enum_starts[next_enum]
                work.push(LayoutWork.StartEnum(id, span))
                next_enum += 1usize
            }
        }
    }
    work.reverse()
    try finish_product_layouts(sources, mut declarations, mounts, libraries, mut store, mut states, mut enum_entered, mut work)
    prune_product_storage(store, mut states, mut declarations)
    for owner in 0usize..states.len() {
        for index in 0usize..states[owner].len() {
            if states[owner][index].region_field.is_none() { continue }
            var valid = true
            for field in states[owner][index].fields.as_slice() {
                if let present((Pointee.Product(element), SliceBacking.Parameter(_))) = store.field_slice_of(field.field_type),
                    !states[element.module_index][element.index].read_eligible {
                    valid = false
                    break
                }
            }
            if !valid { states[owner][index].region_field = none }
        }
    }
    states
}

internal fn product_application_fields(mut header: ProductHeader): List<ProductField> {
    let application = core.mem.replace(mut header.application, none).or_panic()
    let fields = take application.fields
    header.application = present(ProductApplication(application.origin, take application.arguments,
        List<ProductField>(), application.span))
    fields
}

// The innermost field or variant declaration around a recursive use: a cycle through a tuple
// component or an enum payload is reported at the member that stores it.
fn recursion_span(read sources: List<SourceModule>, span: Span): Span {
    let parsed = read source_file(sources, span.source as usize).syntax
    var best = span
    var found = false
    for item in parsed.nodes.as_slice() {
        if !item.kind.is(NodeKind.FieldDeclaration) && !item.kind.is(NodeKind.VariantDeclaration) { continue }
        if item.span.begin > span.begin || span.end > item.span.end { continue }
        if !found || item.span.end - item.span.begin < best.end - best.begin {
            best = item.span
            found = true
        }
    }
    best
}

// A product with a destructor whose only views are readonly product views (`read X from r`) holds
// them as plain read places: it is an ordinary owned value (an error payload such as
// `PoisonError<MutexGuard<T>>` can carry it), and IR has no readonly region product with a
// destructor. Exclusive views, slices, text and nested region products keep the region field.
fn read_view_owner(read store: TypeStore, read states: List<List<ProductState>>, id: ProductId): bool {
    let state = read states[id.module_index][id.index]
    var found = false
    for field in state.fields.as_slice() {
        let ft = field.field_type
        let dt = DataType.Store(ft.id())
        if let present((_, 0usize, PointerAccess.Read)) = store.field_region_product_of(ft) {
            found = true
        } else if store.field_region_product_of(ft).is_present() || store.field_erased_mut_write_of(ft).is_present() ||
            store.is_byte_tail_field(ft) || store.is_mutable_region_bytes_field(ft) {
            return false
        } else if let present((_, SliceBacking.Parameter(_))) = store.field_slice_of(ft) {
            return false
        } else if let present(SliceBacking.Parameter(_)) = store.text_backing_of(dt) {
            return false
        } else if let present(target) = store.product_of(dt), states[target.module_index][target.index].region_field.is_present() {
            return false
        } else if let present(pointer) = store.field_pointer_of(ft), let Pointee.Scalar(_) = pointer.pointee {
            // An atomic view (`read AtomicU32 from r`) is a scalar thin pointer, which a destructor
            // body cannot use natively yet; such a holder keeps its earlier treatment.
            return false
        }
    }
    found
}

// An exclusive view (`mut X from r`, an erased writer) lets a product with a destructor stay a
// region product: the source loan covers the holder's destruction.
fn exclusive_view_holder(read store: TypeStore, read states: List<List<ProductState>>, id: ProductId): bool {
    let state = read states[id.module_index][id.index]
    for field in state.fields.as_slice() {
        if let present((_, 0usize, PointerAccess.Mut)) = store.field_region_product_of(field.field_type) { return true }
        if let present((_, 0usize)) = store.field_erased_mut_write_of(field.field_type) { return true }
    }
    false
}

internal fn finish_product_layouts(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut store: TypeStore,
    mut states: List<List<ProductState>>, mut enum_entered: List<List<bool>>, mut work: List<LayoutWork>): Unit throws CheckError {
    while let present(task) = work.pop() {
        match task {
            LayoutWork.StartProduct(id, span) => {
                let state = read states[id.module_index][id.index]
                if state.layout.is_present() || has_byte_tail(store, state) { continue }
                if state.entered { throw CheckError(CheckPhase.Type, recursion_span(sources, span), "recursive by-value product has no finite layout") }
                states[id.module_index][id.index].entered = true
                work.push(LayoutWork.Product(LayoutFrame(id, 0usize, ProductLayout.new())))
            },
            LayoutWork.StartEnum(id, span) => {
                let item = read declarations[id.module_index].enumerations[id.index]
                if item.payload_layout.is_present() { continue }
                if enum_entered[id.module_index][id.index] {
                    throw CheckError(CheckPhase.Type, recursion_span(sources, span), "recursive by-value product has no finite layout")
                }
                enum_entered[id.module_index][id.index] = true
                work.push(LayoutWork.FinishEnum(id))
                if item.application.is_present() {
                    for variant in item.variants.as_slice() {
                        for field in variant.types.as_slice() {
                            if let present(target) = store.product_of(field) {
                                work.push(LayoutWork.StartProduct(target, span))
                            } else if let present(target) = store.enumeration_of(field) {
                                if declarations[target.module_index].enumerations[target.index].has_payloads {
                                    work.push(LayoutWork.StartEnum(target, span))
                                }
                            } else if let present(payload) = store.optional_payload_of(field) {
                                match payload {
                                    nylon_types.CopyPayload.Product(target) =>
                                        work.push(LayoutWork.StartProduct(target, span)),
                                    nylon_types.CopyPayload.Enumeration(target) => {
                                        if declarations[target.module_index].enumerations[target.index].has_payloads {
                                            work.push(LayoutWork.StartEnum(target, span))
                                        }
                                    },
                                    _ => {}
                                }
                            }
                        }
                    }
                    continue
                }
                let source = source_file(sources, id.module_index)
                let parsed = read source.syntax
                let package_mounts = read mounts[sources[id.module_index].package_index]
                for variant in item.variants.as_slice() {
                    var field_nodes = List<SyntaxNode>()
                    for field in variant.fields.begin..variant.fields.end {
                        let entry = node(parsed, parsed.children[field as usize])
                        if entry.kind.is(NodeKind.Members) {
                            for member_pos in entry.children.begin..entry.children.end {
                                let member = node(parsed, parsed.children[member_pos as usize])
                                let (_, field_annotation, _) = try product_member(source.bytes.as_slice(), parsed, member)
                                field_nodes.push(field_annotation)
                            }
                        } else {
                            field_nodes.push(entry)
                        }
                    }
                    for annotation in field_nodes.as_slice() {
                        if (try enum_borrow_payload(source.bytes.as_slice(), parsed, item, annotation)).is_present() { continue }
                        if (try enum_mut_payload(source.bytes.as_slice(), parsed, item, annotation)).is_present() { continue }
                        try ensure_field_type(mut store, sources, declarations, package_mounts, libraries, id.module_index, none, annotation)
                        let ft = try product_field_type(store, sources, declarations, package_mounts, libraries,
                            id.module_index, none, annotation, !item.copyable)
                        let ft_tid = ft.id()
                        let dt = DataType.Store(ft_tid)
                        if let present(target) = store.product_of(dt) {
                            work.push(LayoutWork.StartProduct(target, annotation.span))
                        } else if let present(nylon_types.CopyPayload.Product(target)) = store.optional_payload_of(dt) {
                            work.push(LayoutWork.StartProduct(target, annotation.span))
                        } else if let present(target) = store.enumeration_of(dt) {
                            if declarations[target.module_index].enumerations[target.index].has_payloads {
                                work.push(LayoutWork.StartEnum(target, annotation.span))
                            }
                        } else if let present(nylon_types.CopyPayload.Enumeration(target)) = store.optional_payload_of(dt) {
                            if declarations[target.module_index].enumerations[target.index].has_payloads {
                                work.push(LayoutWork.StartEnum(target, annotation.span))
                            }
                        }
                    }
                }
            },
            LayoutWork.FinishEnum(id) => {
                let (layout, variants) = try payload_enum_layout(sources, declarations, states, mounts, libraries, mut store, id)
                var eligible = declarations[id.module_index].enumerations[id.index].regions.is_empty()
                for types in variants.as_slice() {
                    for field in types.as_slice() {
                        if let present(target) = store.product_of(field) {
                            let state = read states[target.module_index][target.index]
                            if !state.read_eligible || state.layout.is_none() { eligible = false }
                        } else if let present(target) = store.enumeration_of(field) {
                            if !declarations[target.module_index].enumerations[target.index].value_eligible { eligible = false }
                        } else if let present(payload) = store.optional_payload_of(field) {
                            if let nylon_types.CopyPayload.Product(target) = payload {
                                let state = read states[target.module_index][target.index]
                                if !state.read_eligible || state.layout.is_none() { eligible = false }
                            }
                            if let nylon_types.CopyPayload.Enumeration(target) = payload,
                                !declarations[target.module_index].enumerations[target.index].value_eligible { eligible = false }
                        }
                    }
                }
                declarations[id.module_index].enumerations[id.index].value_eligible = eligible
                declarations[id.module_index].enumerations[id.index].payload_layout = present(layout)
                var ordinal = 0usize
                for types in take variants {
                    declarations[id.module_index].enumerations[id.index].variants[ordinal].types = take types
                    ordinal += 1usize
                }
            },
            LayoutWork.Product(current) => {
                var frame = current
                let id = frame.id
                let next = frame.next
                if next == states[id.module_index][id.index].fields.len() {
                    let header = read declarations[id.module_index].products[id.index]
                    if let present(app) = header.application.as_view() {
                        let source = source_file(sources, id.module_index)
                        let parsed = read source.syntax
                        let item = node(parsed, header.declaration)
                        var count = 0u32
                        while count < item.children.end - item.children.begin &&
                            node(parsed, child(parsed, item, count)).kind.is(NodeKind.Attribute) { count += 1u32 }
                        if count != 0u32, let present(rep) = try super.nominal_types.layout_representation(
                            source.bytes.as_slice(), parsed, item, count),
                            read source.bytes.as_slice()[rep.begin as usize..rep.end as usize] == b"transparent" {
                            var relevant = false
                            for index in 0usize..next {
                                let ty = states[id.module_index][id.index].fields[index].field_type
                                let layout = try field_layout(states, declarations, store, ty, app.span)
                                if layout.size != 0u64 || layout.alignment != 1u64 {
                                    if relevant {
                                        throw CheckError(CheckPhase.Attribute, app.span,
                                            "object layout cannot be established for this representation")
                                    }
                                    relevant = true
                                }
                                states[id.module_index][id.index].fields[index].offset = 0u64
                            }
                        }
                    }
                    states[id.module_index][id.index].layout = present(frame.layout.finish())
                    let view_owner = header.destructor.is_present() && !header.c_layout &&
                        states[id.module_index][id.index].region_field.is_present() && read_view_owner(store, states, id)
                    if view_owner {
                        states[id.module_index][id.index].region_field = none
                    } else if header.destructor.is_present() && !header.regions.is_empty() && !exclusive_view_holder(store, states, id) {
                        // Any other view (a slice, text or nested region product) with a destructor stays
                        // unsupported storage.
                        states[id.module_index][id.index].read_eligible = false
                    }
                    if !states[id.module_index][id.index].value_eligible &&
                        !states[id.module_index][id.index].read_eligible {
                        states[id.module_index][id.index].region_field = none
                    }
                    // A product whose regions only mark empty fields (scalars plus zero-sized markers such as
                    // Phantom<read u8 from r>) holds no view, so it stays a plain value.
                    var marker_only = states[id.module_index][id.index].region_field.is_none() &&
                        states[id.module_index][id.index].value_eligible
                    if marker_only, !declarations[id.module_index].products[id.index].regions.is_empty() {
                        var marked = false
                        for field in states[id.module_index][id.index].fields.as_slice() {
                            let field_dt = DataType.Store(field.field_type.id())
                            if field_dt.scalar().is_present() { continue }
                            if let present(target) = store.product_of(field_dt),
                                states[target.module_index][target.index].fields.is_empty(),
                                states[target.module_index][target.index].value_eligible,
                                let present(marker_layout) = states[target.module_index][target.index].layout,
                                marker_layout.size == 0u64 {
                                marked = true
                                continue
                            }
                            marker_only = false
                            break
                        }
                        marker_only = marker_only && marked
                    }
                    if !declarations[id.module_index].products[id.index].regions.is_empty() && !marker_only {
                        states[id.module_index][id.index].value_eligible = false
                        if states[id.module_index][id.index].region_field.is_none() && !view_owner {
                            states[id.module_index][id.index].read_eligible = false
                        }
                    }
                    continue
                }
                let field_type = states[id.module_index][id.index].fields[next].field_type
                let ft_tid = field_type.id()
                let ft_dt = DataType.Store(ft_tid)
                let declaration = states[id.module_index][id.index].fields[next].declaration
                let parsed = read source_file(sources, id.module_index).syntax
                let span = node(parsed, declaration).span
                let union_node = node(parsed, declarations[id.module_index].products[id.index].declaration)
                let dependency: ProductId? = if let present(target) = store.product_of(ft_dt) {
                    present(target)
                } else if let present((target, _)) = store.region_product_of(ft_dt) {
                    present(target)
                } else if let present(nylon_types.CopyPayload.Product(target)) = store.optional_payload_of(ft_dt) {
                    present(target)
                } else if let present((target, _)) = store.field_erased_mut_write_of(field_type) {
                    present(target)
                } else { none }
                if let present(target) = dependency {
                    let target_state = read states[target.module_index][target.index]
                    if has_byte_tail(store, target_state) {
                        if union_node.kind.is(NodeKind.Union) { throw CheckError(CheckPhase.Type, span, "union field must have a sized type") }
                        throw unsupported_reason(span, CheckReason.UnsupportedProductLayout)
                    }
                    if target_state.layout.is_none() {
                        work.push(LayoutWork.Product(frame))
                        work.push(LayoutWork.StartProduct(target, span))
                        continue
                    }
                    if declarations[id.module_index].products[id.index].copyable &&
                        !declarations[target.module_index].products[target.index].copyable {
                        let decl_span = node(source_file(sources, id.module_index).syntax,
                            declarations[id.module_index].products[id.index].declaration).span
                        throw CheckError(CheckPhase.Type, decl_span, "Copy product field is not Copy")
                    }
                    if store.optional_payload_of(ft_dt).is_present(),
                        declarations[id.module_index].products[id.index].copyable && !target_state.value_eligible {
                        throw unsupported_reason(span, CheckReason.UnsupportedProductLayout)
                    }
                    // An application of a region-free template (`Holder<Src<region r>>`) that stores a region
                    // product by value carries that product's region, like a declared one-region holder.
                    let lifted = if let present(app) = declarations[id.module_index].products[id.index].application.as_view() {
                        declarations[id.module_index].products[id.index].regions.is_empty() &&
                            declarations[app.origin.module_index].products[app.origin.index].regions.is_empty()
                    } else { false }
                    if target_state.region_field.is_present(),
                        store.product_of(ft_dt).is_present(),
                        states[id.module_index][id.index].region_field.is_none(),
                        (declarations[id.module_index].products[id.index].regions.len() == 1usize || lifted) {
                        states[id.module_index][id.index].region_field = present(next)
                    }
                    if let present((_, 0usize)) = store.field_erased_mut_write_of(field_type),
                        states[id.module_index][id.index].region_field.is_none() {
                        states[id.module_index][id.index].region_field = present(next)
                    }
                }
                if let present(outcome) = store.outcome_of(ft_dt) {
                    var waiting = false
                    for arm in [outcome.ok, outcome.err] {
                        match arm {
                            EffectPayload.Value(nylon_types.CopyPayload.Product(target)) | EffectPayload.Optional(nylon_types.CopyPayload.Product(target)) => {
                                let target_state = read states[target.module_index][target.index]
                                if has_byte_tail(store, target_state) {
                                    if union_node.kind.is(NodeKind.Union) { throw CheckError(CheckPhase.Type, span, "union field must have a sized type") }
                                    throw unsupported_reason(span, CheckReason.UnsupportedProductLayout)
                                }
                                if target_state.layout.is_none() {
                                    if !waiting { work.push(LayoutWork.Product(frame)) }
                                    work.push(LayoutWork.StartProduct(target, span))
                                    waiting = true
                                } else {
                                    if declarations[id.module_index].products[id.index].copyable &&
                                        !declarations[target.module_index].products[target.index].copyable {
                                        let decl_span = node(source_file(sources, id.module_index).syntax,
                                            declarations[id.module_index].products[id.index].declaration).span
                                        throw CheckError(CheckPhase.Type, decl_span, "Copy product field is not Copy")
                                    }
                                    if let EffectPayload.Optional(_) = arm, !target_state.value_eligible {
                                        throw unsupported_reason(span, CheckReason.UnsupportedProductLayout)
                                    }
                                }
                            },
                            EffectPayload.Value(nylon_types.CopyPayload.Enumeration(target)) | EffectPayload.Optional(nylon_types.CopyPayload.Enumeration(target)) => {
                                let enumeration = read declarations[target.module_index].enumerations[target.index]
                                if declarations[id.module_index].products[id.index].copyable && !enumeration.copyable {
                                    let decl_span = node(source_file(sources, id.module_index).syntax,
                                        declarations[id.module_index].products[id.index].declaration).span
                                    throw CheckError(CheckPhase.Type, decl_span, "Copy product field is not Copy")
                                }
                                if enumeration.has_payloads && enumeration.payload_layout.is_none() {
                                    if !waiting { work.push(LayoutWork.Product(frame)) }
                                    work.push(LayoutWork.StartEnum(target, span))
                                    waiting = true
                                }
                            },
                            _ => {}
                        }
                    }
                    if waiting { continue }
                }
                let enum_dep: EnumId? = if let present(t) = store.enumeration_of(ft_dt) { present(t) }
                    else if let present(nylon_types.CopyPayload.Enumeration(t)) = store.optional_payload_of(ft_dt) { present(t) }
                    else { none }
                if let present(target) = enum_dep {
                    let enumeration = read declarations[target.module_index].enumerations[target.index]
                    if declarations[id.module_index].products[id.index].copyable && !enumeration.copyable {
                        let decl_span = node(source_file(sources, id.module_index).syntax,
                            declarations[id.module_index].products[id.index].declaration).span
                        throw CheckError(CheckPhase.Type, decl_span, "Copy product field is not Copy")
                    }
                    if enumeration.has_payloads && enumeration.payload_layout.is_none() {
                        work.push(LayoutWork.Product(frame))
                        work.push(LayoutWork.StartEnum(target, span))
                        continue
                    }
                }
                let eligible = if let present(target) = dependency {
                    states[target.module_index][target.index].value_eligible
                } else if let present(scalar) = ft_dt.scalar() {
                    !scalar.is(Scalar.Never)
                } else if let present(target) = store.enumeration_of(ft_dt) {
                    declarations[target.module_index].enumerations[target.index].value_eligible &&
                        !declarations[id.module_index].products[id.index].destructor.is_present()
                } else if let present(outcome) = store.outcome_of(ft_dt) {
                    effect_payload_value_eligible(outcome.ok, states, declarations) &&
                    effect_payload_value_eligible(outcome.err, states, declarations)
                } else if let present(SliceBacking.Parameter(0usize)) = store.text_backing_of(ft_dt) {
                    if states[id.module_index][id.index].region_field.is_none() {
                        states[id.module_index][id.index].region_field = present(next)
                    }
                    true
                } else if let present((pointee, SliceBacking.Parameter(0usize))) = store.field_slice_of(field_type) {
                    if SliceElement.from_pointee(pointee).is_none() { false }
                    else {
                        if states[id.module_index][id.index].region_field.is_none() {
                            states[id.module_index][id.index].region_field = present(next)
                        }
                        true
                    }
                } else if let present((pointee, SliceBacking.Parameter(1usize))) = store.field_slice_of(field_type) {
                    SliceElement.from_pointee(pointee).is_present()
                } else if let present((_, 0usize, _)) = store.field_region_product_of(field_type) {
                    if states[id.module_index][id.index].region_field.is_none() {
                        states[id.module_index][id.index].region_field = present(next)
                    }
                    false
                } else if store.is_byte_tail_field(field_type) || store.is_mutable_region_bytes_field(field_type) ||
                    store.field_region_product_of(field_type).is_present() || store.field_erased_mut_write_of(field_type).is_present() ||
                    store.field_slice_of(field_type).is_present() && !store.is_static_bytes_data(ft_dt) ||
                    (!declarations[id.module_index].products[id.index].members.kind.is(NodeKind.Tuple) &&
                    store.text_backing_of(ft_dt).is_present() && !(if let present(SliceBacking.Static | SliceBacking.Anonymous) = store.text_backing_of(ft_dt) { true } else { false })) {
                    false
                } else {
                    true
                }
                if union_node.kind.is(NodeKind.Union) && !declarations[id.module_index].products[id.index].copyable &&
                    !store_type_copyable_resolved(declarations, store, ft_tid) {
                    let manual = if let present(target) = store.product_of(ft_dt),
                        let present(app) = declarations[target.module_index].products[target.index].application.as_view() {
                        declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"ManuallyDrop"
                    } else { false }
                    if !manual {
                        throw CheckError(CheckPhase.Type, span, "union fields requiring destruction must use ManuallyDrop storage")
                    }
                }
                if !store.field_slice_of(field_type).is_present() && !store.field_region_product_of(field_type).is_present() &&
                    !store.field_erased_mut_write_of(field_type).is_present() && !store.field_erased_pointer_of(field_type).is_present() &&
                    !store.is_byte_tail_field(field_type) && !store.is_mutable_region_bytes_field(field_type) &&
                    declarations[id.module_index].products[id.index].copyable &&
                    !store_type_copyable_resolved(declarations, store, ft_tid) {
                    let decl_span = node(source_file(sources, id.module_index).syntax,
                        declarations[id.module_index].products[id.index].declaration).span
                    throw CheckError(CheckPhase.Type, decl_span, "Copy product field is not Copy")
                }
                let raw_layout = try field_layout(states, declarations, store, field_type, span)
                var pack_align: u64? = none
                let decl_source = source_file(sources, id.module_index)
                let decl_node = node(decl_source.syntax, declarations[id.module_index].products[id.index].declaration)
                for ai in decl_node.children.begin..decl_node.children.end {
                    let attr = node(decl_source.syntax, decl_source.syntax.children[ai as usize])
                    if !attr.kind.is(NodeKind.Attribute) { break }
                    let aident = node(decl_source.syntax, child(decl_source.syntax, attr, 0u32))
                    if read decl_source.bytes[aident.span.begin as usize..aident.span.end as usize] == b"packed" {
                        var p = 1u64
                        if attr.children.end - attr.children.begin >= 2u32 {
                            let aargs = node(decl_source.syntax, child(decl_source.syntax, attr, 1u32))
                            if aargs.children.end > aargs.children.begin {
                                let arg0 = node(decl_source.syntax, child(decl_source.syntax, aargs, 0u32))
                                var parsed_n = 0u64
                                var valid_n = arg0.span.end > arg0.span.begin
                                for bi in arg0.span.begin..arg0.span.end {
                                    let ch = decl_source.bytes[bi as usize]
                                    if ch >= b'0' && ch <= b'9' {
                                        parsed_n = parsed_n * 10u64 + (ch - b'0') as u64
                                    } else { valid_n = false; break }
                                }
                                if valid_n && parsed_n > 0u64 { p = parsed_n }
                            }
                        }
                        pack_align = present(p)
                        break
                    }
                }
                let layout = if let present(p) = pack_align, p < raw_layout.alignment {
                    ObjectLayout(raw_layout.size, p)
                } else { raw_layout }
                let union_type = decl_node.kind.is(NodeKind.Union)
                var offset = 0u64
                if union_type {
                    let prior = frame.layout.finish()
                    let size = if prior.size > layout.size { prior.size } else { layout.size }
                    let alignment = if prior.alignment > layout.alignment { prior.alignment } else { layout.alignment }
                    frame.layout = ProductLayout.new()
                    let present(_) = frame.layout.append(ObjectLayout(size, alignment)) else {
                        throw CheckError(CheckPhase.Type, span, "product size exceeds target address space")
                    }
                } else {
                    let present(found) = frame.layout.append(layout) else {
                        throw CheckError(CheckPhase.Type, span, "product size exceeds target address space")
                    }
                    offset = found
                }
                if !eligible { states[id.module_index][id.index].value_eligible = false }
                let readable = if let present((_, SliceBacking.Parameter(p))) = store.field_slice_of(field_type), p == 0usize || p == 1usize {
                    eligible
                } else if let present(SliceBacking.Parameter(0usize)) = store.text_backing_of(ft_dt) {
                    eligible
                } else if let present((_, 0usize, _)) = store.field_region_product_of(field_type) {
                    true
                } else if let present(target) = dependency {
                    states[target.module_index][target.index].read_eligible
                } else if declarations[id.module_index].products[id.index].destructor.is_present() {
                    eligible && !store.field_slice_of(field_type).is_present() && !store.text_backing_of(ft_dt).is_present() ||
                        eligible && (store.is_static_bytes_data(ft_dt) || (if let present(SliceBacking.Static | SliceBacking.Anonymous) = store.text_backing_of(ft_dt) { true } else { false }))
                } else if let present(outcome) = store.outcome_of(ft_dt) {
                    effect_payload_read_eligible(outcome.ok, states, declarations) &&
                    effect_payload_read_eligible(outcome.err, states, declarations)
                } else if (store.field_slice_of(field_type).is_present() && !store.is_static_bytes_data(ft_dt)) ||
                    (store.text_backing_of(ft_dt).is_present() && !(if let present(SliceBacking.Static | SliceBacking.Anonymous) = store.text_backing_of(ft_dt) { true } else { false })) {
                    false
                } else if store.array_of(ft_dt).is_present() {
                    true
                } else { eligible }
                if !readable { states[id.module_index][id.index].read_eligible = false }
                states[id.module_index][id.index].fields[next].offset = offset
                frame.next += 1usize
                work.push(LayoutWork.Product(frame))
            }
        }
    }
    store.intern_native_views()
}
