// Port of TypeStore from bootstrap/types/type.h and type.cpp: every type of one compilation is
// interned here and named by a TypeId. The seed's imported-definition machinery (deferred and
// borrowed records for its package cache) is not ported; every record is owned.
import alloc.hash_map.Map
import alloc.vec.List
import super.regions.{ RegionId, RegionStore }
import super.records.{ AggregateKind, BUILTIN_TYPE_COUNT, CallableType, ErasedType, NativeCleanup, NativeVectorShape,
    ParameterMode, ProductLayout, ProductType, SliceType, TypeField, TypeId, TypeParameter, TypeParameterKind, VaListAbi,
    VariantType, ViewType, PointerMetadata, same_regions, same_types }

pub copy enum EntryKind { Product, View, Parameter, Callable, Erased, Opaque, Slice, Pointer }

pub fn entry_ordinal(kind: EntryKind): u8 {
    match kind {
        EntryKind.Product => 0u8, EntryKind.View => 1u8, EntryKind.Parameter => 2u8, EntryKind.Callable => 3u8,
        EntryKind.Erased => 4u8, EntryKind.Opaque => 5u8, EntryKind.Slice => 6u8, EntryKind.Pointer => 7u8
    }
}

pub copy type Entry { pub kind: EntryKind; pub index: usize }

// Interning indices. Entries are indexed lazily by fields that are fixed when an entry is
// created; every candidate is still checked against the full identity predicate, so an index
// only narrows the search.
pub type LookupData {
    pub synced: usize
    pub generic_instances: Map<u32, List<u32>>
    pub region_instances: Map<u32, List<u32>>
    pub aggregates: Map<List<u32>, List<u32>>
    pub views: Map<(u32, u8, u32), u32>
    pub pointers: Map<(u32, u8), u32>
    pub slices: Map<u32, u32>
    pub erased: Map<(u32, u64), List<u32>>
    pub operands: Map<List<u32>, List<u32>>
    pub callables: Map<List<u32>, List<u32>>
    pub constants: Map<(u32, u64, u64), List<u32>>
}

extend LookupData {
    pub static fn new(): LookupData {
        LookupData(0usize, Map<u32, List<u32>>(), Map<u32, List<u32>>(), Map<List<u32>, List<u32>>(),
            Map<(u32, u8, u32), u32>(), Map<(u32, u8), u32>(), Map<u32, u32>(), Map<(u32, u64), List<u32>>(),
            Map<List<u32>, List<u32>>(), Map<List<u32>, List<u32>>(), Map<(u32, u64, u64), List<u32>>())
    }
}

pub type TypeStore {
    pub entries: List<Entry>
    pub products: List<ProductType>
    pub views: List<ViewType>
    pub slices: List<SliceType>
    pub regions: RegionStore
    pub callables: List<CallableType>
    pub parameters: List<TypeParameter>
    pub erased_types: List<ErasedType>
    pub lookup: LookupData
    pub instance_depth: u32
    pub pointer_bits: u32
    pub pointer_alignment: u64
    pub variadic_abi: VaListAbi
    target_kind: u8
    pub coroutine_interiors: Map<u32, List<TypeId>>
    pub regional_substitution_depth: u32
    pub regional_substitutions: Map<List<u32>, u32>
    // The seed throws std::invalid_argument / std::length_error from interning and its callers
    // catch them; here the first such failure is recorded and the operation yields unknown.
    // First failure message; empty when none (owned: native cannot yet lower optional static views).
    pub fault: List<u8>
    pub erased_regions: Map<u32, u32>
    pub region_erasure_revision: u64
    pub region_erasure_type_count: usize
    pub builtin_names: List<List<u8>>
    // Physical (size, alignment) of generated futures, supplied by the backend from their frames
    // (the seed's coroutineLayouts resolver).
    pub coroutine_layouts: Map<u32, (u64, u64)>
    // Native ProductId/EnumId registrations (see native.ny).
    pub native: super.super.native.NativeNominals
}

pub fn type_ids(read values: [TypeId]): List<u32> {
    var result = List<u32>()
    for value in values { { let copied0 = value.index; result.push(copied0) } }
    result
}

pub fn push_index(mut table: Map<List<u32>, List<u32>>, take key: List<u32>, index: u32) {
    let present(existing) = table.get_mut(key) else {
        var indices = List<u32>()
        { let copied0 = index; indices.push(copied0) }
        let _ = table.insert(take key, take indices)
        return
    }
    { let copied0 = index; existing.push(copied0) }
}

pub fn push_scalar_index(mut table: Map<u32, List<u32>>, key: u32, index: u32) {
    let present(existing) = table.get_mut(key) else {
        var indices = List<u32>()
        { let copied0 = index; indices.push(copied0) }
        { let copied0 = key; let _ = table.insert(copied0, take indices) }
        return
    }
    { let copied0 = index; existing.push(copied0) }
}

pub fn push_erased_index(mut table: Map<(u32, u64), List<u32>>, key: (u32, u64), index: u32) {
    let present(existing) = table.get_mut(key) else {
        var indices = List<u32>()
        { let copied0 = index; indices.push(copied0) }
        { let copied0 = key; let _ = table.insert(copied0, take indices) }
        return
    }
    { let copied0 = index; existing.push(copied0) }
}

pub fn push_constant_index(mut table: Map<(u32, u64, u64), List<u32>>, key: (u32, u64, u64), index: u32) {
    let present(existing) = table.get_mut(key) else {
        var indices = List<u32>()
        { let copied0 = index; indices.push(copied0) }
        { let copied0 = key; let _ = table.insert(copied0, take indices) }
        return
    }
    { let copied0 = index; existing.push(copied0) }
}

pub fn product_copy(read record: ProductType): ProductType {
    var fields = List<TypeField>()
    for field in record.fields.as_slice() { fields.push(field.duplicate()) }
    var variants = List<VariantType>()
    for variant in record.variants.as_slice() { variants.push(variant.duplicate()) }
    var discriminants = List<super.records.NumericLiteral>()
    for value in record.layout.discriminants.as_slice() { discriminants.push(value.duplicate()) }
    let layout = ProductLayout(record.layout.kind, record.layout.alignment, record.layout.packing,
        record.layout.union_type, record.layout.tag, super.records.copy_u32s(record.layout.pinned_fields.as_slice()), take discriminants,
        record.layout.unpin, super.records.copy_pairs(record.layout.unpin_conditions.as_slice()), record.layout.conditional_unpin)
    ProductType(record.name.as_slice().to_vec(), take fields, record.copy_requested, record.conditional_copy,
        super.records.copy_usizes(record.copy_conditions.as_slice()), record.has_destructor, record.destructor, record.kind, take variants,
        super.records.copy_ids(record.components.as_slice()), record.callable, super.records.copy_ids(record.generic_parameters.as_slice()),
        record.generic_origin, super.records.copy_ids(record.generic_arguments.as_slice()), record.array_count,
        super.records.copy_ids(record.opaque_bounds.as_slice()), record.package, record.region_origin,
        super.records.copy_lifetimes(record.region_arguments.as_slice()), record.region_pattern, take layout, record.native_cleanup,
        record.vector, record.normalized_fields)
}

pub fn owner_spelling(read nominal_text: [u8]): read [u8] from static {
    let nominal = read nominal_text[..]
    if nominal == b"alloc::boxed::Heap" { return b"heap" }
    if nominal == b"alloc::arc::Shared" { return b"shared" }
    if nominal == b"alloc::rc::LocalShared" { return b"local shared" }
    if nominal == b"alloc::arc::Weak" { return b"weak" }
    if nominal == b"alloc::rc::Weak" { return b"local weak" }
    if nominal == b"alloc::boxed::Pinned" { return b"pinned heap" }
    if nominal == b"alloc::arc::Pinned" { return b"pinned shared" }
    if nominal == b"alloc::rc::Pinned" { return b"pinned local shared" }
    b""
}

pub fn type_name(ty: TypeId): read [u8] from static {
    match ty.index {
        0u32 => b"<unresolved>", 1u32 => b"i32", 2u32 => b"bool", 3u32 => b"Unit", 4u32 => b"Never", 5u32 => b"char",
        6u32 => b"u8", 7u32 => b"i8", 8u32 => b"i16", 9u32 => b"i64", 10u32 => b"i128", 11u32 => b"isize",
        12u32 => b"u16", 13u32 => b"u32", 14u32 => b"u64", 15u32 => b"u128", 16u32 => b"usize", 17u32 => b"f32",
        18u32 => b"f64", _ => b"<invalid>"
    }
}

fn builtin_names(): List<List<u8>> {
    var names = List<List<u8>>()
    for index in 0u32..BUILTIN_TYPE_COUNT { names.push(type_name(TypeId(index)).to_vec()) }
    names
}

fn component_copy(kind: AggregateKind): bool {
    match kind {
        AggregateKind.Optional | AggregateKind.Outcome | AggregateKind.Tuple | AggregateKind.Array | AggregateKind.Range | AggregateKind.Uninit | AggregateKind.ManualDrop | AggregateKind.Pin => true,
        _ => false
    }
}

fn decimal(value: u64): List<u8> {
    if value == 0u64 { return b"0".to_vec() }
    var digits = List<u8>()
    var rest = value
    while rest != 0u64 {
        digits.insert(0usize, b'0' + (rest % 10u64) as u8)
        rest /= 10u64
    }
    digits
}

fn append(mut out: List<u8>, read text: [u8]) { for byte in text { { let copied0 = byte; out.push(copied0) } } }

extend TypeStore {
    pub static fn new(): TypeStore {
        TypeStore.for_target(super.super.target.hosted_target())
    }

    pub static fn for_target(target: super.super.target.Target): TypeStore {
        TypeStore(List<Entry>(), List<ProductType>(), List<ViewType>(), List<SliceType>(), RegionStore.new(),
            List<CallableType>(), List<TypeParameter>(), List<ErasedType>(), LookupData.new(), 0u32, target.pointer_bits, target.pointer_alignment,
            target.variadic_abi, target.ordinal(),
            Map<u32, List<TypeId>>(), 0u32, Map<List<u32>, u32>(), List<u8>(), Map<u32, u32>(), 0u64, 0usize, builtin_names(), Map<u32, (u64, u64)>(), super.super.native.NativeNominals.new())
    }

    pub fn target(): super.super.target.Target {
        super.super.target.target_from_key(self.target_kind)
    }

    pub mut fn fail(message: read [u8] from static): TypeId {
        if self.fault.is_empty() { self.fault = message.to_vec() }
        TypeId.unknown()
    }

    pub mut fn invalidate_all_region_erasure() {
        self.erased_regions.clear()
        self.region_erasure_revision += 1u64
    }

    pub mut fn invalidate_region_erasure(ty: TypeId) {
        if ty.index >= BUILTIN_TYPE_COUNT && ((ty.index - BUILTIN_TYPE_COUNT) as usize) < self.region_erasure_type_count {
            self.invalidate_all_region_erasure()
        }
    }

    pub mut fn take_failure(): List<u8>? {
        if self.fault.is_empty() { return none }
        present(core.mem.replace(mut self.fault, List<u8>()))
    }

    pub fn entry_kind(ty: TypeId): EntryKind { self.entries[(ty.index - BUILTIN_TYPE_COUNT) as usize].kind }
    pub fn entry_index(ty: TypeId): usize { self.entries[(ty.index - BUILTIN_TYPE_COUNT) as usize].index }
    pub fn stored_type_count(): usize { self.entries.len() }
    pub fn type_at(index: usize): TypeId { TypeId(BUILTIN_TYPE_COUNT + index as u32) }

    fn next_id(): TypeId {
        if self.entries.len() >= (4294967295u32 - BUILTIN_TYPE_COUNT) as usize { panic("type identity limit exceeded") }
        TypeId(BUILTIN_TYPE_COUNT + self.entries.len() as u32)
    }

    pub mut fn declare_product(take name: List<u8>, copy_requested: bool, kind: AggregateKind = AggregateKind.Product): TypeId {
        let id = self.next_id()
        self.entries.push(Entry(EntryKind.Product, self.products.len()))
        var record = ProductType.new(take name, copy_requested)
        record.kind = kind
        if (if let AggregateKind.VarArgs = kind { true } else { false }) { record.native_cleanup = NativeCleanup.VaListEnd }
        self.products.push(take record)
        id
    }

    pub mut fn vector_type(take name: List<u8>, element: TypeId, lanes: u32, alignment: u32): TypeId {
        for index in 0usize..self.entries.len() {
            let entry = self.entries[index]
            if (if let EntryKind.Product = entry.kind { true } else { false }) && (if let AggregateKind.NativeVector = self.products[entry.index].kind { true } else { false }) &&
                self.products[entry.index].name.as_slice() == name.as_slice() {
                return TypeId(BUILTIN_TYPE_COUNT + index as u32)
            }
        }
        let result = self.declare_product(take name, true)
        let position = self.entry_index(result)
        self.products[position].kind = AggregateKind.NativeVector
        self.products[position].vector = present(NativeVectorShape(element, lanes, alignment))
        result
    }

    pub mut fn sync_lookup() {
        while self.lookup.synced < self.entries.len() {
            let index = self.lookup.synced as u32
            let entry = self.entries[self.lookup.synced]
            match entry.kind {
                EntryKind.Product => {
                    let origin = self.products[entry.index].generic_origin
                    if !origin.is_unknown() { push_scalar_index(mut self.lookup.generic_instances, origin.index, index) }
                    let regional = self.products[entry.index].region_origin
                    if !regional.is_unknown() { push_scalar_index(mut self.lookup.region_instances, regional.index, index) }
                    let key = type_ids(self.products[entry.index].components.as_slice())
                    push_index(mut self.lookup.aggregates, take key, index)
                },
                EntryKind.View => {
                    let record = read self.views[entry.index]
                    let key = (record.payload.index, record.mode.ordinal(), record.lifetime.index)
                    if !self.lookup.views.contains_key(key) { { let copied0 = key; let copied1 = index; let _ = self.lookup.views.insert(copied0, copied1) } }
                },
                EntryKind.Pointer => {
                    let record = read self.views[entry.index]
                    let key = (record.payload.index, record.mode.ordinal())
                    if !self.lookup.pointers.contains_key(key) { { let copied0 = key; let copied1 = index; let _ = self.lookup.pointers.insert(copied0, copied1) } }
                },
                EntryKind.Slice => {
                    let element = self.slices[entry.index].element.index
                    if !self.lookup.slices.contains_key(element) { { let copied0 = element; let copied1 = index; let _ = self.lookup.slices.insert(copied0, copied1) } }
                },
                EntryKind.Erased => {
                    let key = self.erased_key(entry.index)
                    push_erased_index(mut self.lookup.erased, key, index)
                },
                EntryKind.Parameter => {
                    if (if let TypeParameterKind.Value = self.parameters[entry.index].kind { true } else { false }) {
                        let key = (self.parameters[entry.index].value_type.index, self.parameters[entry.index].numeric.low,
                            self.parameters[entry.index].numeric.high)
                        push_constant_index(mut self.lookup.constants, key, index)
                    } else {
                        let key = type_ids(self.parameters[entry.index].operands.as_slice())
                        push_index(mut self.lookup.operands, take key, index)
                    }
                },
                EntryKind.Callable => {
                    let key = self.callable_key(entry.index)
                    push_index(mut self.lookup.callables, take key, index)
                },
                _ => {}
            }
            self.lookup.synced += 1usize
        }
    }

    pub mut fn define_product(ty: TypeId, take fields_input: List<TypeField>) {
        var fields = take fields_input
        self.invalidate_region_erasure(ty)
        let position = self.entry_index(ty)
        self.products[position].fields = take fields
    }

    pub mut fn set_product_package(ty: TypeId, package: u32) {
        if !self.is_product(ty) { panic("package ownership requires a product type") }
        self.invalidate_region_erasure(ty)
        self.sync_lookup()
        var visited = List<u32>()
        var pending = List<TypeId>()
        { let copied0 = ty; pending.push(copied0) }
        while let present(current) = pending.pop() {
            var seen = false
            for index in visited.as_slice() { if index == current.index { seen = true } }
            if seen { continue }
            { let copied0 = current.index; visited.push(copied0) }
            let position = self.entry_index(current)
            self.products[position].package = package
            for table in 0u8..2u8 {
                let found = if table == 0u8 { self.lookup.generic_instances.get(current.index) }
                    else { self.lookup.region_instances.get(current.index) }
                if let present(matches) = found {
                    for index in matches.as_slice() {
                        let record = read self.products[self.entries[index as usize].index]
                        if record.generic_origin.same(current) || record.region_origin.same(current) {
                            pending.push(TypeId(BUILTIN_TYPE_COUNT + index))
                        }
                    }
                }
            }
        }
    }

    pub mut fn set_product_layout(ty: TypeId, take layout_input: ProductLayout) {
        var layout = take layout_input
        self.invalidate_region_erasure(ty)
        let position = self.entry_index(ty)
        self.products[position].layout = take layout
    }

    pub mut fn define_enumeration(ty: TypeId, take variants_input: List<VariantType>, take fields: List<TypeField>) {
        var variants = take variants_input
        self.define_product(ty, take fields)
        let position = self.entry_index(ty)
        self.products[position].kind = AggregateKind.Enumeration
        self.products[position].variants = take variants
    }

    pub fn is_sum(ty: TypeId): bool {
        if !self.is_product(ty) { return false }
        match self.product(ty).kind {
            AggregateKind.Enumeration | AggregateKind.Ordering | AggregateKind.Optional | AggregateKind.Outcome => true,
            _ => false
        }
    }

    pub fn uninhabited(ty: TypeId): bool {
        if !self.is_product(ty) { return ty.same(TypeId.never()) }
        // Proofs: each type is uninhabited once all of its clauses are satisfied; a clause is
        // satisfied once any type it depends on is proven.
        var proof_types = List<TypeId>()
        var remaining = List<usize>()
        var dependents = List<List<usize>>()
        var clause_owner = List<usize>()
        var clause_satisfied = List<bool>()
        var indices = Map<u32, usize>()
        { let copied0 = ty.index; let _ = indices.insert(copied0, 0usize) }
        { let copied0 = ty; proof_types.push(copied0) }
        remaining.push(0usize)
        dependents.push(List<usize>())
        var owner = 0usize
        while owner < proof_types.len() {
            let current = proof_types[owner]
            owner += 1usize
            let me = owner - 1usize
            if current.same(TypeId.never()) { continue }
            if !self.is_product(current) {
                { let copied0 = me; clause_owner.push(copied0) }
                clause_satisfied.push(false)
                remaining[me] += 1usize
                continue
            }
            // Each clause lists the children whose proof satisfies it.
            var clauses = List<List<TypeId>>()
            let record = read self.product(current)
            if (if let AggregateKind.Uninit = record.kind { true } else { false }) {
                clauses.push(List<TypeId>())
            } else if record.layout.union_type {
                for field in record.fields.as_slice() {
                    var children = List<TypeId>()
                    { let copied0 = field.ty; children.push(copied0) }
                    clauses.push(take children)
                }
            } else if self.is_sum(current) {
                var trivially_inhabited = false
                for variant in record.variants.as_slice() {
                    var all_plain = true
                    for field in variant.fields.as_slice() {
                        let child = record.fields[field as usize].ty
                        if child.same(TypeId.never()) || self.is_product(child) { all_plain = false }
                    }
                    if all_plain { trivially_inhabited = true }
                }
                if trivially_inhabited {
                    clauses.push(List<TypeId>())
                } else {
                    for variant in record.variants.as_slice() {
                        var children = List<TypeId>()
                        for field in variant.fields.as_slice() { { let copied0 = record.fields[field as usize].ty; children.push(copied0) } }
                        clauses.push(take children)
                    }
                }
            } else if (if let AggregateKind.Array = record.kind { true } else { false }) && !record.components.is_empty() {
                var children = List<TypeId>()
                if let present(length) = self.array_length(current), length != 0u64 { { let copied0 = record.components[0usize]; children.push(copied0) } }
                clauses.push(take children)
            } else {
                var children = List<TypeId>()
                for field in record.fields.as_slice() { { let copied0 = field.ty; children.push(copied0) } }
                clauses.push(take children)
            }
            for children in clauses.as_slice() {
                let requirement = clause_owner.len()
                { let copied0 = me; clause_owner.push(copied0) }
                clause_satisfied.push(false)
                remaining[me] += 1usize
                for child in children.as_slice() {
                    let child_index = if let present(found) = indices.get(child.index) { *found } else {
                        let fresh = proof_types.len()
                        { let copied0 = child.index; let copied1 = fresh; let _ = indices.insert(copied0, copied1) }
                        { let copied0 = child; proof_types.push(copied0) }
                        remaining.push(0usize)
                        dependents.push(List<usize>())
                        fresh
                    }
                    { let copied0 = requirement; dependents[child_index].push(copied0) }
                }
            }
        }
        var proven = List<usize>()
        for index in 0usize..proof_types.len() { if remaining[index] == 0usize { { let copied0 = index; proven.push(copied0) } } }
        while let present(current) = proven.pop() {
            if current == 0usize { return true }
            for requirement in super.records.copy_usizes(dependents[current].as_slice()).as_slice() {
                if !clause_satisfied[requirement] {
                    clause_satisfied[requirement] = true
                    let clause_of = clause_owner[requirement]
                    remaining[clause_of] -= 1usize
                    if remaining[clause_of] == 0usize { { let copied0 = clause_of; proven.push(copied0) } }
                }
            }
        }
        false
    }

    pub mut fn va_list_fields(): List<TypeField> {
        let pointer = self.pointer_type(TypeId.unit(), ParameterMode.Mut)
        var fields = List<TypeField>()
        match self.variadic_abi {
            VaListAbi.Pointer => fields.push(TypeField.named(b"<stack>", pointer)),
            VaListAbi.Aapcs64 => {
                fields.push(TypeField.named(b"<stack>", pointer))
                fields.push(TypeField.named(b"<gr.top>", pointer))
                fields.push(TypeField.named(b"<vr.top>", pointer))
                fields.push(TypeField.named(b"<gr.offset>", TypeId.i32()))
                fields.push(TypeField.named(b"<vr.offset>", TypeId.i32()))
            },
            VaListAbi.SysV64 => {
                fields.push(TypeField.named(b"<gp.offset>", TypeId.u32()))
                fields.push(TypeField.named(b"<fp.offset>", TypeId.u32()))
                fields.push(TypeField.named(b"<overflow>", pointer))
                fields.push(TypeField.named(b"<save>", pointer))
            }
        }
        fields
    }

    pub mut fn structural(kind: AggregateKind, take components_input: List<TypeId>, count: u32 = 0u32): TypeId {
        var components = take components_input
        if (if let AggregateKind.Array = kind { true } else { false }) && !components.is_empty() &&
            self.compact_array_shape(components[0usize], count as u64) {
            let length = self.constant(TypeId.i32(), count as i64)
            return self.array_type(components[0usize], length)
        }
        self.sync_lookup()
        let key = type_ids(components.as_slice())
        if let present(candidates) = self.lookup.aggregates.get(key) {
            for index in candidates.as_slice() {
                let entry = self.entries[index as usize]
                if (if let EntryKind.Product = entry.kind { false } else { true }) { continue }
                let record = read self.products[entry.index]
                if super.records.same_aggregate(record.kind, kind) && same_types(record.components.as_slice(), components.as_slice()) &&
                    record.region_origin.is_unknown() &&
                    ((if let AggregateKind.Array = kind { false } else { true }) || (record.array_count.is_unknown() && record.fields.len() == count as usize)) {
                    return TypeId(BUILTIN_TYPE_COUNT + index)
                }
            }
        }
        var fields = List<TypeField>()
        var variants = List<VariantType>()
        var display = List<u8>()
        var copyable = true
        for component in components.as_slice() { copyable = copyable && self.is_copy(component) }
        match kind {
            AggregateKind.VarArgs => {
                append(mut display, b"core::ffi::VarArgs")
                fields = self.va_list_fields()
                copyable = false
            },
            AggregateKind.Ordering => {
                append(mut display, b"core::sync::atomic::Ordering")
                fields.push(TypeField.named(b"<tag>", TypeId.i32()))
                variants.push(VariantType.named(b"Relaxed", List<u32>().as_slice()))
                variants.push(VariantType.named(b"Release", List<u32>().as_slice()))
                variants.push(VariantType.named(b"Acquire", List<u32>().as_slice()))
                variants.push(VariantType.named(b"AcqRel", List<u32>().as_slice()))
                variants.push(VariantType.named(b"SeqCst", List<u32>().as_slice()))
            },
            AggregateKind.PhantomPinned => append(mut display, b"core::marker::PhantomPinned"),
            AggregateKind.Coroutine => {
                append(mut display, b"core::future::CoroutineState<")
                append(mut display, self.name(components[0usize]).as_slice())
                append(mut display, b", ")
                append(mut display, self.name(components[1usize]).as_slice())
                append(mut display, b">")
                copyable = false
            },
            AggregateKind.BorrowError => append(mut display, b"core::cell::BorrowError"),
            AggregateKind.BorrowMutError => append(mut display, b"core::cell::BorrowMutError"),
            AggregateKind.Ref | AggregateKind.RefMut => {
                let immutable = (if let AggregateKind.Ref = kind { true } else { false })
                if immutable { append(mut display, b"core::cell::Ref<") } else { append(mut display, b"core::cell::RefMut<") }
                let authority_payload = self.view(components[0usize]).payload
                let authority_region = self.view(components[0usize]).lifetime
                let payload = self.product(authority_payload).components[0usize]
                append(mut display, self.name(payload).as_slice())
                append(mut display, b">")
                let borrows = self.view_type(TypeId.isize(), ParameterMode.Read, authority_region)
                let value = self.pointer_type(payload, if immutable { ParameterMode.Read } else { ParameterMode.Mut })
                fields.push(TypeField.named(b"<borrows>", borrows))
                fields.push(TypeField.named(b"<value>", value))
                copyable = false
            },
            AggregateKind.Uninit | AggregateKind.ManualDrop | AggregateKind.UnsafeCell | AggregateKind.Cell | AggregateKind.RefCell | AggregateKind.Pin | AggregateKind.Atomic => {
                let spelling = match kind {
                    AggregateKind.Uninit => b"core::mem::MaybeUninit".as_slice(),
                    AggregateKind.ManualDrop => b"core::mem::ManuallyDrop".as_slice(),
                    AggregateKind.UnsafeCell => b"core::cell::UnsafeCell".as_slice(),
                    AggregateKind.Cell => b"core::cell::Cell".as_slice(),
                    AggregateKind.RefCell => b"core::cell::RefCell".as_slice(),
                    AggregateKind.Pin => b"pinned".as_slice(),
                    _ => b"core::sync::atomic::Atomic".as_slice()
                }
                append(mut display, spelling)
                append(mut display, b"<")
                append(mut display, self.name(components[0usize]).as_slice())
                append(mut display, b">")
                if (if let AggregateKind.RefCell = kind { true } else { false }) { fields.push(TypeField.named(b"<borrows>", TypeId.isize())) }
                fields.push(TypeField.named(b"<storage>", components[0usize]))
                match kind {
                    AggregateKind.UnsafeCell | AggregateKind.Atomic | AggregateKind.Cell | AggregateKind.RefCell => { copyable = false },
                    _ => {}
                }
            },
            AggregateKind.Optional => {
                append(mut display, b"(")
                append(mut display, self.name(components[0usize]).as_slice())
                append(mut display, b")?")
                fields.push(TypeField.named(b"<tag>", TypeId.i32()))
                fields.push(TypeField.named(b"value", components[0usize]))
                variants.push(VariantType.named(b"none", List<u32>().as_slice()))
                variants.push(VariantType.named(b"present", alloc.vec.from_array([1u32]).as_slice()))
            },
            AggregateKind.Outcome => {
                append(mut display, b"Outcome<")
                append(mut display, self.name(components[0usize]).as_slice())
                append(mut display, b", ")
                append(mut display, self.name(components[1usize]).as_slice())
                append(mut display, b">")
                fields.push(TypeField.named(b"<tag>", TypeId.i32()))
                fields.push(TypeField.named(b"value", components[0usize]))
                fields.push(TypeField.named(b"error", components[1usize]))
                variants.push(VariantType.named(b"success", alloc.vec.from_array([1u32]).as_slice()))
                variants.push(VariantType.named(b"failure", alloc.vec.from_array([2u32]).as_slice()))
            },
            _ => {
                let array = (if let AggregateKind.Array = kind { true } else { false })
                if (if let AggregateKind.Tuple = kind { true } else { false }) { append(mut display, b"(") } else { append(mut display, b"[") }
                let size = if array { count as usize } else { components.len() }
                for index in 0usize..size {
                    let component = components[if array { 0usize } else { index }]
                    fields.push(TypeField(decimal(index as u64), component))
                    if !array {
                        if index != 0usize { append(mut display, b", ") }
                        append(mut display, self.name(component).as_slice())
                    }
                }
                if array {
                    append(mut display, self.name(components[0usize]).as_slice())
                    append(mut display, b"; ")
                    append(mut display, decimal(count as u64).as_slice())
                }
                if (if let AggregateKind.Tuple = kind { true } else { false }) { append(mut display, b")") } else { append(mut display, b"]") }
            }
        }
        let result = self.declare_product(take display, component_copy(kind) || copyable)
        self.define_product(result, take fields)
        let position = self.entry_index(result)
        self.products[position].kind = kind
        self.products[position].variants = take variants
        self.products[position].components = take components
        if (if let AggregateKind.Ref = kind { true } else { false }) { self.products[position].native_cleanup = NativeCleanup.RefRelease }
        if (if let AggregateKind.RefMut = kind { true } else { false }) { self.products[position].native_cleanup = NativeCleanup.RefMutRelease }
        result
    }

    pub fn contains(ty: TypeId): bool { !ty.is_unknown() && (ty.index as usize) < BUILTIN_TYPE_COUNT as usize + self.entries.len() }
    fn entry_is(ty: TypeId, kind: EntryKind): bool {
        ty.index >= BUILTIN_TYPE_COUNT && self.contains(ty) && entry_ordinal(self.entry_kind(ty)) == entry_ordinal(kind)
    }
    pub fn is_product(ty: TypeId): bool { self.entry_is(ty, EntryKind.Product) }
    pub fn is_view(ty: TypeId): bool { self.entry_is(ty, EntryKind.View) }
    pub fn is_pointer(ty: TypeId): bool { self.entry_is(ty, EntryKind.Pointer) }
    pub fn is_slice(ty: TypeId): bool { self.entry_is(ty, EntryKind.Slice) }
    pub fn is_erased(ty: TypeId): bool { self.entry_is(ty, EntryKind.Erased) }
    pub fn is_callable_entry(ty: TypeId): bool { self.entry_is(ty, EntryKind.Callable) }
    pub fn is_parameter_entry(ty: TypeId): bool { self.entry_is(ty, EntryKind.Parameter) }

    pub fn is_optional(ty: TypeId): bool {
        if !self.is_product(ty) { return false }
        if let AggregateKind.Optional = self.product(ty).kind { true } else { false }
    }

    pub fn optional_payload(ty: TypeId): TypeId? {
        if !self.is_optional(ty) { return none }
        let comps = read self.product(ty).components
        if comps.is_empty() { none } else { present(comps[0usize]) }
    }

    pub fn is_outcome(ty: TypeId): bool {
        if !self.is_product(ty) { return false }
        if let AggregateKind.Outcome = self.product(ty).kind { true } else { false }
    }

    pub fn outcome_parts(ty: TypeId): (TypeId, TypeId)? {
        if !self.is_outcome(ty) { return none }
        let comps = read self.product(ty).components
        if comps.len() < 2usize { none } else { present((comps[0usize], comps[1usize])) }
    }

    pub fn is_array(ty: TypeId): bool {
        if !self.is_product(ty) { return false }
        if let AggregateKind.Array = self.product(ty).kind { true } else { false }
    }

    pub fn array_parts(ty: TypeId): (TypeId, u64)? {
        if !self.is_array(ty) { return none }
        let rec = self.product(ty)
        if rec.components.is_empty() { return none }
        let present(count) = self.array_length(ty) else { return none }
        present((rec.components[0usize], count))
    }

    pub fn is_tuple(ty: TypeId): bool {
        if !self.is_product(ty) { return false }
        if let AggregateKind.Tuple = self.product(ty).kind { true } else { false }
    }

    pub fn slice_element(ty: TypeId): TypeId? {
        if !self.is_slice(ty) { return none }
        present(self.slice(ty).element)
    }

    pub fn pointee_of(ty: TypeId): (TypeId, ParameterMode)? {
        if !self.is_view(ty) && !self.is_pointer(ty) { return none }
        let v = self.view(ty)
        present((v.payload, v.mode))
    }

    pub mut fn pointer_type(payload: TypeId, mode: ParameterMode): TypeId {
        self.sync_lookup()
        if let present(existing) = self.lookup.pointers.get((payload.index, mode.ordinal())) {
            return TypeId(BUILTIN_TYPE_COUNT + *existing)
        }
        let result = self.next_id()
        self.entries.push(Entry(EntryKind.Pointer, self.views.len()))
        var name = List<u8>()
        if let ParameterMode.Read = mode { append(mut name, b"ptr<read ") } else { append(mut name, b"ptr<mut ") }
        append(mut name, self.name(payload).as_slice())
        append(mut name, b">")
        self.views.push(ViewType(payload, mode, take name, RegionId.unspecified()))
        result
    }

    pub fn pointer(ty: TypeId): read ViewType from self { self.view(ty) }

    pub mut fn view_type(payload: TypeId, mode: ParameterMode, lifetime: RegionId = RegionId.unspecified()): TypeId {
        self.sync_lookup()
        if let present(existing) = self.lookup.views.get((payload.index, mode.ordinal(), lifetime.index)) {
            return TypeId(BUILTIN_TYPE_COUNT + *existing)
        }
        let result = self.next_id()
        self.entries.push(Entry(EntryKind.View, self.views.len()))
        var name = List<u8>()
        if let ParameterMode.Read = mode { append(mut name, b"read ") } else { append(mut name, b"mut ") }
        append(mut name, self.name(payload).as_slice())
        self.views.push(ViewType(payload, mode, take name, lifetime))
        result
    }

    pub fn view(ty: TypeId): read ViewType from self { read self.views[self.entry_index(ty)] }

    pub mut fn slice_type(element: TypeId): TypeId {
        self.sync_lookup()
        if let present(existing) = self.lookup.slices.get(element.index) { return TypeId(BUILTIN_TYPE_COUNT + *existing) }
        let result = self.next_id()
        self.entries.push(Entry(EntryKind.Slice, self.slices.len()))
        var name = List<u8>()
        append(mut name, b"[")
        append(mut name, self.name(element).as_slice())
        append(mut name, b"]")
        self.slices.push(SliceType(element, take name, PointerMetadata.ElementCount))
        result
    }

    pub fn find_slice_type(element: TypeId): TypeId? {
        if let present(existing) = self.lookup.slices.get(element.index) { return present(TypeId(BUILTIN_TYPE_COUNT + *existing)) }
        for index in self.lookup.synced..self.entries.len() {
            let ty = self.type_at(index)
            if self.is_slice(ty) && self.slice(ty).element.same(element) { return present(ty) }
        }
        none
    }

    pub fn slice(ty: TypeId): read SliceType from self { read self.slices[self.entry_index(ty)] }

    pub mut fn regional_product(origin: TypeId, take fields_input: List<TypeField>, take arguments: List<RegionId>,
        normalized: bool = false): TypeId {
        var fields = take fields_input
        var record = product_copy(self.product(origin))
        let normalized_fields = normalized || record.normalized_fields
        if (if let AggregateKind.Cell = record.kind { true } else { false }) || (if let AggregateKind.RefCell = record.kind { true } else { false }) {
            var components = List<TypeId>()
            { let copied0 = fields[super.records.cell_payload_field(record.kind) as usize].ty; components.push(copied0) }
            return self.structural(record.kind, take components)
        }
        if (if let AggregateKind.Ref = record.kind { true } else { false }) || (if let AggregateKind.RefMut = record.kind { true } else { false }) {
            let authority_mode = self.view(record.components[0usize]).mode
            let lifetime = self.view(fields[0usize].ty).lifetime
            let payload = self.pointer(fields[1usize].ty).payload
            var cell_components = List<TypeId>()
            { let copied0 = payload; cell_components.push(copied0) }
            let cell = self.structural(AggregateKind.RefCell, take cell_components)
            var components = List<TypeId>()
            components.push(self.view_type(cell, authority_mode, lifetime))
            return self.structural(record.kind, take components)
        }
        if (if let AggregateKind.Tuple = record.kind { true } else { false }) {
            record.components.clear()
            for field in fields.as_slice() { { let copied0 = field.ty; record.components.push(copied0) } }
        }
        var base = origin
        while !self.product(base).region_origin.is_unknown() { base = self.product(base).region_origin }
        self.sync_lookup()
        if let present(candidates) = self.lookup.region_instances.get(base.index) {
            for index in candidates.as_slice() {
                let entry = self.entries[index as usize]
                if (if let EntryKind.Product = entry.kind { false } else { true }) { continue }
                let candidate = read self.products[entry.index]
                if !candidate.region_origin.same(base) || candidate.normalized_fields != normalized_fields ||
                    !same_regions(candidate.region_arguments.as_slice(), arguments.as_slice()) ||
                    !same_types(candidate.generic_arguments.as_slice(), record.generic_arguments.as_slice()) ||
                    candidate.fields.len() != fields.len() { continue }
                var equal = true
                for position in 0usize..fields.len() {
                    if candidate.fields[position].name.as_slice() != fields[position].name.as_slice() ||
                        !candidate.fields[position].ty.same(fields[position].ty) { equal = false }
                }
                if equal { return TypeId(BUILTIN_TYPE_COUNT + index) }
            }
        }
        record.fields = take fields
        record.region_origin = base
        record.region_arguments = take arguments
        record.normalized_fields = normalized_fields
        let result = self.declare_product(record.name.as_slice().to_vec(), record.copy_requested)
        let position = self.entry_index(result)
        self.products[position] = take record
        result
    }

    pub mut fn regional_shell(origin: TypeId, take regions: List<RegionId>, take arguments: List<TypeId>,
        pattern: TypeId = TypeId.unknown()): TypeId {
        var record = product_copy(self.product(origin))
        var base = origin
        while !self.product(base).region_origin.is_unknown() { base = self.product(base).region_origin }
        record.fields.clear()
        record.region_origin = base
        record.region_arguments = take regions
        record.generic_arguments = take arguments
        if !pattern.is_unknown() { record.region_pattern = pattern }
        let result = self.declare_product(record.name.as_slice().to_vec(), record.copy_requested)
        let position = self.entry_index(result)
        self.products[position] = take record
        result
    }

    pub mut fn set_region_pattern(ty: TypeId, pattern: TypeId) {
        self.invalidate_region_erasure(ty)
        let position = self.entry_index(ty)
        self.products[position].region_pattern = pattern
    }

    pub mut fn set_destructor(ty: TypeId, function: i64) {
        self.invalidate_region_erasure(ty)
        let position = self.entry_index(ty)
        self.products[position].has_destructor = true
        self.products[position].destructor = function
    }

    pub mut fn set_conditional_copy(ty: TypeId, take parameters: List<usize>) {
        self.invalidate_region_erasure(ty)
        let position = self.entry_index(ty)
        self.products[position].conditional_copy = true
        self.products[position].copy_conditions = take parameters
    }

    pub fn needs_drop(ty: TypeId): bool {
        var visited = List<u32>()
        self.needs_drop_visit(ty, mut visited)
    }

    fn needs_drop_visit(current: TypeId, mut visited: List<u32>): bool {
        if self.is_erased(current) { return true }
        if self.is_parameter(current) { return !self.parameter(current).copy_requested }
        if !self.is_product(current) && !self.is_slice(current) { return false }
        for seen in visited.as_slice() { if seen == current.index { return false } }
        { let copied0 = current.index; visited.push(copied0) }
        if self.is_slice(current) { return self.needs_drop_visit(self.slice(current).element, mut visited) }
        let kind = self.product(current).kind
        match kind {
            AggregateKind.Uninit | AggregateKind.ManualDrop | AggregateKind.Atomic => { return false },
            AggregateKind.VarArgs | AggregateKind.Coroutine => { return true },
            _ => {}
        }
        if (if let AggregateKind.Array = kind { true } else { false }) && !self.product(current).array_count.is_unknown() &&
            !self.product(current).components.is_empty() &&
            self.needs_drop_visit(self.product(current).components[0usize], mut visited) { return true }
        if self.product(current).has_destructor || (if let NativeCleanup.None = self.product(current).native_cleanup { false } else { true }) { return true }
        var children = List<TypeId>()
        for field in self.product(current).fields.as_slice() { { let copied0 = field.ty; children.push(copied0) } }
        for child in children.as_slice() { if self.needs_drop_visit(child, mut visited) { return true } }
        false
    }

    pub fn contains_views(ty: TypeId, include_erased_payloads: bool = false): bool {
        var active = List<u32>()
        self.contains_views_visit(ty, include_erased_payloads, mut active)
    }

    fn contains_views_visit(nested: TypeId, include_erased_payloads: bool, mut active: List<u32>): bool {
        if self.is_view(nested) { return true }
        for seen in active.as_slice() { if seen == nested.index { return false } }
        { let copied0 = nested.index; active.push(copied0) }
        var result = false
        var children = List<TypeId>()
        if self.is_slice(nested) {
            children.push(self.slice(nested).element)
        } else if self.is_erased(nested) {
            let descriptor = read self.erased(nested)
            result = include_erased_payloads || !descriptor.region_arguments.is_empty() || !descriptor.region_parameters.is_empty()
            for argument in descriptor.arguments.as_slice() { { let copied0 = argument; children.push(copied0) } }
            for binding in descriptor.associated.as_slice() { { let copied0 = binding.argument; children.push(copied0) } }
        } else if self.is_product(nested) {
            let record = read self.product(nested)
            if (if let AggregateKind.VarArgs = record.kind { true } else { false }) &&
                (record.name.as_slice() == b"core::ffi::VaList" || !record.region_arguments.is_empty()) { result = true }
            if (if let AggregateKind.Array = record.kind { true } else { false }) && !record.array_count.is_unknown() && !record.components.is_empty() {
                { let copied0 = record.components[0usize]; children.push(copied0) }
            } else if (if let AggregateKind.Coroutine = record.kind { true } else { false }) && record.components.len() > 1usize {
                { let copied0 = record.components[1usize]; children.push(copied0) }
            }
            for field in record.fields.as_slice() { { let copied0 = field.ty; children.push(copied0) } }
            for argument in record.generic_arguments.as_slice() { { let copied0 = argument; children.push(copied0) } }
        }
        for child in children.as_slice() {
            if self.contains_views_visit(child, include_erased_payloads, mut active) { result = true }
        }
        let _ = active.pop()
        result
    }

    pub fn product(ty: TypeId): read ProductType from self { read self.products[self.entry_index(ty)] }

    pub fn find_product(read name: [u8]): TypeId? {
        for index in 0usize..self.entries.len() {
            let entry = self.entries[index]
            if (if let EntryKind.Product = entry.kind { true } else { false }) && self.products[entry.index].name.as_slice() == name {
                return present(TypeId(BUILTIN_TYPE_COUNT + index as u32))
            }
        }
        none
    }

    pub fn name(ty: TypeId): read List<u8> from self {
        if ty.builtin() || !self.contains(ty) {
            if ty.index < BUILTIN_TYPE_COUNT { return read self.builtin_names[ty.index as usize] }
            return read self.builtin_names[0usize]
        }
        let position = self.entry_index(ty)
        match self.entry_kind(ty) {
            EntryKind.Erased => read self.erased_types[position].name,
            EntryKind.Product => read self.products[position].name,
            EntryKind.Opaque => read self.products[position].name,
            EntryKind.View => read self.views[position].name,
            EntryKind.Pointer => read self.views[position].name,
            EntryKind.Slice => read self.slices[position].name,
            EntryKind.Callable => read self.callables[position].name,
            EntryKind.Parameter => read self.parameters[position].name
        }
    }
}
