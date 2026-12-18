import alloc.hash_map.Map
import alloc.vec.{ List, with_capacity }
import core.text.Text
import nylon_foundation.Span
import super.super.interface_solving.interfaces
import nylon_syntax.{ IndexRange, NodeId, NodeKind, Parsed, SyntaxNode }
import nylon_types.{ CallableSignature, DataType, EffectPayload, EnumId, FieldType, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement, TypeId, TypeIdentity }
import nylon_types.store.records.AggregateKind
import super.type_registry.{ TypeRegistry, TypeScope, pointer_identity, register_tuple_product, resolve_type }
import super.super.checking.store_support.scalar_to_store
import super.super.declaration.declaration_syntax.literal_array_count
import super.super.{ AliasId, AliasState, CheckError, CheckPhase, CheckReason, Declarations, FunctionId, Local, ModuleVisibility, NominalType, ProductApplications, ProductField, ProductHeader, ProductParameter, ProductState, SourceFile, SourceModule, ValueType, all_default_parameters, annotation_nominal, atomic_scalar_field, byte_slice_annotation, child, concrete_nominal, field_effect_payload, generic_type_argument, intern_enum_application, intern_product_application, intern_ref_cell, name, node, primitive_scalar, product_field_type, product_pointee, ref_cell_application, scalar_array_annotation, scalar_type, source_file, thin_pointer_access }
import super.super.syntax_access.unsupported_reason

internal copy enum TypeBindings { Empty, Outer, Local(usize) }

fn owner_has_keyword(read bytes: [u8], read parsed: Parsed, owner_node: SyntaxNode, payload_node: SyntaxNode, read word: [u8]): bool {
    for ti in owner_node.tokens.begin..payload_node.tokens.begin {
        let sp = parsed.tokens[ti as usize].span
        if read bytes[sp.begin as usize..sp.end as usize] == word { return true }
    }
    false
}

// The allocation-library product an owner type names (bootstrap/semantics/regions.cpp
// Checker::annotation): `heap T` is `alloc.boxed.Heap<T>`, `shared T` is `alloc.arc.Shared<T>`,
// `local shared T` is `alloc.rc.LocalShared<T>`, `weak T` is `alloc.arc.Weak<T>`, `local weak T`
// is `alloc.rc.Weak<T>`; `pinned` over an owning owner is that library's `Pinned<T>`.
internal fn owner_origin(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read libraries: Map<List<u8>, usize>, read bytes: [u8], read parsed: Parsed, owner_node: SyntaxNode, is_pinned: bool): ProductId throws CheckError {
    let payload = node(parsed, child(parsed, owner_node, 0u32))
    let local_owner = owner_has_keyword(bytes, parsed, owner_node, payload, b"local")
    let weak_owner = owner_has_keyword(bytes, parsed, owner_node, payload, b"weak")
    let heap_owner = owner_has_keyword(bytes, parsed, owner_node, payload, b"heap")
    if is_pinned && weak_owner { throw CheckError(CheckPhase.Type, owner_node.span, "weak handles cannot be pinned") }
    let module_name = if heap_owner { b"boxed".to_vec() } else if local_owner { b"rc".to_vec() } else { b"arc".to_vec() }
    let type_name = if weak_owner { b"Weak".to_vec() } else if is_pinned { b"Pinned".to_vec() }
        else if heap_owner { b"Heap".to_vec() } else if local_owner { b"LocalShared".to_vec() } else { b"Shared".to_vec() }
    let present(root) = libraries.get(b"alloc".to_vec()) else {
        throw CheckError(CheckPhase.Name, owner_node.span, "owner types require the alloc library")
    }
    let present(found_module) = super.super.resolution.name_lookup.declared_module(sources, *root, take module_name) else {
        throw CheckError(CheckPhase.Name, owner_node.span, "owner types require the alloc library")
    }
    let present(found) = declarations[found_module.index].type_names.get(type_name) else {
        throw CheckError(CheckPhase.Name, owner_node.span, "owner types require the alloc library")
    }
    let NominalType.Product(origin) = *found else {
        throw CheckError(CheckPhase.Name, owner_node.span, "owner types require the alloc library")
    }
    origin
}

copy type ApplicationFrame {
    origin: ProductId
    is_enum: bool
    scope: usize
    actuals: SyntaxNode
    actual_count: usize
    bindings: TypeBindings
    environment: usize
    index: usize
    span: Span
    depth: usize
    alias_rhs: bool
}

type ApplicationBindings {
    substitutions: Map<List<u8>, TypeIdentity>
    arguments: List<TypeIdentity>
}

internal fn effect_payload_value_eligible(payload: EffectPayload, read states: List<List<ProductState>>,
    read declarations: List<Declarations>): bool {
    match payload {
        EffectPayload.Value(nylon_types.CopyPayload.Scalar(scalar)) => !scalar.is(Scalar.Never),
        EffectPayload.Value(nylon_types.CopyPayload.Product(target)) => states[target.module_index][target.index].value_eligible,
        EffectPayload.Value(nylon_types.CopyPayload.Enumeration(target)) => declarations[target.module_index].enumerations[target.index].copyable &&
            declarations[target.module_index].enumerations[target.index].value_eligible,
        _ => true
    }
}

internal fn effect_payload_read_eligible(payload: EffectPayload, read states: List<List<ProductState>>,
    read declarations: List<Declarations>): bool {
    match payload {
        EffectPayload.Value(nylon_types.CopyPayload.Scalar(scalar)) => !scalar.is(Scalar.Never),
        EffectPayload.Value(nylon_types.CopyPayload.Product(target)) => states[target.module_index][target.index].read_eligible,
        EffectPayload.Value(nylon_types.CopyPayload.Enumeration(target)) => declarations[target.module_index].enumerations[target.index].copyable &&
            declarations[target.module_index].enumerations[target.index].value_eligible,
        _ => true
    }
}

internal copy enum TypeWork {
    EnterAlias(AliasId, usize), LeaveAlias(AliasId), LeaveAliasBorrow(AliasId, PointerAccess),
    Target(usize, SyntaxNode, TypeBindings, usize, bool), Tuple(usize, SyntaxNode),
    PushOptional(Span), PushOutcome(Span, bool, bool), PushTuplePointee, PushTupleOptional(Span), PushTuplePointer(PointerAccess), PushTupleText, PushTupleBorrowedText, FinishTupleOutcome(Span, bool, bool),
    Argument(ApplicationFrame), Bind(ApplicationFrame, TypeIdentity?), BindPointer(ApplicationFrame, PointerAccess), RefCell(usize)
}

fn tuple_field_name(index: usize): List<u8> {
    var digits = List<u8>()
    var rest = index
    loop {
        digits.push(b'0' + (rest % 10usize) as u8)
        rest /= 10usize
        if rest == 0usize { break }
    }
    digits.reverse()
    take digits
}

internal fn tuple_key(read components: [TypeId]): List<u32> {
    var key = with_capacity<u32>(components.len())
    for component in components { key.push(component.index) }
    key
}

internal fn tuple_component_type_id(read store: nylon_types.TypeStore, value: ValueType): TypeId? {
    match value {
        ValueType.Concrete(scalar) => present(DataType.from_scalar(scalar).id()),
        ValueType.Product(product) => present(store.product_data(product).id()),
        ValueType.ReadProduct(product) => store.find_place(Pointee.Product(product), PointerAccess.Read),
        ValueType.ReadByteProduct(product) => if let present(dt) = store.find_read_byte_product(product) { present(dt.id()) } else { none },
        ValueType.Enumeration(id) => present(store.enumeration_data(id).id()),
        ValueType.Outcome(outcome) => if let present(dt) = store.find_outcome_data(outcome) { present(dt.id()) } else { none },
        ValueType.Optional(payload) => if let present(dt) = store.find_optional_data(payload) { present(dt.id()) } else { none },
        ValueType.Text(backing) => if let present(dt) = store.find_text_data(backing) { present(dt.id()) } else { none },
        ValueType.TrackedSlice(element, backing) => if let present(dt) = store.find_tracked_slice(element, backing) { present(dt.id()) } else { none },
        ValueType.MutableBytes(backing) => if let present(dt) = store.find_mutable_bytes(backing) { present(dt.id()) } else { none },
        ValueType.ByteSlicePointer(access) => present(store.byte_slice_pointer(access).id()),
        ValueType.RegionProduct(product, backing) => if let present(dt) = store.find_region_product(product, backing) { present(dt.id()) } else { none },
        ValueType.ExclusiveByteDescriptor(product, backing) => if let present(dt) = store.find_exclusive_byte_descriptor(product, backing) { present(dt.id()) } else { none },
        ValueType.Store(tid) => present(tid),
        _ => none
    }
}

internal fn tuple_key_from_values(read store: nylon_types.TypeStore, read values: [ValueType]): List<u32>? {
    var ids = with_capacity<u32>(values.len())
    for value in values {
        let present(tid) = tuple_component_type_id(store, value) else { return none }
        ids.push(tid.index)
    }
    present(take ids)
}

internal fn tuple_component_to_type_id(mut store: nylon_types.TypeStore, value: ValueType, span: Span): TypeId throws CheckError {
    match value {
        ValueType.Concrete(scalar) => DataType.from_scalar(scalar).id(),
        ValueType.Product(product) => store.product_data(product).id(),
        ValueType.ReadProduct(product) => store.ensure_place(Pointee.Product(product), PointerAccess.Read).id(),
        ValueType.ReadByteProduct(product) => store.read_byte_product(product).id(),
        ValueType.Enumeration(id) => store.enumeration_data(id).id(),
        ValueType.Outcome(outcome) => store.outcome_data(outcome).id(),
        ValueType.Optional(payload) => store.optional_data(payload).id(),
        ValueType.Text(backing) => store.text_data(backing).id(),
        ValueType.TrackedSlice(element, backing) => store.tracked_slice(element, backing).id(),
        ValueType.MutableBytes(backing) => store.mutable_bytes(backing).id(),
        ValueType.ByteSlicePointer(access) => store.byte_slice_pointer(access).id(),
        ValueType.RegionProduct(product, backing) => store.region_product(product, backing).id(),
        ValueType.ExclusiveByteDescriptor(product, backing) => store.exclusive_byte_descriptor(product, backing).id(),
        ValueType.Store(tid) => tid,
        _ => { throw unsupported_reason(span, CheckReason.UnsupportedTypeComponent) }
    }
}

fn pointee_to_tuple_id(mut store: nylon_types.TypeStore, value: Pointee, span: Span): TypeId throws CheckError {
    match value {
        Pointee.Scalar(scalar) => DataType.from_scalar(scalar).id(),
        Pointee.Product(id) => store.product_data(id).id(),
        Pointee.Enumeration(id) => store.enumeration_data(id).id(),
        Pointee.Store(id) => id,
        _ => { throw unsupported_reason(span, CheckReason.UnsupportedTypeComponent) }
    }
}

fn array_pointee(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry,
    scope: usize, annotation: SyntaxNode, read substitutions: Map<List<u8>, TypeIdentity>): Pointee throws CheckError {
    let source = source_file(sources, scope)
    let parsed = read source.syntax
    if let success(array) = capture scalar_array_annotation(source.bytes.as_slice(), parsed, annotation) {
        return Pointee.Store(registry.store.array_data(array).id())
    }
    if substitutions.is_empty(), let present(tid) = declarations[scope].typed_annotations.get(annotation.span.begin) {
        return Pointee.Store(*tid)
    }
    var types = TypeScope.empty()
    for entry in substitutions { types.bind(entry.key.as_slice(), entry.value.id()) }
    let tid = try resolve_type(sources, declarations, mounts, libraries, mut registry, scope, types, annotation)
    if tid.is_unknown() { throw unsupported_reason(annotation.span, CheckReason.UnsupportedArrayField) }
    Pointee.Store(tid)
}

internal fn copy_payload_copyable(read declarations: List<Declarations>, read applications: ProductApplications,
    read store: nylon_types.TypeStore, payload: nylon_types.CopyPayload): bool {
    match payload {
        nylon_types.CopyPayload.Scalar(_) | nylon_types.CopyPayload.Text | nylon_types.CopyPayload.ReadProduct(_) => true,
        nylon_types.CopyPayload.ReadEnumeration(_) | nylon_types.CopyPayload.Callable(_) | nylon_types.CopyPayload.Erased(_) => true,
        nylon_types.CopyPayload.Product(id) => {
            let base = declarations[id.module_index].products.len()
            if id.index < base { declarations[id.module_index].products[id.index].copyable }
            else if id.index - base < applications.pending[id.module_index].len() { applications.pending[id.module_index][id.index - base].copyable }
            else { false }
        },
        nylon_types.CopyPayload.Enumeration(id) => {
            let base = declarations[id.module_index].enumerations.len()
            if id.index < base { declarations[id.module_index].enumerations[id.index].copyable }
            else if id.index - base < applications.enum_pending[id.module_index].len() { applications.enum_pending[id.module_index][id.index - base].copyable }
            else { false }
        },
        nylon_types.CopyPayload.Store(tid) => store_type_copyable(declarations, applications, store, tid)
    }
}

internal fn effect_payload_copyable(read declarations: List<Declarations>, read applications: ProductApplications,
    read store: nylon_types.TypeStore, payload: EffectPayload): bool {
    match payload {
        EffectPayload.Value(cp) | EffectPayload.Optional(cp) => copy_payload_copyable(declarations, applications, store, cp),
        EffectPayload.ByteSlicePointer(_) | EffectPayload.BorrowedBytes => true
    }
}

internal fn store_type_copyable(read declarations: List<Declarations>, read applications: ProductApplications,
    read store: nylon_types.TypeStore, tid: TypeId): bool {
    let dt = DataType.Store(tid)
    if dt.scalar().is_present() || store.is_unresolved_none(tid) { return true }
    if let present(id) = store.product_of(dt) {
        let base = declarations[id.module_index].products.len()
        return if id.index < base { declarations[id.module_index].products[id.index].copyable }
            else if id.index - base < applications.pending[id.module_index].len() { applications.pending[id.module_index][id.index - base].copyable }
            else { false }
    }
    if let present(id) = store.enumeration_of(dt) {
        let base = declarations[id.module_index].enumerations.len()
        return if id.index < base { declarations[id.module_index].enumerations[id.index].copyable }
            else if id.index - base < applications.enum_pending[id.module_index].len() { applications.enum_pending[id.module_index][id.index - base].copyable }
            else { false }
    }
    if let present((id, _)) = store.region_product_of(dt) {
        let base = declarations[id.module_index].products.len()
        return if id.index < base { declarations[id.module_index].products[id.index].copyable }
            else if id.index - base < applications.pending[id.module_index].len() { applications.pending[id.module_index][id.index - base].copyable }
            else { false }
    }
    if store.exclusive_byte_descriptor_of(dt).is_present() || store.mutable_bytes_of(dt).is_present() { return false }
    if store.is_text_data(dt) || store.tracked_slice_of(dt).is_present() || store.read_byte_product_of(dt).is_present() ||
        store.array_of(dt).is_present() || store.callable_of(dt).is_present() || store.erased_of(dt).is_present() {
        return true
    }
    if let present(cp) = store.optional_payload_of(dt) {
        return copy_payload_copyable(declarations, applications, store, cp)
    }
    if let present(outcome) = store.outcome_of(dt) {
        return effect_payload_copyable(declarations, applications, store, outcome.ok) &&
            effect_payload_copyable(declarations, applications, store, outcome.err)
    }
    if store.is_product(tid) {
        let record = read store.product(tid)
        if !record.copy_requested { return false }
        let check_components = match record.kind {
            AggregateKind.Optional | AggregateKind.Outcome | AggregateKind.Tuple | AggregateKind.Array => true,
            AggregateKind.Range | AggregateKind.Uninit | AggregateKind.ManualDrop | AggregateKind.Pin => true,
            _ => false
        }
        if check_components {
            for component in record.components.as_slice() {
                if !store_type_copyable(declarations, applications, store, component) { return false }
            }
            return true
        }
    }
    store.is_copy(tid)
}

internal fn copy_payload_copyable_resolved(read declarations: List<Declarations>, read store: nylon_types.TypeStore,
    payload: nylon_types.CopyPayload): bool {
    match payload {
        nylon_types.CopyPayload.Scalar(_) | nylon_types.CopyPayload.Text | nylon_types.CopyPayload.ReadProduct(_) => true,
        nylon_types.CopyPayload.ReadEnumeration(_) | nylon_types.CopyPayload.Callable(_) | nylon_types.CopyPayload.Erased(_) => true,
        nylon_types.CopyPayload.Product(id) => declarations[id.module_index].products[id.index].copyable,
        nylon_types.CopyPayload.Enumeration(id) => declarations[id.module_index].enumerations[id.index].copyable,
        nylon_types.CopyPayload.Store(tid) => store_type_copyable_resolved(declarations, store, tid)
    }
}

internal fn effect_payload_copyable_resolved(read declarations: List<Declarations>, read store: nylon_types.TypeStore,
    payload: EffectPayload): bool {
    match payload {
        EffectPayload.Value(cp) | EffectPayload.Optional(cp) => copy_payload_copyable_resolved(declarations, store, cp),
        EffectPayload.ByteSlicePointer(_) | EffectPayload.BorrowedBytes => true
    }
}

internal fn store_type_copyable_resolved(read declarations: List<Declarations>, read store: nylon_types.TypeStore,
    tid: TypeId): bool {
    let dt = DataType.Store(tid)
    if dt.scalar().is_present() || store.is_unresolved_none(tid) { return true }
    if let present(id) = store.product_of(dt) {
        return declarations[id.module_index].products[id.index].copyable
    }
    if let present(id) = store.enumeration_of(dt) {
        return declarations[id.module_index].enumerations[id.index].copyable
    }
    if let present((id, _)) = store.region_product_of(dt) {
        return declarations[id.module_index].products[id.index].copyable
    }
    if store.exclusive_byte_descriptor_of(dt).is_present() || store.mutable_bytes_of(dt).is_present() { return false }
    if store.is_text_data(dt) || store.tracked_slice_of(dt).is_present() || store.read_byte_product_of(dt).is_present() ||
        store.array_of(dt).is_present() || store.callable_of(dt).is_present() || store.erased_of(dt).is_present() {
        return true
    }
    if let present(cp) = store.optional_payload_of(dt) {
        return copy_payload_copyable_resolved(declarations, store, cp)
    }
    if let present(outcome) = store.outcome_of(dt) {
        return effect_payload_copyable_resolved(declarations, store, outcome.ok) &&
            effect_payload_copyable_resolved(declarations, store, outcome.err)
    }
    if store.is_product(tid) {
        let record = read store.product(tid)
        if !record.copy_requested { return false }
        let check_components = match record.kind {
            AggregateKind.Optional | AggregateKind.Outcome | AggregateKind.Tuple | AggregateKind.Array => true,
            AggregateKind.Range | AggregateKind.Uninit | AggregateKind.ManualDrop | AggregateKind.Pin => true,
            _ => false
        }
        if check_components {
            for component in record.components.as_slice() {
                if !store_type_copyable_resolved(declarations, store, component) { return false }
            }
            return true
        }
    }
    store.is_copy(tid)
}

internal fn copy_payload_from_pointee(value: Pointee, span: Span): nylon_types.CopyPayload throws CheckError {
    match value {
        Pointee.Scalar(Scalar.Never) => { throw unsupported_reason(span, CheckReason.UnsupportedCopyPayload) },
        Pointee.Scalar(scalar) => nylon_types.CopyPayload.Scalar(scalar),
        Pointee.Product(id) => nylon_types.CopyPayload.Product(id),
        Pointee.Enumeration(id) => nylon_types.CopyPayload.Enumeration(id),
        Pointee.Store(id) => nylon_types.CopyPayload.Store(id),
        _ => { throw unsupported_reason(span, CheckReason.UnsupportedCopyPayload) }
    }
}

fn optional_payload_from_pointee(mut store: nylon_types.TypeStore, value: Pointee, span: Span): nylon_types.CopyPayload throws CheckError {
    if let present(inner) = value.optional_payload() {
        return nylon_types.CopyPayload.Store(store.optional_data(inner).id())
    }
    if let Pointee.Array(array) = value { return nylon_types.CopyPayload.Store(store.array_data(array).id()) }
    try copy_payload_from_pointee(value, span)
}

fn effect_payload_from_pointee(mut store: nylon_types.TypeStore, value: Pointee, optional: bool, span: Span): EffectPayload throws CheckError {
    if let present(inner) = value.optional_payload() {
        if optional { throw unsupported_reason(span, CheckReason.UnsupportedEffectPayload) }
        return inner.as_effect(true)
    }
    if let Pointee.Array(array) = value { return nylon_types.CopyPayload.Store(store.array_data(array).id()).as_effect(optional) }
    let payload = try copy_payload_from_pointee(value, span)
    payload.as_effect(optional)
}

internal fn intern_tuple(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, mut applications: ProductApplications,
    read parsed: Parsed, owner: usize, tuple: SyntaxNode, read components: [TypeId],
    tuple_id: NodeId? = none): ProductId throws CheckError {
    let key = tuple_key(components)
    if let present(existing) = applications.tuples.get(key) { return *existing }
    let count = components.len()
    let has_tuple_children = (tuple.kind.is(NodeKind.Tuple) || tuple.kind.is(NodeKind.TypeTuple)) &&
        (tuple.children.end - tuple.children.begin) as usize == count
    var name = b"(".to_vec()
    var fields = with_capacity<ProductField>(count)
    var copyable = true
    for index in 0usize..count {
        let tid = components[index]
        let dt = DataType.Store(tid)
        let field_decl = if has_tuple_children { child(parsed, tuple, index as u32) }
            else if let present(t_id) = tuple_id { t_id }
            else { NodeId(0u32) }
        let field_span = if has_tuple_children { node(parsed, field_decl).span } else { tuple.span }
        if index != 0usize { name.extend_from_slice(b", ") }
        if let present(scalar) = dt.scalar() {
            name.extend_from_slice(scalar.spelling().as_bytes())
        } else if registry.store.is_unresolved_none(tid) {
            name.extend_from_slice(b"<none>")
        } else if let present(id) = registry.store.product_of(dt) {
            let base = declarations[id.module_index].products.len()
            let header = if id.index < base { read declarations[id.module_index].products[id.index] }
                else { read applications.pending[id.module_index][id.index - base] }
            if !header.regions.is_empty() {
                throw unsupported_reason(field_span, CheckReason.UnsupportedTupleComponent)
            }
            name.extend_from_slice(header.name.as_slice())
            copyable = copyable && header.copyable
        } else if let present((id, access)) = registry.store.product_place(dt) {
            let base = declarations[id.module_index].products.len()
            let header = if id.index < base { read declarations[id.module_index].products[id.index] }
                else { read applications.pending[id.module_index][id.index - base] }
            if let PointerAccess.Read = access { name.extend_from_slice(b"read ") }
            else { name.extend_from_slice(b"mut "); copyable = false }
            name.extend_from_slice(header.name.as_slice())
        } else if let present(id) = registry.store.read_byte_product_of(dt) {
            let base = declarations[id.module_index].products.len()
            let header = if id.index < base { read declarations[id.module_index].products[id.index] }
                else { read applications.pending[id.module_index][id.index - base] }
            name.extend_from_slice(b"read_bytes ")
            name.extend_from_slice(header.name.as_slice())
        } else if let present((id, _)) = registry.store.region_product_of(dt) {
            let base = declarations[id.module_index].products.len()
            let header = if id.index < base { read declarations[id.module_index].products[id.index] }
                else { read applications.pending[id.module_index][id.index - base] }
            name.extend_from_slice(b"region ")
            name.extend_from_slice(header.name.as_slice())
            copyable = copyable && header.copyable
        } else if let present((id, _)) = registry.store.exclusive_byte_descriptor_of(dt) {
            let base = declarations[id.module_index].products.len()
            let header = if id.index < base { read declarations[id.module_index].products[id.index] }
                else { read applications.pending[id.module_index][id.index - base] }
            name.extend_from_slice(b"mut_region ")
            name.extend_from_slice(header.name.as_slice())
            copyable = false
        } else if let present(id) = registry.store.enumeration_of(dt) {
            let base = declarations[id.module_index].enumerations.len()
            let header = if id.index < base { read declarations[id.module_index].enumerations[id.index] }
                else { read applications.enum_pending[id.module_index][id.index - base] }
            name.extend_from_slice(header.name.as_slice())
            copyable = copyable && header.copyable
        } else if let present(outcome) = registry.store.outcome_of(dt) {
            name.extend_from_slice(b"Outcome")
            copyable = copyable &&
                effect_payload_copyable(declarations, applications, registry.store, outcome.ok) &&
                effect_payload_copyable(declarations, applications, registry.store, outcome.err)
        } else if let present(payload) = registry.store.optional_payload_of(dt) {
            name.extend_from_slice(b"Optional")
            copyable = copyable && copy_payload_copyable(declarations, applications, registry.store, payload)
        } else if let present(backing) = registry.store.text_backing_of(dt) {
            match backing {
                SliceBacking.Static => name.extend_from_slice(b"Text"),
                SliceBacking.Anonymous => name.extend_from_slice(b"ref Text"),
                SliceBacking.Parameter(_) => name.extend_from_slice(b"param Text"),
                SliceBacking.Temporary(_) => name.extend_from_slice(b"temp Text")
            }
        } else if let present((_, _)) = registry.store.tracked_slice_of(dt) {
            name.extend_from_slice(b"[slice]")
        } else if registry.store.mutable_bytes_of(dt).is_present() {
            name.extend_from_slice(b"mut_bytes")
            copyable = false
        } else if let present(access) = registry.store.byte_slice_pointer_of(dt) {
            if let PointerAccess.Mut = access { name.extend_from_slice(b"mut[u8]") }
            else { name.extend_from_slice(b"read[u8]") }
        } else if registry.store.array_of(dt).is_present() {
            throw unsupported_reason(tuple.span, CheckReason.UnsupportedTupleComponent)
        } else {
            name.extend_from_slice(b"Store")
            copyable = copyable && store_type_copyable(declarations, applications, registry.store, tid)
        }
        fields.push(ProductField(tuple_field_name(index), FieldType.Store(tid), 0u64, true, field_decl))
    }
    name.push(b')')
    let product = ProductId(owner, declarations[owner].products.len() + applications.pending[owner].len())
    let declaration = if let present(t_id) = tuple_id { t_id }
        else if has_tuple_children && count > 0usize { child(parsed, tuple, 0u32) }
        else { NodeId(0u32) }
    let members_children = if has_tuple_children { tuple.children } else { IndexRange(0u32, 0u32) }
    let members_node = SyntaxNode(NodeKind.Tuple, tuple.span, tuple.tokens, members_children, tuple.operation, false)
    register_tuple_product(sources, declarations, libraries, mut registry, product, fields.as_slice())
    applications.pending[owner].push(ProductHeader(declaration, take name, members_node, Map<List<u8>, usize>(),
        List<ProductParameter>(), none, none, false, copyable, ModuleVisibility.Private, none, present(take fields), 0u8))
    let stored = product
    let _ = applications.tuples.insert(take key, take stored)
    product
}

// Errors in an alias target are reported at the alias declaration (the innermost alias being
// resolved); the span keeps the offending name as its tail for the diagnostic text.
fn alias_declaration_span(read sources: List<SourceModule>, read declarations: List<Declarations>, read work: List<TypeWork>,
    fallback: Span): Span {
    var index = work.len()
    while index > 0usize {
        index -= 1usize
        let found: AliasId? = match work[index] {
            TypeWork.LeaveAlias(id) => present(id),
            TypeWork.LeaveAliasBorrow(id, _) => present(id),
            _ => none
        }
        if let present(id) = found {
            let declaration = node(source_file(sources, id.module_index).syntax, declarations[id.module_index].aliases[id.index].declaration).span
            if declaration.source != fallback.source || declaration.begin > fallback.begin { return fallback }
            return Span(declaration.source, declaration.begin, fallback.end)
        }
    }
    fallback
}

internal fn resolve_concrete_type(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry,
    mut applications: ProductApplications, read outer: Map<List<u8>, TypeIdentity>, first: TypeWork): Pointee throws CheckError {
    var work = List<TypeWork>()
    var values = List<Pointee>()
    var tuple_components = List<TypeId>()
    var environments = List<ApplicationBindings>()
    let empty_bindings = Map<List<u8>, TypeIdentity>()
    work.push(first)
    while let present(step) = work.pop() {
        match step {
            TypeWork.EnterAlias(id, depth) => {
                let header = declarations[id.module_index].aliases[id.index]
                let parsed = read source_file(sources, id.module_index).syntax
                match header.state {
                    AliasState.Resolved(value) => { values.push(value) },
                    AliasState.ResolvedBorrow(acc, value) => {
                        if !work.is_empty() {
                            let top = work.len() - 1usize
                            if let TypeWork.LeaveAlias(outer_id) = work[top] {
                                work[top] = TypeWork.LeaveAliasBorrow(outer_id, acc)
                            } else if let TypeWork.LeaveAliasBorrow(outer_id, _outer_acc) = work[top],
                                let PointerAccess.Read = acc {
                                work[top] = TypeWork.LeaveAliasBorrow(outer_id, PointerAccess.Read)
                            }
                        }
                        values.push(value)
                    },
                    AliasState.Visiting => {
                        throw CheckError(CheckPhase.Type, node(parsed, header.declaration).span, "cyclic type alias has no concrete target")
                    },
                    AliasState.Unseen => {
                        declarations[id.module_index].aliases[id.index].state = AliasState.Visiting
                        work.push(TypeWork.LeaveAlias(id))
                        work.push(TypeWork.Target(id.module_index, node(parsed, header.target), TypeBindings.Empty, depth, true))
                    }
                }
            },
            TypeWork.LeaveAlias(id) => {
                let value = values[values.len() - 1usize]
                declarations[id.module_index].aliases[id.index].state = AliasState.Resolved(value)
            },
            TypeWork.LeaveAliasBorrow(id, access) => {
                let value = values[values.len() - 1usize]
                declarations[id.module_index].aliases[id.index].state = AliasState.ResolvedBorrow(access, value)
            },
            TypeWork.Target(scope, annotation, bindings, depth, alias_rhs) => {
                let source = source_file(sources, scope)
                let parsed = read source.syntax
                let package_mounts = read mounts[sources[scope].package_index]
                if let present((core, payload)) = try ref_cell_application(sources, declarations, package_mounts, libraries, scope, annotation) {
                    work.push(TypeWork.RefCell(core))
                    work.push(TypeWork.Target(scope, payload, bindings, depth, alias_rhs))
                } else if annotation.kind.is(NodeKind.TypeGroup) {
                    work.push(TypeWork.Target(scope, node(parsed, child(parsed, annotation, 0u32)), bindings, depth, alias_rhs))
                } else if alias_rhs && annotation.kind.is(NodeKind.TypeBorrow) && annotation.children.end - annotation.children.begin == 1u32 {
                    let access = try thin_pointer_access(source.bytes.as_slice(), parsed, annotation)
                    if !work.is_empty() {
                        let top = work.len() - 1usize
                        if let TypeWork.LeaveAlias(id) = work[top] {
                            work[top] = TypeWork.LeaveAliasBorrow(id, access)
                        }
                    }
                    work.push(TypeWork.Target(scope, node(parsed, child(parsed, annotation, 0u32)), bindings, depth, true))
                } else if alias_rhs && annotation.kind.is(NodeKind.TypeSources) && annotation.children.end - annotation.children.begin == 2u32 {
                    let origin = node(parsed, child(parsed, annotation, 1u32))
                    if read source.bytes[origin.span.begin as usize..origin.span.end as usize] != b"static" {
                        throw CheckError(CheckPhase.Name, alias_declaration_span(sources, declarations, work, origin.span),
                            "unknown region or view source")
                    }
                    work.push(TypeWork.Target(scope, node(parsed, child(parsed, annotation, 0u32)), bindings, depth, true))
                } else if annotation.kind.is(NodeKind.TypeOptional) && annotation.children.end - annotation.children.begin == 1u32 {
                    let inner = node(parsed, child(parsed, annotation, 0u32))
                    work.push(TypeWork.PushOptional(annotation.span))
                    work.push(TypeWork.Target(scope, inner, bindings, depth, alias_rhs))
                } else if annotation.kind.is(NodeKind.TypeOutcome) && annotation.children.end - annotation.children.begin == 2u32 {
                    let arguments = node(parsed, child(parsed, annotation, 1u32))
                    if arguments.children.end - arguments.children.begin != 2u32 { throw unsupported_reason(annotation.span, CheckReason.InvalidOutcomeArguments) }
                    let ok = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
                    let err = try generic_type_argument(parsed, child(parsed, arguments, 1u32))
                    let ok_optional = ok.kind.is(NodeKind.TypeOptional)
                    let err_optional = err.kind.is(NodeKind.TypeOptional)
                    let ok_target = if ok_optional { node(parsed, child(parsed, ok, 0u32)) } else { ok }
                    let err_target = if err_optional { node(parsed, child(parsed, err, 0u32)) } else { err }
                    work.push(TypeWork.PushOutcome(annotation.span, ok_optional, err_optional))
                    work.push(TypeWork.Target(scope, err_target, bindings, depth, alias_rhs))
                    work.push(TypeWork.Target(scope, ok_target, bindings, depth, alias_rhs))
                } else if annotation.kind.is(NodeKind.TypeArray) && annotation.children.end - annotation.children.begin == 2u32 {
                    let substitutions = if let TypeBindings.Local(index) = bindings { read environments[index].substitutions }
                        else if let TypeBindings.Outer = bindings { read outer } else { read empty_bindings }
                    values.push(try array_pointee(sources, declarations, package_mounts, libraries, mut registry, scope, annotation, substitutions))
                } else if annotation.kind.is(NodeKind.TypeTuple) {
                    work.push(TypeWork.Tuple(scope, annotation))
                    var position = annotation.children.end
                    while position > annotation.children.begin {
                        position -= 1u32
                        let member = node(parsed, parsed.children[position as usize])
                        if member.kind.is(NodeKind.TypeOutcome) {
                            let arguments = node(parsed, child(parsed, member, 1u32))
                            if arguments.children.end - arguments.children.begin != 2u32 { throw unsupported_reason(member.span, CheckReason.UnsupportedEffectPayload) }
                            let ok_raw = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
                            let err_raw = try generic_type_argument(parsed, child(parsed, arguments, 1u32))
                            let ok_opt = ok_raw.kind.is(NodeKind.TypeOptional)
                            let err_opt = err_raw.kind.is(NodeKind.TypeOptional)
                            let ok_target = if ok_opt { node(parsed, child(parsed, ok_raw, 0u32)) } else { ok_raw }
                            let err_target = if err_opt { node(parsed, child(parsed, err_raw, 0u32)) } else { err_raw }
                            work.push(TypeWork.FinishTupleOutcome(member.span, ok_opt, err_opt))
                            work.push(TypeWork.Target(scope, err_target, bindings, depth, true))
                            work.push(TypeWork.Target(scope, ok_target, bindings, depth, true))
                        } else if member.kind.is(NodeKind.TypeOptional) {
                            let inner = node(parsed, child(parsed, member, 0u32))
                            work.push(TypeWork.PushTupleOptional(member.span))
                            work.push(TypeWork.Target(scope, inner, bindings, depth, true))
                        } else if member.kind.is(NodeKind.TypePointer) {
                            let access = try thin_pointer_access(source.bytes.as_slice(), parsed, member)
                            let pointee = node(parsed, child(parsed, member, 0u32))
                            work.push(TypeWork.PushTuplePointer(access))
                            if pointee.kind.is(NodeKind.TypeSlice) {
                                values.push(Pointee.Scalar(Scalar.U8))
                            } else {
                                work.push(TypeWork.Target(scope, pointee, bindings, depth, true))
                            }
                        } else if member.kind.is(NodeKind.TypeSources) || member.kind.is(NodeKind.TypeBorrow) {
                            let view = if member.kind.is(NodeKind.TypeSources) { node(parsed, child(parsed, member, 0u32)) } else { member }
                            let is_static = member.kind.is(NodeKind.TypeSources) && member.children.end - member.children.begin == 2u32 && {
                                let origin = node(parsed, child(parsed, member, 1u32)).span
                                read source.bytes.as_slice()[origin.begin as usize..origin.end as usize] == b"static"
                            }
                            let access = if view.kind.is(NodeKind.TypeBorrow) {
                                try thin_pointer_access(source.bytes.as_slice(), parsed, view)
                            } else { PointerAccess.Read }
                            let inner = if view.kind.is(NodeKind.TypeBorrow) && view.children.end > view.children.begin {
                                node(parsed, child(parsed, view, 0u32))
                            } else { view }
                            let bound_identity: TypeIdentity? = if inner.kind.is(NodeKind.TypeName) && inner.children.end - inner.children.begin == 1u32 {
                                let ident = node(parsed, child(parsed, inner, 0u32))
                                let sp = try name(source.bytes.as_slice(), parsed, ident)
                                match bindings {
                                    TypeBindings.Empty => none,
                                    TypeBindings.Outer => if let present(v) = outer.get(sp) { present(*v) } else { none },
                                    TypeBindings.Local(idx) => if let present(v) = environments[idx].substitutions.get(sp) { present(*v) } else { none }
                                }
                            } else { none }
                            if let present(b_id) = bound_identity {
                                if registry.store.identity_is_text(b_id) {
                                    work.push(if is_static { TypeWork.PushTupleText } else { TypeWork.PushTupleBorrowedText })
                                } else if let present(b_pt) = registry.store.identity_pointee(b_id) {
                                    work.push(TypeWork.PushTuplePointer(access))
                                    values.push(b_pt)
                                } else {
                                    work.push(TypeWork.PushTuplePointer(access))
                                    values.push(Pointee.Scalar(Scalar.U8))
                                }
                            } else if inner.kind.is(NodeKind.TypeName),
                                let present(NominalType.Text) = try annotation_nominal(sources, declarations, package_mounts, libraries, scope, inner) {
                                work.push(if is_static { TypeWork.PushTupleText } else { TypeWork.PushTupleBorrowedText })
                            } else if !inner.kind.is(NodeKind.TypeSlice) && !inner.kind.is(NodeKind.TypeErased) &&
                                !inner.kind.is(NodeKind.TypeCallable) && !inner.kind.is(NodeKind.TypeBorrow) &&
                                !inner.kind.is(NodeKind.TypeSources) {
                                work.push(TypeWork.PushTuplePointer(access))
                                work.push(TypeWork.Target(scope, inner, bindings, depth, true))
                            } else {
                                work.push(TypeWork.PushTuplePointer(access))
                                values.push(Pointee.Scalar(Scalar.U8))
                            }
                        } else {
                            work.push(TypeWork.PushTuplePointee)
                            work.push(TypeWork.Target(scope, member, bindings, depth, true))
                        }
                    }
                } else if annotation.kind.is(NodeKind.TypeOwner) || (annotation.kind.is(NodeKind.TypePinned) &&
                    node(parsed, child(parsed, annotation, 0u32)).kind.is(NodeKind.TypeOwner)) {
                    if depth >= 128usize {
                        throw CheckError(CheckPhase.Limit, annotation.span, "generic type expansion limit exceeded")
                    }
                    let is_pinned = annotation.kind.is(NodeKind.TypePinned)
                    let owner_node = if is_pinned { node(parsed, child(parsed, annotation, 0u32)) } else { annotation }
                    let origin = try owner_origin(sources, declarations, libraries, source.bytes.as_slice(), parsed, owner_node, is_pinned)
                    let environment = environments.len()
                    environments.push(ApplicationBindings(Map<List<u8>, TypeIdentity>(), with_capacity<TypeIdentity>(1usize)))
                    // The owner node's only child is the payload: it stands in for the argument list.
                    work.push(TypeWork.Argument(ApplicationFrame(origin, false, scope, owner_node, 1usize, bindings, environment,
                        0usize, annotation.span, depth, alias_rhs)))
                } else if annotation.kind.is(NodeKind.TypeApply) {
                    if depth >= 128usize {
                        throw CheckError(CheckPhase.Limit, annotation.span, "generic type expansion limit exceeded")
                    }
                    let base = node(parsed, child(parsed, annotation, 0u32))
                    if !base.kind.is(NodeKind.TypeName) { throw unsupported_reason(base.span, CheckReason.UnsupportedTypeApplication) }
                    let present(target) = try annotation_nominal(sources, declarations, package_mounts,
                        libraries, scope, base) else {
                        if alias_rhs {
                            throw CheckError(CheckPhase.Name, alias_declaration_span(sources, declarations, work, base.span),
                                "unresolved type alias target")
                        }
                        throw unsupported_reason(base.span, CheckReason.UnsupportedTypeApplication)
                    }
                    if let NominalType.Alias(alias_id) = target {
                        // A generic alias: its target, read in the alias's module, with each type
                        // parameter bound to the written argument; region arguments are skipped.
                        let present(alias_parameters) = super.nominal_types.generic_alias_parameters(sources, declarations, alias_id) else {
                            throw unsupported_reason(base.span, CheckReason.UnsupportedTypeApplication)
                        }
                        let actuals = node(parsed, child(parsed, annotation, 1u32))
                        let alias_source = source_file(sources, alias_id.module_index)
                        let alias_parsed = read alias_source.syntax
                        var substitutions = Map<List<u8>, TypeIdentity>()
                        var next_actual = actuals.children.begin
                        for position in alias_parameters.children.begin..alias_parameters.children.end {
                            let parameter = node(alias_parsed, alias_parsed.children[position as usize])
                            if parameter.operation.is_present() { continue }
                            while next_actual < actuals.children.end &&
                                node(parsed, parsed.children[next_actual as usize]).kind.is(NodeKind.TypeRegionArgument) {
                                next_actual += 1u32
                            }
                            if next_actual >= actuals.children.end {
                                throw CheckError(CheckPhase.Type, actuals.span, "missing generic type argument")
                            }
                            let actual = try generic_type_argument(parsed, parsed.children[next_actual as usize])
                            next_actual += 1u32
                            let substituted = if actual.kind.is(NodeKind.TypeName) && actual.children.end - actual.children.begin == 1u32 {
                                let spelling = try name(source.bytes.as_slice(), parsed, node(parsed, child(parsed, actual, 0u32)))
                                match bindings {
                                    TypeBindings.Empty => none,
                                    TypeBindings.Outer => if let present(value) = outer.get(spelling) { present(*value) } else { none },
                                    TypeBindings.Local(index) => if let present(value) = environments[index].substitutions.get(spelling) {
                                        present(*value)
                                    } else { none }
                                }
                            } else { none }
                            let byte_slice = byte_slice_annotation(source.bytes.as_slice(), parsed, actual)
                            let is_slice = byte_slice || actual.kind.is(NodeKind.TypeSlice)
                            let is_text = if substituted.is_present() || !actual.kind.is(NodeKind.TypeName) { false }
                                else if let present(NominalType.Text) = try annotation_nominal(sources, declarations, package_mounts,
                                    libraries, scope, actual) { true } else { false }
                            let argument = if let present(value) = substituted { value }
                                else if byte_slice { registry.store.identity_slice(Pointee.Scalar(Scalar.U8)) }
                                else if is_text { registry.store.identity_text() }
                                else {
                                    let written = if is_slice { node(parsed, child(parsed, actual, 0u32)) } else { actual }
                                    let resolved = if let TypeBindings.Local(index) = bindings {
                                        try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry, mut applications,
                                            environments[index].substitutions, TypeWork.Target(scope, written, TypeBindings.Outer, depth + 1usize, false))
                                    } else {
                                        try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry, mut applications,
                                            outer, TypeWork.Target(scope, written, bindings, depth + 1usize, false))
                                    }
                                    if is_slice { registry.store.identity_slice(resolved) } else { registry.store.identity_named(resolved) }
                                }
                            if argument.is_unknown() { throw unsupported_reason(actual.span, CheckReason.UnsupportedTypeBinding) }
                            let parameter_name = try name(alias_source.bytes.as_slice(), alias_parsed, node(alias_parsed, child(alias_parsed, parameter, 0u32)))
                            let _ = substitutions.insert(take parameter_name, argument)
                        }
                        while next_actual < actuals.children.end {
                            if !node(parsed, parsed.children[next_actual as usize]).kind.is(NodeKind.TypeRegionArgument) {
                                throw CheckError(CheckPhase.Type, actuals.span, "excess generic type arguments")
                            }
                            next_actual += 1u32
                        }
                        let alias_target_id = declarations[alias_id.module_index].aliases[alias_id.index].target
                        let alias_target = node(alias_parsed, alias_target_id)
                        let value = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry, mut applications,
                            substitutions, TypeWork.Target(alias_id.module_index, alias_target, TypeBindings.Outer, depth + 1usize, false))
                        values.push(value)
                        continue
                    }
                    let (origin, is_enum, param_count) = match target {
                        NominalType.Product(origin) => {
                            let header = read declarations[origin.module_index].products[origin.index]
                            if header.parameters.is_empty() && !header.regions.is_empty() {
                                values.push(Pointee.Product(origin))
                                continue
                            }
                            if header.parameters.is_empty() || header.c_layout { throw unsupported_reason(base.span, CheckReason.UnsupportedTypeApplication) }
                            (origin, false, header.parameters.len())
                        },
                        NominalType.Enumeration(origin) => {
                            let header = read declarations[origin.module_index].enumerations[origin.index]
                            if header.parameters.is_empty() && !header.regions.is_empty() {
                                values.push(Pointee.Enumeration(origin))
                                continue
                            }
                            if header.parameters.is_empty() { throw unsupported_reason(base.span, CheckReason.UnsupportedTypeApplication) }
                            (ProductId(origin.module_index, origin.index), true, header.parameters.len())
                        },
                        _ => { throw unsupported_reason(base.span, CheckReason.UnsupportedTypeApplication) }
                    }
                    let actuals = node(parsed, child(parsed, annotation, 1u32))
                    var supplied_count = 0usize
                    for pos in actuals.children.begin..actuals.children.end {
                        if !node(parsed, parsed.children[pos as usize]).kind.is(NodeKind.TypeRegionArgument) {
                            supplied_count += 1usize
                        }
                    }
                    if supplied_count > param_count {
                        throw CheckError(CheckPhase.Type, actuals.span, "excess generic type arguments")
                    }
                    let environment = environments.len()
                    environments.push(ApplicationBindings(Map<List<u8>, TypeIdentity>(), with_capacity<TypeIdentity>(param_count)))
                    work.push(TypeWork.Argument(ApplicationFrame(origin, is_enum, scope, actuals, supplied_count, bindings, environment,
                        0usize, annotation.span, depth, alias_rhs)))
                } else if annotation.kind.is(NodeKind.TypeName) {
                    if annotation.children.end - annotation.children.begin == 1u32 {
                        let identifier = node(parsed, child(parsed, annotation, 0u32))
                        let spelling = try name(source.bytes.as_slice(), parsed, identifier)
                        let binding = match bindings {
                            TypeBindings.Empty => none,
                            TypeBindings.Outer => if let present(value) = outer.get(spelling) { present(*value) } else { none },
                            TypeBindings.Local(index) => if let present(value) = environments[index].substitutions.get(spelling) {
                                present(*value)
                            } else { none }
                        }
                        if let present(value) = binding {
                            let present(ty) = registry.store.identity_pointee(value) else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedTypeBinding) }
                            values.push(ty)
                            continue
                        }
                        if let present(scalar) = primitive_scalar(spelling.as_slice()) { values.push(Pointee.Scalar(scalar)); continue }
                        if spelling.as_slice() == b"Never" { values.push(Pointee.Scalar(Scalar.Never)); continue }
                    }
                    if let present(scalar) = try atomic_scalar_field(sources, declarations, package_mounts, libraries, scope, annotation) {
                        values.push(Pointee.Scalar(scalar))
                        continue
                    }
                    let present(target) = try annotation_nominal(sources, declarations, package_mounts,
                        libraries, scope, annotation) else {
                        if alias_rhs {
                            throw CheckError(CheckPhase.Name, alias_declaration_span(sources, declarations, work, annotation.span),
                                "unresolved type alias target")
                        }
                        throw unsupported_reason(annotation.span, CheckReason.UnsupportedTypeApplication)
                    }
                    if let NominalType.Alias(id) = target {
                        if super.nominal_types.generic_alias_parameters(sources, declarations, id).is_present() {
                            throw CheckError(CheckPhase.Type, annotation.span, "missing generic type argument")
                        }
                        work.push(TypeWork.EnterAlias(id, depth))
                    } else if let NominalType.Product(origin) = target,
                        all_default_parameters(declarations[origin.module_index].products[origin.index].parameters) &&
                        declarations[origin.module_index].products[origin.index].regions.is_empty() &&
                        !declarations[origin.module_index].products[origin.index].c_layout {
                        if depth >= 128usize {
                            throw CheckError(CheckPhase.Limit, annotation.span, "generic type expansion limit exceeded")
                        }
                        let param_count = declarations[origin.module_index].products[origin.index].parameters.len()
                        let environment = environments.len()
                        environments.push(ApplicationBindings(Map<List<u8>, TypeIdentity>(), with_capacity<TypeIdentity>(param_count)))
                        work.push(TypeWork.Argument(ApplicationFrame(origin, false, scope, annotation, 0usize, bindings, environment,
                            0usize, annotation.span, depth, alias_rhs)))
                    } else { values.push(try concrete_nominal(declarations, target, annotation.span)) }
                } else if (annotation.kind.is(NodeKind.TypeSources) || annotation.kind.is(NodeKind.TypeBorrow)) &&
                    declarations[scope].typed_annotations.get(annotation.span.begin).is_none() {
                    // A view written where a type argument stands (a parameter default such as
                    // `P = read Text from r`) resolves to the same pointer identity as an explicit argument.
                    let view = if annotation.kind.is(NodeKind.TypeSources) && annotation.children.end > annotation.children.begin {
                        node(parsed, child(parsed, annotation, 0u32))
                    } else { annotation }
                    let access = if let present(op) = view.operation,
                        read source.bytes[parsed.tokens[op as usize].span.begin as usize..parsed.tokens[op as usize].span.end as usize] == b"mut" {
                        PointerAccess.Mut
                    } else { PointerAccess.Read }
                    var inner_node = if view.kind.is(NodeKind.TypeBorrow) && view.children.end > view.children.begin {
                        node(parsed, child(parsed, view, 0u32))
                    } else { view }
                    while inner_node.kind.is(NodeKind.TypeGroup) && inner_node.children.end > inner_node.children.begin {
                        inner_node = node(parsed, child(parsed, inner_node, 0u32))
                    }
                    let inner_substituted = if inner_node.kind.is(NodeKind.TypeName) && inner_node.children.end - inner_node.children.begin == 1u32 {
                        let spelling = try name(source.bytes.as_slice(), parsed, node(parsed, child(parsed, inner_node, 0u32)))
                        match bindings {
                            TypeBindings.Empty => none,
                            TypeBindings.Outer => if let present(value) = outer.get(spelling) { present(*value) } else { none },
                            TypeBindings.Local(index) => if let present(value) = environments[index].substitutions.get(spelling) {
                                present(*value)
                            } else { none }
                        }
                    } else { none }
                    let is_unsized_target = if let present(sub) = inner_substituted {
                        registry.store.identity_pointee(sub).is_none()
                    } else if byte_slice_annotation(source.bytes.as_slice(), parsed, inner_node) ||
                        inner_node.kind.is(NodeKind.TypeSlice) || inner_node.kind.is(NodeKind.TypeErased) {
                        true
                    } else if inner_node.kind.is(NodeKind.TypeName),
                        let present(NominalType.Text) = try annotation_nominal(sources, declarations,
                            package_mounts, libraries, scope, inner_node) {
                        true
                    } else { false }
                    let tid = if is_unsized_target {
                        registry.store.byte_slice_pointer(access).id()
                    } else if let present(sub) = inner_substituted,
                        let present(payload) = registry.store.identity_pointee(sub) {
                        pointer_identity(sources, declarations, libraries, mut registry, access, payload)
                    } else {
                        let resolved = if let TypeBindings.Local(index) = bindings {
                            capture resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                                mut applications, environments[index].substitutions, TypeWork.Target(scope, inner_node, TypeBindings.Outer, depth + 1usize, false))
                        } else {
                            capture resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                                mut applications, outer, TypeWork.Target(scope, inner_node, bindings, depth + 1usize, false))
                        }
                        let success(payload) = resolved else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedTypePointer) }
                        pointer_identity(sources, declarations, libraries, mut registry, access, payload)
                    }
                    if tid.is_unknown() { throw unsupported_reason(annotation.span, CheckReason.UnsupportedTypePointer) }
                    values.push(Pointee.Store(tid))
                } else {
                    values.push(try product_pointee(sources, declarations, package_mounts, libraries, scope, none, annotation))
                }
            },
            TypeWork.PushOptional(span) => {
                let value = values.pop().or_panic()
                values.push(Pointee.Optional(try optional_payload_from_pointee(mut registry.store, value, span)))
            },
            TypeWork.PushOutcome(span, ok_optional, err_optional) => {
                let err = values.pop().or_panic()
                let ok = values.pop().or_panic()
                let ok_payload = try effect_payload_from_pointee(mut registry.store, ok, ok_optional, span)
                let err_payload = try effect_payload_from_pointee(mut registry.store, err, err_optional, span)
                values.push(Pointee.Store(registry.store.outcome_data(OutcomeType(ok_payload, err_payload)).id()))
            },
            TypeWork.PushTuplePointee => {
                let value = values.pop().or_panic()
                tuple_components.push(try pointee_to_tuple_id(mut registry.store, value, Span(0u32, 0u32, 0u32)))
            },
            TypeWork.PushTupleOptional(span) => {
                let value = values.pop().or_panic()
                let payload = try optional_payload_from_pointee(mut registry.store, value, span)
                tuple_components.push(registry.store.optional_data(payload).id())
            },
            TypeWork.PushTuplePointer(access) => {
                let value = values.pop().or_panic()
                let tid = pointer_identity(sources, declarations, libraries, mut registry, access, value)
                if tid.is_unknown() { throw unsupported_reason(Span(0u32, 0u32, 0u32), CheckReason.UnsupportedTypePointer) }
                tuple_components.push(tid)
            },
            TypeWork.PushTupleText => {
                tuple_components.push(registry.store.text_data(SliceBacking.Static).id())
            },
            TypeWork.PushTupleBorrowedText => {
                tuple_components.push(registry.store.text_data(SliceBacking.Anonymous).id())
            },
            TypeWork.FinishTupleOutcome(span, ok_opt, err_opt) => {
                let err_pointee = values.pop().or_panic()
                let ok_pointee = values.pop().or_panic()
                let ok = try effect_payload_from_pointee(mut registry.store, ok_pointee, ok_opt, span)
                let err = try effect_payload_from_pointee(mut registry.store, err_pointee, err_opt, span)
                tuple_components.push(registry.store.outcome_data(OutcomeType(ok, err)).id())
            },
            TypeWork.Tuple(scope, tuple) => {
                let count = (tuple.children.end - tuple.children.begin) as usize
                let mark = tuple_components.len() - count
                let id = try intern_tuple(sources, declarations, libraries, mut registry, mut applications,
                    source_file(sources, scope).syntax, scope, tuple, read tuple_components.as_slice()[mark..])
                tuple_components.truncate(mark)
                values.push(Pointee.Product(id))
            },
            TypeWork.RefCell(core) => {
                let payload = values.pop().or_panic()
                values.push(Pointee.Product(intern_ref_cell(sources, mut declarations, libraries, mut registry, mut applications, core, payload)))
            },
            TypeWork.Argument(frame) => {
                let parameters = if frame.is_enum {
                    read declarations[frame.origin.module_index].enumerations[frame.origin.index].parameters
                } else {
                    read declarations[frame.origin.module_index].products[frame.origin.index].parameters
                }
                if frame.index == parameters.len() {
                    let environment = environments.pop().or_panic()
                    if frame.is_enum {
                        values.push(Pointee.Enumeration(intern_enum_application(sources, declarations, libraries, mut registry,
                            mut applications, EnumId(frame.origin.module_index, frame.origin.index), take environment.arguments, frame.span, frame.depth)))
                    } else {
                        values.push(Pointee.Product(intern_product_application(sources, declarations, libraries, mut registry,
                            mut applications, frame.origin, take environment.arguments, frame.span, frame.depth)))
                    }
                } else {
                    if frame.index < frame.actual_count {
                        let source = source_file(sources, frame.scope)
                        let parsed = read source.syntax
                        var seen_type = 0usize
                        var arg_id = child(parsed, frame.actuals, 0u32)
                        for pos in frame.actuals.children.begin..frame.actuals.children.end {
                            let candidate = parsed.children[pos as usize]
                            if node(parsed, candidate).kind.is(NodeKind.TypeRegionArgument) { continue }
                            if seen_type == frame.index {
                                arg_id = candidate
                                break
                            }
                            seen_type += 1usize
                        }
                        let actual = try generic_type_argument(parsed, arg_id)
                        let substituted = if actual.kind.is(NodeKind.TypeName) && actual.children.end - actual.children.begin == 1u32 {
                            let spelling = try name(source.bytes.as_slice(), parsed, node(parsed, child(parsed, actual, 0u32)))
                            match frame.bindings {
                                TypeBindings.Empty => none,
                                TypeBindings.Outer => if let present(value) = outer.get(spelling) { present(*value) } else { none },
                                TypeBindings.Local(index) => if let present(value) = environments[index].substitutions.get(spelling) {
                                    present(*value)
                                } else { none }
                            }
                        } else { none }
                        if let present(value) = substituted {
                            work.push(TypeWork.Bind(frame, present(value)))
                        } else if actual.kind.is(NodeKind.TypeSources) || actual.kind.is(NodeKind.TypeBorrow) {
                            let view = if actual.kind.is(NodeKind.TypeSources) && actual.children.end > actual.children.begin {
                                node(parsed, child(parsed, actual, 0u32))
                            } else { actual }
                            let access = if let present(op) = view.operation,
                                read source.bytes[parsed.tokens[op as usize].span.begin as usize..parsed.tokens[op as usize].span.end as usize] == b"mut" {
                                PointerAccess.Mut
                            } else { PointerAccess.Read }
                            var inner_node = if view.kind.is(NodeKind.TypeBorrow) && view.children.end > view.children.begin {
                                node(parsed, child(parsed, view, 0u32))
                            } else { view }
                            while inner_node.kind.is(NodeKind.TypeGroup) && inner_node.children.end > inner_node.children.begin {
                                inner_node = node(parsed, child(parsed, inner_node, 0u32))
                            }
                            let inner_substituted = if inner_node.kind.is(NodeKind.TypeName) && inner_node.children.end - inner_node.children.begin == 1u32 {
                                let spelling = try name(source.bytes.as_slice(), parsed, node(parsed, child(parsed, inner_node, 0u32)))
                                match frame.bindings {
                                    TypeBindings.Empty => none,
                                    TypeBindings.Outer => if let present(value) = outer.get(spelling) { present(*value) } else { none },
                                    TypeBindings.Local(index) => if let present(value) = environments[index].substitutions.get(spelling) {
                                        present(*value)
                                    } else { none }
                                }
                            } else { none }
                            let is_unsized_target = if let present(sub) = inner_substituted {
                                registry.store.identity_pointee(sub).is_none()
                            } else if byte_slice_annotation(source.bytes.as_slice(), parsed, inner_node) ||
                                inner_node.kind.is(NodeKind.TypeSlice) || inner_node.kind.is(NodeKind.TypeErased) {
                                true
                            } else if inner_node.kind.is(NodeKind.TypeName),
                                let present(NominalType.Text) = try annotation_nominal(sources, declarations,
                                    mounts[sources[frame.scope].package_index], libraries, frame.scope, inner_node) {
                                true
                            } else { false }
                            let tid = if is_unsized_target {
                                registry.store.byte_slice_pointer(access).id()
                            } else if let present(sub) = inner_substituted,
                                let present(payload) = registry.store.identity_pointee(sub) {
                                pointer_identity(sources, declarations, libraries, mut registry, access, payload)
                            } else if inner_node.kind.is(NodeKind.TypeArray) {
                                let arr = Pointee.Array(try scalar_array_annotation(source.bytes.as_slice(), parsed, inner_node))
                                pointer_identity(sources, declarations, libraries, mut registry, access, arr)
                            } else {
                                let resolved = if let TypeBindings.Local(index) = frame.bindings {
                                    capture resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                                        mut applications, environments[index].substitutions, TypeWork.Target(frame.scope, inner_node, TypeBindings.Outer, frame.depth + 1usize, false))
                                } else {
                                    capture resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                                        mut applications, outer, TypeWork.Target(frame.scope, inner_node, frame.bindings, frame.depth + 1usize, false))
                                }
                                let success(payload) = resolved else { throw unsupported_reason(actual.span, CheckReason.UnsupportedTypePointer) }
                                pointer_identity(sources, declarations, libraries, mut registry, access, payload)
                            }
                            if tid.is_unknown() { throw unsupported_reason(actual.span, CheckReason.UnsupportedTypePointer) }
                            work.push(TypeWork.Bind(frame, present(TypeIdentity.Store(tid))))
                        } else if byte_slice_annotation(source.bytes.as_slice(), parsed, actual) ||
                            actual.kind.is(NodeKind.TypeSlice) {
                            if !parameters[frame.index].unsized {
                                throw CheckError(CheckPhase.Type, actual.span, "generic type argument must be sized")
                            }
                            // `[T]` binds its element; names under local bindings resolve against that application's substitutions.
                            var element = Pointee.Scalar(Scalar.U8)
                            if actual.kind.is(NodeKind.TypeSlice) && !byte_slice_annotation(source.bytes.as_slice(), parsed, actual) {
                                let elem = node(parsed, child(parsed, actual, 0u32))
                                let resolved = if let TypeBindings.Local(index) = frame.bindings {
                                    capture resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                                        mut applications, environments[index].substitutions, TypeWork.Target(frame.scope, elem, TypeBindings.Outer, frame.depth, false))
                                } else {
                                    capture resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                                        mut applications, outer, TypeWork.Target(frame.scope, elem, frame.bindings, frame.depth, false))
                                }
                                let success(found) = resolved else { throw unsupported_reason(actual.span, CheckReason.UnsupportedTypeBinding) }
                                if SliceElement.from_pointee(found).is_none() { throw unsupported_reason(actual.span, CheckReason.UnsupportedTypeBinding) }
                                element = found
                            }
                            work.push(TypeWork.Bind(frame, present(registry.store.identity_slice(element))))
                        } else if actual.kind.is(NodeKind.TypeErased) {
                            if !parameters[frame.index].unsized {
                                throw CheckError(CheckPhase.Type, actual.span, "generic type argument must be sized")
                            }
                            let erased = if let present(shape) = super.nominal_types.erased_view(declarations, parsed, frame.scope, actual) {
                                registry.store.identity_erased(shape)
                            } else { TypeIdentity.unknown() }
                            work.push(TypeWork.Bind(frame, present(erased)))
                        } else if let present(scalar) = try atomic_scalar_field(sources, declarations,
                            mounts[sources[frame.scope].package_index], libraries, frame.scope, actual) {
                            work.push(TypeWork.Bind(frame, present(registry.store.identity_named(Pointee.Scalar(scalar)))))
                        } else if actual.kind.is(NodeKind.TypeName),
                            let present(NominalType.Text) = try annotation_nominal(sources, declarations,
                                mounts[sources[frame.scope].package_index], libraries, frame.scope, actual) {
                            if !parameters[frame.index].unsized {
                                throw CheckError(CheckPhase.Type, actual.span, "generic type argument must be sized")
                            }
                            work.push(TypeWork.Bind(frame, present(registry.store.identity_text())))
                        } else if actual.kind.is(NodeKind.TypeOptional) {
                            work.push(TypeWork.Bind(frame, none))
                            work.push(TypeWork.Target(frame.scope, actual, frame.bindings, frame.depth + 1usize, frame.alias_rhs))
                        } else if actual.kind.is(NodeKind.TypePointer) {
                            let access = try thin_pointer_access(source.bytes.as_slice(), parsed, actual)
                            let pointee = node(parsed, child(parsed, actual, 0u32))
                            if pointee.kind.is(NodeKind.TypeSlice) {
                                let tid = pointer_identity(sources, declarations, libraries, mut registry, access, Pointee.Scalar(Scalar.U8))
                                work.push(TypeWork.Bind(frame, present(TypeIdentity.Store(tid))))
                            } else if pointee.kind.is(NodeKind.TypeArray) {
                                let arr = Pointee.Array(try scalar_array_annotation(source.bytes.as_slice(), parsed, pointee))
                                let tid = pointer_identity(sources, declarations, libraries, mut registry, access, arr)
                                work.push(TypeWork.Bind(frame, present(TypeIdentity.Store(tid))))
                            } else {
                                work.push(TypeWork.BindPointer(frame, access))
                                work.push(TypeWork.Target(frame.scope, pointee, frame.bindings, frame.depth + 1usize, frame.alias_rhs))
                            }
                        } else if actual.kind.is(NodeKind.TypeCallable) {
                            let tid = pointer_identity(sources, declarations, libraries, mut registry, PointerAccess.Read, Pointee.Scalar(Scalar.U8))
                            work.push(TypeWork.Bind(frame, present(TypeIdentity.Store(tid))))
                        } else {
                            work.push(TypeWork.Bind(frame, none))
                            work.push(TypeWork.Target(frame.scope, actual, frame.bindings, frame.depth + 1usize, frame.alias_rhs))
                        }
                    } else {
                        let present(default_type) = parameters[frame.index].default_type else {
                            throw CheckError(CheckPhase.Type, frame.actuals.span, "missing generic type argument")
                        }
                        work.push(TypeWork.Bind(frame, none))
                        work.push(TypeWork.Target(frame.origin.module_index, default_type, TypeBindings.Local(frame.environment),
                            frame.depth + 1usize, false))
                    }
                }
            },
            TypeWork.Bind(frame, resolved) => {
                let argument = if let present(value) = resolved { value } else { registry.store.identity_named(values.pop().or_panic()) }
                let stored = argument
                let parameter = if frame.is_enum {
                    read declarations[frame.origin.module_index].enumerations[frame.origin.index].parameters[frame.index]
                } else {
                    read declarations[frame.origin.module_index].products[frame.origin.index].parameters[frame.index]
                }
                environments[frame.environment].arguments.push(argument)
                let _ = environments[frame.environment].substitutions.insert(parameter.name.as_slice().to_vec(), take stored)
                var next = frame
                next.index += 1usize
                work.push(TypeWork.Argument(next))
            },
            TypeWork.BindPointer(frame, access) => {
                let tid = pointer_identity(sources, declarations, libraries, mut registry, access, values.pop().or_panic())
                if tid.is_unknown() { throw unsupported_reason(frame.actuals.span, CheckReason.UnsupportedTypePointer) }
                let argument = TypeIdentity.Store(tid)
                let stored = argument
                let parameter = if frame.is_enum {
                    read declarations[frame.origin.module_index].enumerations[frame.origin.index].parameters[frame.index]
                } else {
                    read declarations[frame.origin.module_index].products[frame.origin.index].parameters[frame.index]
                }
                environments[frame.environment].arguments.push(argument)
                let _ = environments[frame.environment].substitutions.insert(parameter.name.as_slice().to_vec(), take stored)
                var next = frame
                next.index += 1usize
                work.push(TypeWork.Argument(next))
            }
        }
    }
    values.pop().or_panic()
}

fn callable_scalar(read source: SourceFile, item: SyntaxNode): Scalar? {
    if !item.kind.is(NodeKind.TypeName) { return none }
    primitive_scalar(source.bytes.as_slice()[item.span.begin as usize..item.span.end as usize])
}

// An owned aggregate result of a function type: a concrete product or enumeration that is not
// C-laid-out and carries no regions, directly or through the template it applies.
fn callable_aggregate_result(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, annotation: SyntaxNode): DataType? throws CheckError {
    let success(pt) = capture product_pointee(sources, declarations, mounts, libraries, owner, none, annotation) else { return none }
    let result = match pt {
        Pointee.Product(id) => {
            let header = read declarations[id.module_index].products[id.index]
            if header.c_layout || !header.regions.is_empty() || !header.parameters.is_empty() { return none }
            let origin = if let present(app) = header.application.as_view() { app.origin } else { id }
            if !declarations[origin.module_index].products[origin.index].regions.is_empty() { return none }
            let present(ty) = store.product_id_type(id) else { return none }
            DataType.Store(ty)
        },
        Pointee.Enumeration(id) => {
            let header = read declarations[id.module_index].enumerations[id.index]
            if !header.regions.is_empty() || !header.parameters.is_empty() { return none }
            let origin = if let present(app) = header.application.as_view() { app.origin } else { id }
            if !declarations[origin.module_index].enumerations[origin.index].regions.is_empty() { return none }
            let present(ty) = store.enumeration_id_type(id) else { return none }
            DataType.Store(ty)
        },
        _ => { return none }
    }
    if !store.type_parameters(result.id()).is_empty() { return none }
    present(result)
}

fn callable_signature(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, item: SyntaxNode): CallableSignature? throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let count = item.children.end - item.children.begin
    var off = 0u32
    var is_unsafe = false
    var c_abi = false
    var c_unwind = false
    while off < count {
        let part = node(parsed, child(parsed, item, off))
        if !part.kind.is(NodeKind.TypeModifier) && !part.kind.is(NodeKind.Modifier) { break }
        let present(operation) = part.operation else { return none }
        let token = parsed.tokens[operation as usize].span
        let word = read bytes[token.begin as usize..token.end as usize]
        if word == b"unsafe" {
            is_unsafe = true
        } else if word == b"extern" && part.children.end - part.children.begin == 1u32 {
            let abi = node(parsed, child(parsed, part, 0u32)).span
            let spelling = read bytes[abi.begin as usize..abi.end as usize]
            if spelling != b"\"C\"" && spelling != b"\"C-unwind\"" { return none }
            c_abi = true
            c_unwind = spelling == b"\"C-unwind\""
        } else { return none }
        off += 1u32
    }
    if count < off + 2u32 || count > off + 3u32 { return none }
    let list = node(parsed, child(parsed, item, off))
    if !list.kind.is(NodeKind.TypeParameters) { return none }
    let res_node = node(parsed, child(parsed, item, off + 1u32))
    let (result, outcome) = if let present(s) = callable_scalar(source, res_node) { (DataType.from_scalar(s), none) }
        else if res_node.kind.is(NodeKind.TypeOutcome) {
            let args = node(parsed, child(parsed, res_node, 1u32))
            if args.children.end - args.children.begin != 2u32 { return none }
            let ok_node = try generic_type_argument(parsed, child(parsed, args, 0u32))
            let err_node = try generic_type_argument(parsed, child(parsed, args, 1u32))
            let ok = try field_effect_payload(store, sources, declarations, mounts, libraries, owner, none, ok_node)
            let err = try field_effect_payload(store, sources, declarations, mounts, libraries, owner, none, err_node)
            (DataType.from_scalar(Scalar.Unit), present(OutcomeType(ok, err)))
        } else if let present(aggregate) = try callable_aggregate_result(store, sources, declarations, mounts, libraries, owner, res_node) {
            (aggregate, none)
        } else { return none }
    let error = if count == off + 3u32 {
        let effect = node(parsed, child(parsed, item, off + 2u32))
        if !effect.kind.is(NodeKind.TypeEffect) { return none }
        let annotation = node(parsed, child(parsed, effect, 0u32))
        if !annotation.kind.is(NodeKind.TypeName) { return none }
        match try product_pointee(sources, declarations, mounts, libraries, owner, none, annotation) {
            Pointee.Scalar(scalar) => present(nylon_types.CopyPayload.Scalar(scalar)),
            Pointee.Product(id) => {
                let header = read declarations[id.module_index].products[id.index]
                if header.c_layout || !header.regions.is_empty() { return none }
                present(nylon_types.CopyPayload.Product(id))
            },
            Pointee.Enumeration(id) => {
                if !declarations[id.module_index].enumerations[id.index].copyable { return none }
                present(nylon_types.CopyPayload.Enumeration(id))
            },
            _ => none
        }
    } else { none }
    var parameters = List<DataType>()
    for index in list.children.begin..list.children.end {
        let parameter = node(parsed, parsed.children[index as usize])
        if !parameter.kind.is(NodeKind.TypeParameter) { return none }
        let annotation = node(parsed, child(parsed, parameter, 0u32))
        // `take` passes the value itself, as an unmarked parameter does (`fn(take i32): i32` is `fn(i32): i32`).
        let taken = if let present(operation) = parameter.operation {
            let taken_span = parsed.tokens[operation as usize].span
            read bytes[taken_span.begin as usize..taken_span.end as usize] == b"take"
        } else { false }
        let value = if !taken, let present(operation) = parameter.operation {
            if !annotation.kind.is(NodeKind.TypeName) { return none }
            let span = parsed.tokens[operation as usize].span
            let mode = read bytes[span.begin as usize..span.end as usize]
            if mode == b"read" {
                match try annotation_nominal(sources, declarations, mounts, libraries, owner, annotation) {
                    present(NominalType.Text) => store.find_text_data(SliceBacking.Anonymous).or_panic(),
                    present(NominalType.Product(id)) => {
                        let header = read declarations[id.module_index].products[id.index]
                        if header.name.as_slice() == b"Path" || header.name.as_slice() == b"OsStr" { store.read_byte_product(id) }
                        else { store.place(Pointee.Product(id), PointerAccess.Read) }
                    },
                    _ => { return none }
                }
            } else if mode == b"mut" {
                let pt = try product_pointee(sources, declarations, mounts, libraries, owner, none, annotation)
                match pt {
                    Pointee.Product(id) => {
                        let header = read declarations[id.module_index].products[id.index]
                        if header.c_layout { return none }
                        store.place(Pointee.Product(id), PointerAccess.Mut)
                    },
                    Pointee.Scalar(scalar) => store.place(Pointee.Scalar(scalar), PointerAccess.Mut),
                    _ => { return none }
                }
            } else { return none }
        } else if annotation.kind.is(NodeKind.TypePointer) {
            let FieldType.Store(tid) =
                try product_field_type(store, sources, declarations, mounts, libraries, owner, none, annotation) else { return none }
            DataType.Store(tid)
        } else if let present(scalar) = callable_scalar(source, annotation) {
            DataType.from_scalar(scalar)
        } else {
            let success(pt) = capture product_pointee(sources, declarations, mounts, libraries, owner, none, annotation) else { return none }
            match pt {
                Pointee.Scalar(scalar) => DataType.from_scalar(scalar),
                Pointee.Product(id) => {
                    let header = read declarations[id.module_index].products[id.index]
                    if !header.copyable || header.c_layout || !header.regions.is_empty() { return none }
                    store.product_data(id)
                },
                Pointee.Enumeration(id) => {
                    if !declarations[id.module_index].enumerations[id.index].copyable { return none }
                    store.enumeration_data(id)
                },
                _ => { return none }
            }
        }
        parameters.push(value)
    }
    // An aggregate result is returned by value; a throwing one would need an owned invoke.
    if result.scalar().is_none() && error.is_present() { return none }
    if c_abi {
        if error.is_present() || outcome.is_present() || result.is_scalar(Scalar.Never) ||
            !store.is_c_value(result) { return none }
        for parameter in parameters.as_slice() {
            if !store.is_c_value(parameter) || parameter.is_scalar(Scalar.Never) { return none }
        }
    }
    present(CallableSignature(take parameters, result, error, outcome, is_unsafe, c_abi, c_unwind))
}

fn append_callable_key(read store: nylon_types.TypeStore, mut key: List<usize>, value: DataType): Unit {
    if let present(pointer) = store.pointer_of(value) {
            key.push(1usize)
            key.push(pointer.access as usize)
            match pointer.pointee {
                Pointee.Scalar(s) => { key.push(0usize); key.push(s as usize) },
                Pointee.Product(p) => { key.push(1usize); key.push(p.module_index); key.push(p.index) },
                Pointee.Enumeration(e) => { key.push(2usize); key.push(e.module_index); key.push(e.index) },
                other => { let (a, b, c) = other.identity_key(); key.push(a); key.push(b); key.push(c) }
            }
        } else if let present((id, place_access)) = store.product_place(value), let PointerAccess.Mut = place_access { key.push(3usize); key.push(id.module_index); key.push(id.index)         } else if let present((scalar, place_access)) = store.scalar_place(value), let PointerAccess.Mut = place_access { key.push(11usize); key.push(scalar as usize) } else if let present((id, place_access)) = store.product_place(value), let PointerAccess.Read = place_access { key.push(9usize); key.push(id.module_index); key.push(id.index) } else if let present(scalar) = value.scalar() { key.push(0usize); key.push(scalar as usize) } else if let present(id) = store.product_of(value) { key.push(4usize); key.push(id.module_index); key.push(id.index) } else if let present(id) = store.enumeration_of(value) { key.push(5usize); key.push(id.module_index); key.push(id.index)         } else if let present(id) = store.read_byte_product_of(value) { key.push(10usize); key.push(id.module_index); key.push(id.index) } else if let present(SliceBacking.Anonymous) = store.text_backing_of(value) { key.push(2usize) } else { core.panic.panic("unsupported callable key") }
}

// The store type of a scalar, declared or already recorded annotation.
fn annotation_data(read store: nylon_types.TypeStore, read bytes: [u8], read parsed: Parsed,
    read declarations: List<Declarations>, owner: usize, annotation: SyntaxNode): DataType? {
    var current = annotation
    while current.kind.is(NodeKind.TypeGroup) && current.children.end - current.children.begin == 1u32 {
        current = node(parsed, parsed.children[current.children.begin as usize])
    }
    if let present(found) = declarations[owner].typed_annotations.get(current.span.begin) { return present(DataType.Store(*found)) }
    if !current.kind.is(NodeKind.TypeName) || current.children.end - current.children.begin != 1u32 { return none }
    if let success(scalar) = capture scalar_type(bytes, current) { return present(DataType.from_scalar(scalar)) }
    let spelling = read bytes[current.span.begin as usize..current.span.end as usize]
    let nominal: NominalType? = if let present(found) = declarations[owner].type_names.get(spelling.to_vec()) {
        present(*found)
    } else if let present(imported) = declarations[owner].imports.get(spelling.to_vec()) {
        imported.nominal
    } else { none }
    let id: TypeId? = match nominal {
        present(NominalType.Product(product)) =>
            if declarations[product.module_index].products[product.index].parameters.is_empty() {
                store.product_id_type(product)
            } else { none },
        present(NominalType.Enumeration(enumeration)) =>
            if declarations[enumeration.module_index].enumerations[enumeration.index].parameters.is_empty() {
                store.enumeration_id_type(enumeration)
            } else { none },
        _ => none
    }
    let present(found) = id else { return none }
    present(DataType.Store(found))
}

// Annotation-only uses (`alias F = fn(i32): i32`, `for<region r> fn(..)`, a `[i32]` type argument)
// look the type up by span.
internal fn record_callable_annotations(mut store: nylon_types.TypeStore, read sources: List<SourceModule>,
    mut declarations: List<Declarations>): Unit {
    for owner in 0usize..sources.len() {
        let parsed = read source_file(sources, owner).syntax
        let bytes = source_file(sources, owner).bytes.as_slice()
        for item in parsed.nodes.as_slice() {
            if item.kind.is(NodeKind.TypeSlice) && item.children.end - item.children.begin == 1u32,
                !declarations[owner].typed_annotations.contains_key(item.span.begin) {
                let element = node(parsed, child(parsed, item, 0u32))
                if let success(scalar) = capture scalar_type(bytes, element) {
                    let tid = store.slice_type(scalar_to_store(scalar))
                    let _ = declarations[owner].typed_annotations.insert(item.span.begin, tid)
                }
                continue
            }
            // An array of a declared type, such as `[Key; 4]`.
            if item.kind.is(NodeKind.TypeArray) && item.children.end - item.children.begin == 2u32,
                !declarations[owner].typed_annotations.contains_key(item.span.begin) {
                let element = node(parsed, child(parsed, item, 0u32))
                if let success(_) = capture scalar_type(bytes, element) { continue }
                if let success(count) = capture literal_array_count(bytes, node(parsed, child(parsed, item, 1u32))),
                    let present(payload) = annotation_data(store, bytes, parsed, declarations, owner, element) {
                    let extent = store.constant(TypeId.usize(), count as i64)
                    let tid = store.array_type(payload.id(), extent)
                    let _ = declarations[owner].typed_annotations.insert(item.span.begin, tid)
                }
                continue
            }
            // A parenthesized type, such as the `(Outcome<i32, i32>)` argument of `Poll<..>`, is its inner type.
            if item.kind.is(NodeKind.TypeGroup) && item.children.end - item.children.begin == 1u32,
                !declarations[owner].typed_annotations.contains_key(item.span.begin) {
                let inner = node(parsed, child(parsed, item, 0u32))
                if let present(found) = declarations[owner].typed_annotations.get(inner.span.begin) {
                    let tid = *found
                    let _ = declarations[owner].typed_annotations.insert(item.span.begin, tid)
                }
                continue
            }
            // Outcomes of declared types are interned here, inner ones first, since signature
            // resolution only reads the store.
            if item.kind.is(NodeKind.TypeOutcome) && item.children.end - item.children.begin == 2u32 {
                let arguments = node(parsed, child(parsed, item, 1u32))
                if arguments.children.end - arguments.children.begin != 2u32 { continue }
                let success(ok_syntax) = capture generic_type_argument(parsed, child(parsed, arguments, 0u32)) else { continue }
                let success(err_syntax) = capture generic_type_argument(parsed, child(parsed, arguments, 1u32)) else { continue }
                let present(ok) = annotation_data(store, bytes, parsed, declarations, owner, ok_syntax) else { continue }
                let present(err) = annotation_data(store, bytes, parsed, declarations, owner, err_syntax) else { continue }
                if let present(ok_payload) = store.effect_payload(ok), let present(err_payload) = store.effect_payload(err) {
                    let interned = store.outcome_data(OutcomeType(ok_payload, err_payload))
                    let _ = declarations[owner].typed_annotations.insert(item.span.begin, interned.id())
                }
                continue
            }
            var callable = item
            if item.kind.is(NodeKind.TypeFor) && item.children.end > item.children.begin {
                callable = node(parsed, child(parsed, item, item.children.end - item.children.begin - 1u32))
            }
            if !callable.kind.is(NodeKind.TypeCallable) { continue }
            let present(id) = declarations[owner].callable_types.get(callable.span.begin) else { continue }
            let tid = store.callable_data(*id).id()
            let _ = declarations[owner].typed_annotations.insert(item.span.begin, tid)
        }
    }
}

internal fn collect_callable_types(mut store: nylon_types.TypeStore, read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>): Unit {
    var interned = Map<List<usize>, usize>()
    var callables = List<CallableSignature>()
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let package_index = sources[owner].package_index
        for item in source.syntax.nodes.as_slice() {
            if !item.kind.is(NodeKind.TypeCallable) { continue }
            let success(present(signature)) = take capture callable_signature(store, sources, declarations,
                mounts[package_index], libraries, owner, item) else { continue }
            var key = List<usize>()
            key.push(signature.result.id().index as usize)
            key.push(signature.unsafe_call as usize)
            key.push(signature.c_abi as usize)
            key.push(signature.c_unwind as usize)
            if let present(o) = signature.outcome {
                key.push(7usize)
                append_callable_key(store, mut key, store.effect_value_type(o.ok))
                append_callable_key(store, mut key, store.effect_value_type(o.err))
            } else { key.push(8usize) }
            if let present(error) = signature.error { append_callable_key(store, mut key, store.copy_value_type(error)) }
            else { key.push(6usize) }
            for parameter in signature.parameters.as_slice() { append_callable_key(store, mut key, parameter) }
            let id = if let present(id) = interned.get(key) { *id } else {
                let _ = interned.insert(take key, callables.len())
                callables.push(take signature)
                callables.len() - 1usize
            }
            let _ = declarations[owner].callable_types.insert(item.span.begin, id)
        }
    }
    declarations[0usize].callables = take callables
    for id in 0usize..declarations[0usize].callables.len() {
        let _ = store.define_native_callable(id, read declarations[0usize].callables[id])
        if let present(err) = declarations[0usize].callables[id].error { let _ = store.optional_data(err) }
    }
}

// Port of the erased-type interning of bootstrap/types/erasure.cpp: every `any I` over a bare
// interface gets one program-wide shape. Methods and parents are filled once witnesses are typed
// (checking/erasure.ny fill_erased_shapes).
internal fn collect_erased_types(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>): Unit {
    var interned = Map<(usize, usize), usize>()
    var contracts = List<(usize, usize)>()
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let package_index = sources[owner].package_index
        for item in source.syntax.nodes.as_slice() {
            if !item.kind.is(NodeKind.TypeErased) || item.children.begin >= item.children.end { continue }
            let bound = node(source.syntax, child(source.syntax, item, 0u32))
            let head = if bound.kind.is(NodeKind.TypeApply) && bound.children.begin < bound.children.end {
                node(source.syntax, child(source.syntax, bound, 0u32))
            } else { bound }
            if !head.kind.is(NodeKind.TypeName) { continue }
            let success(present(NominalType.Interface(contract))) = capture annotation_nominal(sources, declarations,
                mounts[package_index], libraries, owner, head) else { continue }
            let key = (contract.module_index, contract.index)
            let id = if let present(id) = interned.get(key) { *id } else {
                let copied0 = key; let _ = interned.insert(copied0, contracts.len())
                contracts.push(key)
                contracts.len() - 1usize
            }
            let _ = declarations[owner].erased_types.insert(item.span.begin, id)
        }
    }
    var shapes = List<nylon_types.ErasedShape>()
    for (module_index, index) in contracts.as_slice() {
        shapes.push(nylon_types.ErasedShape(declarations[module_index].interfaces.declaration_name(index),
            List<nylon_types.ErasedMethod>(), List<usize>(), List<u8>()))
    }
    declarations[0usize].erased_shapes = take shapes
    declarations[0usize].erased_interfaces = take contracts
}

fn register_coroutine_future_witnesses(mut declarations: List<Declarations>): Unit {
    let zero_span = Span(0u32, 0u32, 0u32)
    var future_id: interfaces.InterfaceId? = none
    for owner in 0usize..declarations.len() {
        if let present(found) = declarations[owner].type_names.get(b"Future".to_vec()),
            let NominalType.Interface(id) = *found,
            id.module_index == owner,
            (capture declarations[owner].interfaces.associated_index(id.index, b"Output".to_vec(), zero_span)).is_success() {
            future_id = present(id)
            break
        }
    }
    let present(fid) = future_id else { return }
    var pending = List<(ProductId, FunctionId, DataType)>()
    for owner in 0usize..declarations.len() {
        for prod_idx in 0usize..declarations[owner].products.len() {
            if let present(info) = declarations[owner].coroutines.get(prod_idx) {
                let (poll_id, _, output_ty) = *info
                pending.push((ProductId(owner, prod_idx), poll_id, output_ty))
            }
        }
    }
    for (prod_id, poll_id, output_ty) in pending.as_slice() {
        let output_pt = if let present(s) = output_ty.scalar() { Pointee.Scalar(s) } else { Pointee.Scalar(Scalar.Unit) }
        var assoc = Map<List<u8>, Pointee>()
        let _ = assoc.insert(b"Output".to_vec(), output_pt)
        if let present(witness) = declarations[fid.module_index].interfaces.register_generic_witness(
            fid.index, interfaces.Target.Product(prod_id), List<Pointee>(), assoc, zero_span) {
            declarations[fid.module_index].interfaces.add_typed_default(witness, b"poll".to_vec(), poll_id)
        }
    }
}

// Fill each erased shape once witnesses are typed: the interface's methods in source order, each
// typed off one witness (the receiver is the erased data pointer), then one slot per direct parent.
internal fn fill_erased_shapes(read sources: List<SourceModule>, mut declarations: List<Declarations>): Unit {
    register_coroutine_future_witnesses(mut declarations)
    var contracts = core.mem.replace(mut declarations[0usize].erased_interfaces, List<(usize, usize)>())
    var shapes = core.mem.replace(mut declarations[0usize].erased_shapes, List<nylon_types.ErasedShape>())
    var cursor = 0usize
    while cursor < contracts.len() {
        let (module_index, index) = contracts[cursor]
        var parents = List<usize>()
        var pending = List<(usize, usize)>()
        for parent in declarations[module_index].interfaces.parents(index) {
            pending.push((parent.contract.module_index, parent.contract.index))
        }
        for (parent_module, parent_index) in pending.as_slice() {
            var found: usize? = none
            for position in 0usize..contracts.len() {
                if contracts[position].0 == parent_module && contracts[position].1 == parent_index { found = present(position) }
            }
            let id = if let present(id) = found { id } else {
                contracts.push((parent_module, parent_index))
                shapes.push(nylon_types.ErasedShape(declarations[parent_module].interfaces.declaration_name(parent_index),
                    List<nylon_types.ErasedMethod>(), List<usize>(), List<u8>()))
                contracts.len() - 1usize
            }
            parents.push(id)
        }
        var methods = List<nylon_types.ErasedMethod>()
        let source = source_file(sources, module_index)
        let table = read declarations[module_index].interfaces
        let declared = table.method_declarations(index)
        if !declared.is_empty() {
            for method_id in declared {
                let item = node(source.syntax, method_id)
                var is_async = false
                for ci in item.children.begin..item.children.end {
                    let ch = node(source.syntax, source.syntax.children[ci as usize])
                    if ch.kind.is(NodeKind.Modifier) &&
                        read source.bytes.as_slice()[ch.span.begin as usize..ch.span.end as usize] == b"async" {
                        is_async = true
                        break
                    }
                }
                if is_async {
                    let present(method_name) = function_name_of(source.bytes.as_slice(), source.syntax, item) else { continue }
                    var message = b"async method '".to_vec()
                    append_bytes(mut message, method_name.as_slice())
                    append_bytes(mut message, b"' is not available through 'any ")
                    append_bytes(mut message, shapes[cursor].name.as_slice())
                    append_bytes(mut message, b"'")
                    methods.push(nylon_types.ErasedMethod(take method_name, false, List<DataType>(), DataType.from_scalar(Scalar.Unit), take message, none))
                    continue
                }
                let success(shape) = capture interfaces.method_shape(source.bytes.as_slice(), source.syntax, item) else {
                    // Async methods have no dispatch shape: calls through the view are rejected.
                    if !declaration_has_word(source.bytes.as_slice(), item.span.begin, item.span.end, b"async") { continue }
                    let present(method_name) = function_name_of(source.bytes.as_slice(), source.syntax, item) else { continue }
                    var message = b"async method '".to_vec()
                    append_bytes(mut message, method_name.as_slice())
                    append_bytes(mut message, b"' is not available through 'any ")
                    append_bytes(mut message, shapes[cursor].name.as_slice())
                    append_bytes(mut message, b"'")
                    methods.push(nylon_types.ErasedMethod(take method_name, false, List<DataType>(), DataType.from_scalar(Scalar.Unit), take message, none))
                    continue
                }
                for parameter in shape.parameters.as_slice() {
                    let parameter_node = node(source.syntax, parameter)
                    if declaration_has_word(source.bytes.as_slice(), parameter_node.span.begin, parameter_node.span.end, b"Self") {
                        shapes[cursor].blocked = b"interface method is not dispatchable: it takes a Self input".to_vec()
                    }
                }
                if shape.receiver_mode as u32 == interfaces.Receiver.Static as u32 {
                    shapes[cursor].blocked = b"interface method is not dispatchable: it has no receiver".to_vec()
                }
                if shape.type_binder.is_present() {
                    shapes[cursor].blocked = b"interface method is not dispatchable: it takes generic parameters".to_vec()
                }
                let mutable = shape.receiver_mode as u32 == interfaces.Receiver.Mut as u32
                var parameters = List<DataType>()
                var result = DataType.from_scalar(Scalar.Unit)
                var error: DataType? = none
                if let present(target) = table.some_witness_method(index, shape.name),
                    target.index < declarations[target.module_index].functions.len() {
                    let function = read declarations[target.module_index].functions[target.index]
                    for position in 1usize..(if function.parameters.is_empty() { 1usize } else { function.parameters.len() }) {
                        let copied0 = function.parameters[position]
                        parameters.push(copied0)
                    }
                    result = function.result
                    error = function.error
                }
                methods.push(nylon_types.ErasedMethod(shape.name.as_slice().to_vec(), mutable, take parameters, result, List<u8>(), error))
            }
        }
        shapes[cursor].methods = take methods
        shapes[cursor].parents = take parents
        cursor += 1usize
    }
    declarations[0usize].erased_shapes = take shapes
    declarations[0usize].erased_interfaces = take contracts
}

// Whether `word` appears as a whole word in source bytes [begin, end).
fn declaration_has_word(read bytes: [u8], begin: u32, end: u32, read word: [u8]): bool {
    let text = read bytes[begin as usize..end as usize]
    if text.len() < word.len() { return false }
    for start in 0usize..text.len() - word.len() + 1usize {
        if read text[start..start + word.len()] != word { continue }
        let before = start == 0usize || !identifier_byte(text[start - 1usize])
        let after = start + word.len() == text.len() || !identifier_byte(text[start + word.len()])
        if before && after { return true }
    }
    false
}

fn identifier_byte(value: u8): bool {
    (value >= 97u8 && value <= 122u8) || (value >= 65u8 && value <= 90u8) || (value >= 48u8 && value <= 57u8) || value == 95u8
}

// The declared name of a function node (its first Name child).
fn function_name_of(read bytes: [u8], read parsed: nylon_syntax.Parsed, item: SyntaxNode): List<u8>? {
    for position in item.children.begin..item.children.end {
        let part = node(parsed, parsed.children[position as usize])
        if part.kind.is(NodeKind.Name) { return present(bytes[part.span.begin as usize..part.span.end as usize].to_vec()) }
    }
    none
}

fn append_bytes(mut out: List<u8>, read bytes: [u8]) {
    for value in bytes { out.push(value) }
}
