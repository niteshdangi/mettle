import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import mettle_foundation.Span
import mettle_syntax.{ NodeKind, Parsed, SyntaxNode }
import mettle_types.{ DataType, EffectPayload, EnumId, FieldType, ObjectLayout, Pointee, PointerAccess, ProductId, ProductLayout, Scalar, SliceBacking, SliceElement }
import mettle_types.TypeStore
import super.super.{ CheckError, CheckPhase, Declarations, Enumeration, NominalType, ProductApplication, ProductField, ProductHeader, ProductState, SourceModule, annotation_nominal, child, check_template_field, field_layout, has_byte_tail, name, node, nominal_bound, product_field_type, product_member, product_pointee, source_file, sourced_borrow, thin_pointee, unsupported }
import super.super.interface_solving.interfaces
import super.type_resolution.{ effect_payload_read_eligible, effect_payload_value_eligible }

fn product_fields(read store: TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: ProductId): List<ProductField> throws CheckError {
    let source = source_file(sources, owner.module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let header = read declarations[owner.module_index].products[owner.index]
    let members = header.members
    if members.kind.is(NodeKind.Module) { return List<ProductField>() }
    let template = !header.parameters.is_empty()
    var names = Set<List<u8>>()
    var fields = List<ProductField>()
    for index in members.children.begin..members.children.end {
        let id = parsed.children[index as usize]
        let field = node(parsed, id)
        if field.kind.is(NodeKind.Constructor) {
            if template { throw unsupported(field.span) }
            continue
        }
        if field.kind.is(NodeKind.Destructor) || field.kind.is(NodeKind.Function) {
            continue
        }
        let (spelling, annotation, exported) = try product_member(bytes, parsed, field)
        if !names.insert(spelling.as_slice().to_vec()) {
            throw CheckError(CheckPhase.Name, field.span, "duplicate field")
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
        let field_type = try product_field_type(store, sources, declarations, mounts, libraries, owner.module_index, present(owner), annotation)
        if let FieldType.Optional(_) | FieldType.Callable(_) = field_type {
            let header = read declarations[owner.module_index].products[owner.index]
            if header.c_layout { throw unsupported(annotation.span) }
        }
        if let FieldType.ByteTail = field_type {
            let header = read declarations[owner.module_index].products[owner.index]
            if header.copyable || header.c_layout || members.children.end - members.children.begin != 1u32 {
                throw unsupported(annotation.span)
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
        if !bounds.kind.is(NodeKind.Bounds) { throw unsupported(bounds.span) }
        for at in bounds.children.begin..bounds.children.end {
            let bound = node(parsed, parsed.children[at as usize])
            if read bytes[bound.span.begin as usize..bound.span.end as usize] == b"unsized" {
                unsized = true
            } else {
                if interface_id.is_present() { throw unsupported(bound.span) }
                let contract = try nominal_bound(sources, declarations, mounts, libraries, owner, bound)
                if !declarations[contract.module_index].interfaces.parent_annotations(contract.index).is_empty() {
                    throw unsupported(bound.span)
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
                    throw unsupported(target.span)
                }
                let identifier = node(parsed, child(parsed, target, 0u32))
                if (try name(bytes, parsed, identifier)).as_slice() != parameter_name.as_slice() {
                    throw unsupported(target.span)
                }
                continue
            }
            if !annotation.kind.is(NodeKind.TypeName) { throw unsupported(annotation.span) }
            let head = node(parsed, child(parsed, annotation, 0u32))
            if (try name(bytes, parsed, head)).as_slice() != parameter_name.as_slice() { throw unsupported(head.span) }
            let count = annotation.children.end - annotation.children.begin
            if count != 2u32 {
                if count == 1u32 && unsized {
                    throw CheckError(CheckPhase.Type, annotation.span, "by-value enum payload requires a sized type")
                }
                throw unsupported(annotation.span)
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
                let field_type = if let present(scalar) = field.scalar() { FieldType.Scalar(scalar) } else if let present(target) = store.product_of(field) {
                    if item.copyable && !declarations[target.module_index].products[target.index].copyable {
                        throw CheckError(CheckPhase.Type, span, "Copy enum payload is not Copy")
                    }
                    if item.copyable && !layouts[target.module_index][target.index].value_eligible {
                        throw unsupported(span)
                    }
                    FieldType.Product(target)
                } else if let present(target) = store.enumeration_of(field) {
                    let payload = read declarations[target.module_index].enumerations[target.index]
                    if item.copyable && !payload.copyable {
                        throw CheckError(CheckPhase.Type, span, "Copy enum payload is not Copy")
                    }
                    if payload.variants.is_empty() { throw unsupported(span) }
                    FieldType.Enumeration(target)
                } else if let present(access) = store.byte_slice_pointer_of(field) {
                    FieldType.ByteSlicePointer(access)
                } else if let present(id) = store.callable_of(field) {
                    FieldType.Callable(id)
                } else if store.erased_of(field).is_present() || store.read_byte_product_of(field).is_present() ||
                    store.optional_cell_of(field).is_present() || store.is_raw_byte_pointer(field) {
                    throw unsupported(span)
                } else if let present(payload) = store.optional_payload_of(field) {
                    FieldType.Optional(payload)
                } else if let present(array) = store.array_of(field) {
                    FieldType.Array(array)
                } else if let present(outcome) = store.outcome_of(field) {
                    FieldType.Outcome(outcome)
                } else if let present(SliceBacking.Static) = store.text_backing_of(field) {
                    FieldType.Text(SliceBacking.Static)
                } else if store.is_static_bytes_data(field) {
                    FieldType.Slice(Pointee.Scalar(Scalar.U8), SliceBacking.Static)
                } else if store.text_backing_of(field).is_present() || store.tracked_slice_of(field).is_present() ||
                    store.mutable_bytes_of(field).is_present() || store.region_product_of(field).is_present() ||
                    store.exclusive_byte_descriptor_of(field).is_present() {
                    throw unsupported(span)
                } else {
                    let DataType.Store(id) = field
                    if item.copyable && !store.is_copy(id) {
                        throw CheckError(CheckPhase.Type, span, "Copy enum payload is not Copy")
                    }
                    FieldType.Store(id)
                }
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
                let Pointee.Product(product) = target else { throw unsupported(pointee.span) }
                let fat = has_byte_tail(layouts[product.module_index][product.index])
                let present(_) = layout.append(ObjectLayout(if fat { 16u64 } else { 8u64 }, 8u64)) else {
                    throw CheckError(CheckPhase.Type, annotation.span, "enum size exceeds target address space")
                }
                types.push(if fat { store.read_byte_product(product) } else { store.place(Pointee.Product(product), PointerAccess.Read) })
                continue
            }
            let ty = try product_field_type(store, sources, declarations, package_mounts, libraries, id.module_index, none, annotation, !item.copyable)
            let field_type = match ty {
                FieldType.Scalar(scalar) => {
                    if scalar.is(Scalar.Never) { throw unsupported(annotation.span) }
                    DataType.from_scalar(scalar)
                },
                FieldType.Enumeration(target) => {
                    let payload = read declarations[target.module_index].enumerations[target.index]
                    if item.copyable && !payload.copyable {
                        throw CheckError(CheckPhase.Type, annotation.span, "Copy enum payload is not Copy")
                    }
                    if payload.variants.is_empty() { throw unsupported(annotation.span) }
                    store.enumeration_data(target)
                },
                FieldType.Product(target) => {
                    if item.copyable && !declarations[target.module_index].products[target.index].copyable {
                        throw CheckError(CheckPhase.Type, annotation.span, "Copy enum payload is not Copy")
                    }
                    if item.copyable && !layouts[target.module_index][target.index].value_eligible {
                        throw unsupported(annotation.span)
                    }
                    store.product_data(target)
                },
                FieldType.Optional(payload) => {
                    if let mettle_types.CopyPayload.Product(target) = payload,
                        item.copyable && !layouts[target.module_index][target.index].value_eligible { throw unsupported(annotation.span) }
                    store.optional_data(payload)
                },
                FieldType.Text(SliceBacking.Static) => store.text_data(SliceBacking.Static),
                FieldType.Text(SliceBacking.Anonymous) => store.text_data(SliceBacking.Anonymous),
                FieldType.Slice(Pointee.Scalar(Scalar.U8), SliceBacking.Static) => store.tracked_slice(SliceElement.Byte, SliceBacking.Static),
                FieldType.ByteSlicePointer(access) => store.byte_slice_pointer(access),
                FieldType.ErasedPointer(_, shape) => store.erased_data(shape),
                FieldType.Array(array) => store.array_data(array),
                FieldType.Outcome(outcome) => store.outcome_data(outcome),
                FieldType.Callable(callable_id) => store.callable_data(callable_id),
                FieldType.Store(id) => {
                    if item.copyable && !store.is_copy(id) {
                        throw CheckError(CheckPhase.Type, annotation.span, "Copy enum payload is not Copy")
                    }
                    DataType.Store(id)
                },
                _ => { throw unsupported(annotation.span) }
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

fn storage_gate_open(gate: StorageGate, read states: List<List<ProductState>>,
    read declarations: List<Declarations>): bool {
    match gate {
        StorageGate.Value(id) => states[id.module_index][id.index].value_eligible,
        StorageGate.Read(id) => states[id.module_index][id.index].read_eligible,
        StorageGate.Thin(id) => thin_pointee(Pointee.Product(id), states),
        StorageGate.Enumeration(id) => declarations[id.module_index].enumerations[id.index].value_eligible
    }
}

fn storage_gate_key(gate: StorageGate): (usize, usize, bool) {
    match gate {
        StorageGate.Value(id) | StorageGate.Read(id) | StorageGate.Thin(id) => (id.module_index, id.index, false),
        StorageGate.Enumeration(id) => (id.module_index, id.index, true)
    }
}

fn add_storage_dependency(mut users: Map<(usize, usize, bool), List<(StorageGate, StorageUser)>>,
    gate: StorageGate, user: StorageUser, read states: List<List<ProductState>>,
    read declarations: List<Declarations>): Unit {
    if !storage_gate_open(gate, states, declarations) { return }
    let key = storage_gate_key(gate)
    let present(edges) = users.get_mut(key) else {
        let _ = users.insert(key, alloc.vec.from_array([(gate, user)]))
        return
    }
    edges.push((gate, user))
}

fn prune_product_storage(read store: mettle_types.TypeStore, mut states: List<List<ProductState>>, mut declarations: List<Declarations>): Unit {
    var invalid = List<StorageUser>()
    for owner in 0usize..states.len() {
        for index in 0usize..states[owner].len() {
            let state = read states[owner][index]
            if !state.value_eligible && !state.read_eligible && state.region_field.is_none() { continue }
            for field in state.fields.as_slice() {
                let unsupported_reference = if let present(pointer) = store.field_pointer_of(field.field_type),
                    let Pointee.Product(target) = pointer.pointee {
                    !thin_pointee(Pointee.Product(target), states)
                } else { match field.field_type {
                    FieldType.RegionProduct(target, _, PointerAccess.Read) => !states[target.module_index][target.index].read_eligible,
                    FieldType.RegionProduct(target, _, PointerAccess.Mut) => !thin_pointee(Pointee.Product(target), states),
                    _ => false
                } }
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
                    add_storage_dependency(mut users, StorageGate.Thin(target), both, states, declarations)
                } else { match field.field_type {
                    FieldType.RegionProduct(target, _, PointerAccess.Read) =>
                        add_storage_dependency(mut users, StorageGate.Read(target), both, states, declarations),
                    FieldType.RegionProduct(target, _, PointerAccess.Mut) =>
                        add_storage_dependency(mut users, StorageGate.Thin(target), both, states, declarations),
                    FieldType.Optional(mettle_types.CopyPayload.Product(target)) =>
                        add_storage_dependency(mut users, StorageGate.Value(target), both, states, declarations),
                    FieldType.Product(target) => {
                        add_storage_dependency(mut users, StorageGate.Value(target),
                            StorageUser.Product(id, true, read_needs_value), states, declarations)
                        if !read_needs_value && state.read_eligible {
                            add_storage_dependency(mut users, StorageGate.Read(target),
                                StorageUser.Product(id, false, true), states, declarations)
                        }
                    },
                    FieldType.Enumeration(target) | FieldType.Optional(mettle_types.CopyPayload.Enumeration(target)) =>
                        add_storage_dependency(mut users, StorageGate.Enumeration(target), both, states, declarations),
                    FieldType.Outcome(outcome) => {
                        for arm in [outcome.ok, outcome.err] {
                            match arm {
                                EffectPayload.Value(mettle_types.CopyPayload.Product(target)) => {
                                    add_storage_dependency(mut users, StorageGate.Value(target),
                                        StorageUser.Product(id, true, read_needs_value), states, declarations)
                                    if !read_needs_value && state.read_eligible {
                                        add_storage_dependency(mut users, StorageGate.Read(target),
                                            StorageUser.Product(id, false, true), states, declarations)
                                    }
                                },
                                EffectPayload.Optional(mettle_types.CopyPayload.Product(target)) =>
                                    add_storage_dependency(mut users, StorageGate.Value(target), both, states, declarations),
                                EffectPayload.Value(mettle_types.CopyPayload.Enumeration(target)) | EffectPayload.Optional(mettle_types.CopyPayload.Enumeration(target)) =>
                                    add_storage_dependency(mut users, StorageGate.Enumeration(target), both, states, declarations),
                                _ => {}
                            }
                        }
                    },
                    _ => {}
                } }
            }
        }
        for index in 0usize..declarations[owner].enumerations.len() {
            let item = read declarations[owner].enumerations[index]
            if !item.value_eligible { continue }
            let user = StorageUser.Enumeration(EnumId(owner, index))
            for variant in item.variants.as_slice() {
                for field in variant.types.as_slice() {
                    if let present(target) = store.product_of(field) {
                        add_storage_dependency(mut users, StorageGate.Read(target), user, states, declarations)
                    } else if let present(target) = store.enumeration_of(field) {
                        add_storage_dependency(mut users, StorageGate.Enumeration(target), user, states, declarations)
                    } else if let present(payload) = store.optional_payload_of(field) {
                        let gate = match payload {
                            mettle_types.CopyPayload.Product(target) => StorageGate.Read(target),
                            mettle_types.CopyPayload.Enumeration(target) => StorageGate.Enumeration(target),
                            _ => { continue }
                        }
                        add_storage_dependency(mut users, gate, user, states, declarations)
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
                if !storage_gate_open(gate, states, declarations) { invalid.push(dependent) }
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
        for index in 0usize..declarations[module_index].products.len() {
            let fields = if declarations[module_index].products[index].application.is_present() {
                product_application_fields(mut declarations[module_index].products[index])
            } else {
                let tuple = core.mem.replace(mut declarations[module_index].products[index].tuple_fields, none)
                match take tuple {
                    present(fields) => take fields,
                    none => try product_fields(store, sources, declarations, package_mounts, libraries, ProductId(module_index, index))
                }
            }
            let header = read declarations[module_index].products[index]
            if header.parameters.is_empty() {
                work.push(LayoutWork.StartProduct(ProductId(module_index, index), node(parsed, header.declaration).span))
            }
            var regional = header.regions.len() == 1usize && !header.c_layout && !fields.is_empty()
            var exclusive = false
            if regional {
                for field in fields.as_slice() {
                    match field.field_type {
                        FieldType.RegionProduct(_, 0usize, PointerAccess.Mut) | FieldType.ErasedMutWrite(_, 0usize) => { exclusive = true },
                        FieldType.RegionProduct(_, 0usize, PointerAccess.Read) => {},
                        FieldType.Slice(_, SliceBacking.Parameter(0usize)) | FieldType.Text(SliceBacking.Parameter(0usize)) | FieldType.Product(_) | FieldType.Scalar(_) => {},
                        FieldType.Enumeration(_) | FieldType.Array(_) | FieldType.Slice(Pointee.Scalar(Scalar.U8), SliceBacking.Static) | FieldType.Text(SliceBacking.Static) | FieldType.Text(SliceBacking.Anonymous) | FieldType.Optional(_) | FieldType.Store(_) => {},
                        _ => { regional = false; break }
                    }
                }
            }
            regional = regional && (exclusive || header.destructor.is_none())
            products.push(ProductState(take fields, none, false,
                header.copyable && !header.c_layout && header.regions.len() <= 1usize && header.parameters.is_empty(),
                header.parameters.is_empty() && (header.readable_storage() || regional),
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
                work.push(LayoutWork.StartEnum(EnumId(module_index, index), node(parsed, item.declaration).span))
            }
            entered.push(false)
        }
        enum_entered.push(take entered)
    }
    work.reverse()
    try finish_product_layouts(sources, mut declarations, mounts, libraries, mut store, mut states, mut enum_entered, mut work)
    prune_product_storage(store, mut states, mut declarations)
    for owner in 0usize..states.len() {
        for index in 0usize..states[owner].len() {
            if states[owner][index].region_field.is_none() { continue }
            var valid = true
            for field in states[owner][index].fields.as_slice() {
                if let FieldType.Slice(Pointee.Product(element), SliceBacking.Parameter(_)) = field.field_type,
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

internal fn finish_product_layouts(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut store: TypeStore,
    mut states: List<List<ProductState>>, mut enum_entered: List<List<bool>>, mut work: List<LayoutWork>): Unit throws CheckError {
    while let present(task) = work.pop() {
        match task {
            LayoutWork.StartProduct(id, span) => {
                let state = read states[id.module_index][id.index]
                if state.layout.is_present() || has_byte_tail(state) { continue }
                if state.entered { throw CheckError(CheckPhase.Type, span, "recursive by-value product has no finite layout") }
                states[id.module_index][id.index].entered = true
                work.push(LayoutWork.Product(LayoutFrame(id, 0usize, ProductLayout.new())))
            },
            LayoutWork.StartEnum(id, span) => {
                let item = read declarations[id.module_index].enumerations[id.index]
                if item.payload_layout.is_present() { continue }
                if enum_entered[id.module_index][id.index] {
                    throw CheckError(CheckPhase.Type, span, "recursive by-value product has no finite layout")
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
                                    mettle_types.CopyPayload.Product(target) =>
                                        work.push(LayoutWork.StartProduct(target, span)),
                                    mettle_types.CopyPayload.Enumeration(target) => {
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
                        match try product_field_type(store, sources, declarations, package_mounts, libraries,
                            id.module_index, none, annotation, !item.copyable) {
                            FieldType.Product(target) | FieldType.Optional(mettle_types.CopyPayload.Product(target)) =>
                                work.push(LayoutWork.StartProduct(target, annotation.span)),
                            FieldType.Enumeration(target) | FieldType.Optional(mettle_types.CopyPayload.Enumeration(target)) => {
                                if declarations[target.module_index].enumerations[target.index].has_payloads {
                                    work.push(LayoutWork.StartEnum(target, annotation.span))
                                }
                            },
                            _ => {}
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
                            if let mettle_types.CopyPayload.Product(target) = payload {
                                let state = read states[target.module_index][target.index]
                                if !state.read_eligible || state.layout.is_none() { eligible = false }
                            }
                            if let mettle_types.CopyPayload.Enumeration(target) = payload,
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
                    if !states[id.module_index][id.index].value_eligible &&
                        !states[id.module_index][id.index].read_eligible {
                        states[id.module_index][id.index].region_field = none
                    }
                    if !declarations[id.module_index].products[id.index].regions.is_empty() {
                        states[id.module_index][id.index].value_eligible = false
                        if states[id.module_index][id.index].region_field.is_none() {
                            states[id.module_index][id.index].read_eligible = false
                        }
                    }
                    continue
                }
                let field_type = states[id.module_index][id.index].fields[next].field_type
                let declaration = states[id.module_index][id.index].fields[next].declaration
                let parsed = read source_file(sources, id.module_index).syntax
                let span = node(parsed, declaration).span
                let dependency = match field_type {
                    FieldType.Product(target) | FieldType.Optional(mettle_types.CopyPayload.Product(target)) | FieldType.ErasedMutWrite(target, _) => present(target),
                    _ => none
                }
                if let present(target) = dependency {
                    let target_state = read states[target.module_index][target.index]
                    if has_byte_tail(target_state) { throw unsupported(span) }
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
                    if let FieldType.Optional(_) = field_type,
                        declarations[id.module_index].products[id.index].copyable && !target_state.value_eligible {
                        throw unsupported(span)
                    }
                    if target_state.region_field.is_present(),
                        let FieldType.Product(_) = field_type,
                        states[id.module_index][id.index].region_field.is_none(),
                        declarations[id.module_index].products[id.index].regions.len() == 1usize {
                        states[id.module_index][id.index].region_field = present(next)
                    }
                    if let FieldType.ErasedMutWrite(_, 0usize) = field_type,
                        states[id.module_index][id.index].region_field.is_none() {
                        states[id.module_index][id.index].region_field = present(next)
                    }
                }
                if let FieldType.Outcome(outcome) = field_type {
                    var waiting = false
                    for arm in [outcome.ok, outcome.err] {
                        match arm {
                            EffectPayload.Value(mettle_types.CopyPayload.Product(target)) | EffectPayload.Optional(mettle_types.CopyPayload.Product(target)) => {
                                let target_state = read states[target.module_index][target.index]
                                if has_byte_tail(target_state) { throw unsupported(span) }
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
                                        throw unsupported(span)
                                    }
                                }
                            },
                            EffectPayload.Value(mettle_types.CopyPayload.Enumeration(target)) | EffectPayload.Optional(mettle_types.CopyPayload.Enumeration(target)) => {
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
                if let FieldType.Enumeration(target) | FieldType.Optional(mettle_types.CopyPayload.Enumeration(target)) = field_type {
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
                } else {
                    match field_type {
                        FieldType.Scalar(scalar) => !scalar.is(Scalar.Never),
                        FieldType.Enumeration(target) => declarations[target.module_index].enumerations[target.index].value_eligible &&
                            !declarations[id.module_index].products[id.index].destructor.is_present(),
                        FieldType.Slice(Pointee.Scalar(Scalar.U8), SliceBacking.Static) | FieldType.Text(SliceBacking.Static) | FieldType.Text(SliceBacking.Anonymous) | FieldType.Optional(_) | FieldType.Callable(_) | FieldType.ByteSlicePointer(_) | FieldType.Array(_) | FieldType.Store(_) => true,
                        FieldType.ErasedPointer(_, _) => true,
                        FieldType.Outcome(outcome) =>
                            effect_payload_value_eligible(outcome.ok, states, declarations) &&
                            effect_payload_value_eligible(outcome.err, states, declarations),
                        FieldType.Text(SliceBacking.Parameter(0usize)) => {
                            if states[id.module_index][id.index].region_field.is_none() {
                                states[id.module_index][id.index].region_field = present(next)
                            }
                            true
                        },
                        FieldType.Slice(pointee, SliceBacking.Parameter(0usize)) => {
                            if SliceElement.from_pointee(pointee).is_none() { false }
                            else {
                                if states[id.module_index][id.index].region_field.is_none() {
                                    states[id.module_index][id.index].region_field = present(next)
                                }
                                true
                            }
                        },
                        FieldType.Slice(pointee, SliceBacking.Parameter(1usize)) => SliceElement.from_pointee(pointee).is_present(),
                        FieldType.RegionProduct(_, 0usize, _) => {
                            if states[id.module_index][id.index].region_field.is_none() {
                                states[id.module_index][id.index].region_field = present(next)
                            }
                            false
                        },
                        _ => false
                    }
                }
                if let FieldType.Store(tid) = field_type,
                    declarations[id.module_index].products[id.index].copyable && !store.is_copy(tid) {
                    let decl_span = node(source_file(sources, id.module_index).syntax,
                        declarations[id.module_index].products[id.index].declaration).span
                    throw CheckError(CheckPhase.Type, decl_span, "Copy product field is not Copy")
                }
                let layout = try field_layout(states, declarations, store, field_type, span)
                let present(offset) = frame.layout.append(layout) else {
                    throw CheckError(CheckPhase.Type, span, "product size exceeds target address space")
                }
                if !eligible { states[id.module_index][id.index].value_eligible = false }
                let readable = if let FieldType.Slice(_, SliceBacking.Parameter(0usize)) | FieldType.Slice(_, SliceBacking.Parameter(1usize)) | FieldType.Text(SliceBacking.Parameter(0usize)) = field_type {
                    eligible
                } else if let FieldType.RegionProduct(_, 0usize, _) = field_type {
                    true
                } else if let present(target) = dependency {
                    states[target.module_index][target.index].read_eligible
                } else if declarations[id.module_index].products[id.index].destructor.is_present() {
                    eligible && if let FieldType.Slice(_, SliceBacking.Parameter(_)) | FieldType.Text(SliceBacking.Parameter(_)) = field_type { false } else { true }
                } else if let FieldType.Outcome(outcome) = field_type {
                        effect_payload_read_eligible(outcome.ok, states, declarations) &&
                        effect_payload_read_eligible(outcome.err, states, declarations)
                    }
                    else if let FieldType.Slice(_, SliceBacking.Parameter(_)) | FieldType.Text(SliceBacking.Parameter(_)) = field_type { false }
                    else if let FieldType.Array(_) = field_type { true }
                    else { eligible }
                if !readable { states[id.module_index][id.index].read_eligible = false }
                states[id.module_index][id.index].fields[next].offset = offset
                frame.next += 1usize
                work.push(LayoutWork.Product(frame))
            }
        }
    }
}
