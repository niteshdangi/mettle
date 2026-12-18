// Bridge between the native nominal ids (ProductId, EnumId, Scalar) and TypeStore ids, and the
// store forms of borrowed places (views) and thin pointers. Places are `read T`/`mut T` views and
// thin pointers are `ptr<read T>`/`ptr<mut T>` store pointers, as in the seed's TypeStore.
import alloc.hash_map.Map
import alloc.vec.List
import super.{ CallableSignature, CopyPayload, DataType, EffectPayload, EnumId, FieldType, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, ScalarArray, SliceBacking, SliceElement, ThinPointer, TypeIdentity }
pub import super.{ id_scalar, scalar_id }
import super.store.records.{ AggregateKind, BUILTIN_TYPE_COUNT, CallableParameter, CallableType, ParameterMode, TypeField, TypeId }
import super.store.regions.{ RegionId, RegionScope }
import super.store.store.{ Entry, EntryKind, TypeStore, entry_ordinal }

pub fn access_mode(access: PointerAccess): ParameterMode {
    match access { PointerAccess.Read => ParameterMode.Read, PointerAccess.Mut => ParameterMode.Mut }
}

pub fn mode_access(mode: ParameterMode): PointerAccess? {
    match mode {
        ParameterMode.Read => present(PointerAccess.Read),
        ParameterMode.Mut => present(PointerAccess.Mut),
        _ => none
    }
}

// Native nominal registrations: which store product or sum stands for a native ProductId or EnumId.
pub type NativeNominals {
    pub products: Map<(usize, usize), TypeId>
    pub enumerations: Map<(usize, usize), TypeId>
    pub product_of: Map<u32, ProductId>
    pub enumeration_of: Map<u32, EnumId>
    pub ordering: TypeId
    pub va_list: TypeId
    pub unresolved_none: TypeId
    pub atomic_reads: Map<usize, TypeId>
    pub read_atomic_of: Map<u32, Scalar>
    pub byte_slice_read: TypeId
    pub byte_slice_mut: TypeId
    pub callables: Map<usize, TypeId>
    pub callable_of: Map<u32, usize>
    pub erasures: Map<usize, TypeId>
    pub erased_of: Map<u32, usize>
    pub read_byte_products: Map<(usize, usize), TypeId>
    pub read_byte_product_of: Map<u32, ProductId>
    pub optional_cells: Map<(usize, usize, u8), TypeId>
    pub optional_cell_of: Map<u32, (ProductId, PointerAccess)>
    pub raw_byte_none: TypeId
    pub raw_byte_products: Map<(usize, usize), TypeId>
    pub raw_byte_product_of: Map<u32, ProductId>
    pub text_anon: TypeId
    pub outcomes: Map<((usize, usize, usize), (usize, usize, usize)), TypeId>
    pub outcome_of: Map<u32, OutcomeType>
    pub param_regions: Map<usize, RegionId>
    pub region_params: Map<u32, usize>
    pub temp_regions: Map<u32, RegionId>
    pub region_temps: Map<u32, u32>
    pub text_types: Map<u32, TypeId>
    pub text_backing_of: Map<u32, SliceBacking>
    pub mut_bytes_types: Map<u32, TypeId>
    pub mut_bytes_of: Map<u32, SliceBacking>
    pub tracked_slices: Map<((usize, usize, usize), u32), TypeId>
    pub tracked_slice_of: Map<u32, (SliceElement, SliceBacking)>
    pub region_products: Map<(usize, usize, u32), TypeId>
    pub region_product_of: Map<u32, (ProductId, SliceBacking)>
    pub exclusive_byte_descriptors: Map<(usize, usize, u32), TypeId>
    pub exclusive_byte_descriptor_of: Map<u32, (ProductId, SliceBacking)>
    pub field_byte_tail: TypeId
    pub field_mutable_region_bytes: TypeId
    pub field_region_products: Map<(usize, usize, usize, u8), TypeId>
    pub field_region_product_of: Map<u32, (ProductId, usize, PointerAccess)>
    pub field_erased_mut_writes: Map<(usize, usize, usize), TypeId>
    pub field_erased_mut_write_of: Map<u32, (ProductId, usize)>
    pub field_erased_pointers: Map<(u8, usize), TypeId>
    pub field_erased_pointer_of: Map<u32, (PointerAccess, usize)>
    pub generic_params: Map<usize, TypeId>
    pub generic_param_of: Map<u32, usize>
    pub read_generic_params: Map<usize, TypeId>
    pub mut_generic_params: Map<usize, TypeId>
    pub optional_generic_params: Map<usize, TypeId>
    pub pointer_generic_params: Map<(u8, usize), TypeId>
    pub read_slice_generic_params: Map<(usize, usize), TypeId>
    pub generic_params_interned: bool
    pub pending_products: List<ProductId>
    pub pending_region_products: List<ProductId>
    pub pending_enumerations: List<EnumId>
    pub known_products: List<ProductId>
    pub known_region_products: List<ProductId>
    pub known_enumerations: List<EnumId>
    pub demand_param_regions: Map<usize, bool>
    pub synced_param_regions: Map<usize, bool>
    pub in_primitive_init: bool
    pub declared_product_counts: List<usize>
    pub declared_enum_counts: List<usize>
    pub views_synced: usize
    pub erasures_synced: usize
}

extend NativeNominals {
    pub static fn new(): NativeNominals {
        NativeNominals(Map<(usize, usize), TypeId>(), Map<(usize, usize), TypeId>(), Map<u32, ProductId>(), Map<u32, EnumId>(),
            TypeId.unknown(), TypeId.unknown(), TypeId.unknown(), Map<usize, TypeId>(), Map<u32, Scalar>(), TypeId.unknown(), TypeId.unknown(),
            Map<usize, TypeId>(), Map<u32, usize>(), Map<usize, TypeId>(), Map<u32, usize>(),
            Map<(usize, usize), TypeId>(), Map<u32, ProductId>(),
            Map<(usize, usize, u8), TypeId>(), Map<u32, (ProductId, PointerAccess)>(),
            TypeId.unknown(), Map<(usize, usize), TypeId>(), Map<u32, ProductId>(),
            TypeId.unknown(), Map<((usize, usize, usize), (usize, usize, usize)), TypeId>(), Map<u32, OutcomeType>(),
            Map<usize, RegionId>(), Map<u32, usize>(), Map<u32, RegionId>(), Map<u32, u32>(),
            Map<u32, TypeId>(), Map<u32, SliceBacking>(),
            Map<u32, TypeId>(), Map<u32, SliceBacking>(),
            Map<((usize, usize, usize), u32), TypeId>(), Map<u32, (SliceElement, SliceBacking)>(),
            Map<(usize, usize, u32), TypeId>(), Map<u32, (ProductId, SliceBacking)>(),
            Map<(usize, usize, u32), TypeId>(), Map<u32, (ProductId, SliceBacking)>(),
            TypeId.unknown(), TypeId.unknown(),
            Map<(usize, usize, usize, u8), TypeId>(), Map<u32, (ProductId, usize, PointerAccess)>(),
            Map<(usize, usize, usize), TypeId>(), Map<u32, (ProductId, usize)>(),
            Map<(u8, usize), TypeId>(), Map<u32, (PointerAccess, usize)>(),
            Map<usize, TypeId>(), Map<u32, usize>(),
            Map<usize, TypeId>(), Map<usize, TypeId>(), Map<usize, TypeId>(),
            Map<(u8, usize), TypeId>(), Map<(usize, usize), TypeId>(), false,
            List<ProductId>(), List<ProductId>(), List<EnumId>(),
            List<ProductId>(), List<ProductId>(), List<EnumId>(),
            Map<usize, bool>(), Map<usize, bool>(), false,
            List<usize>(), List<usize>(),
            0usize, 0usize)
    }
}

extend TypeStore {
    pub mut fn register_native_product(id: ProductId, ty: TypeId, has_region: bool = false) {
        let key = ty.index
        let _ = self.native.products.insert((id.module_index, id.index), ty)
        if !self.native.product_of.contains_key(key) {
            let _ = self.native.product_of.insert(key, ProductId(id.module_index, id.index))
        }
        self.native.pending_products.push(ProductId(id.module_index, id.index))
        if has_region {
            self.native.pending_region_products.push(ProductId(id.module_index, id.index))
        }
    }

    pub mut fn register_native_enumeration(id: EnumId, ty: TypeId) {
        let key = ty.index
        let _ = self.native.enumerations.insert((id.module_index, id.index), ty)
        if !self.native.enumeration_of.contains_key(key) {
            let _ = self.native.enumeration_of.insert(key, EnumId(id.module_index, id.index))
        }
        self.native.pending_enumerations.push(id)
    }

    pub fn product_id_type(id: ProductId): TypeId? {
        if let present(found) = self.native.products.get((id.module_index, id.index)) { present(*found) } else { none }
    }

    pub fn enumeration_id_type(id: EnumId): TypeId? {
        if let present(found) = self.native.enumerations.get((id.module_index, id.index)) { present(*found) } else { none }
    }

    pub fn native_product(ty: TypeId): ProductId? {
        if let present(found) = self.native.product_of.get(ty.index) { present(*found) } else { none }
    }

    pub fn native_enumeration(ty: TypeId): EnumId? {
        if let present(found) = self.native.enumeration_of.get(ty.index) { present(*found) } else { none }
    }

    // Store id of a copy payload when the store can name it without frontend help.
    pub mut fn copy_payload_type(payload: CopyPayload): TypeId {
        match payload {
            CopyPayload.Scalar(scalar) => scalar_id(scalar),
            CopyPayload.Product(id) => if let present(ty) = self.product_id_type(id) { ty } else { TypeId.unknown() },
            CopyPayload.Enumeration(id) => if let present(ty) = self.enumeration_id_type(id) { ty } else { TypeId.unknown() },
            CopyPayload.ReadProduct(id) => {
                let present(ty) = self.product_id_type(id) else { return TypeId.unknown() }
                self.view_type(ty, ParameterMode.Read)
            },
            CopyPayload.ReadEnumeration(id) => {
                let present(ty) = self.enumeration_id_type(id) else { return TypeId.unknown() }
                self.view_type(ty, ParameterMode.Read)
            },
            CopyPayload.Callable(id) => if let present(ty) = self.native.callables.get(id) { *ty } else { TypeId.unknown() },
            CopyPayload.Erased(shape) => if let present(ty) = self.native.erasures.get(shape) { *ty } else { TypeId.unknown() },
            CopyPayload.Text => self.native.text_anon,
            CopyPayload.Store(ty) => ty
        }
    }

    pub fn find_copy_payload_type(payload: CopyPayload): TypeId {
        match payload {
            CopyPayload.Scalar(scalar) => scalar_id(scalar),
            CopyPayload.Product(id) => if let present(ty) = self.product_id_type(id) { ty } else { TypeId.unknown() },
            CopyPayload.Enumeration(id) => if let present(ty) = self.enumeration_id_type(id) { ty } else { TypeId.unknown() },
            CopyPayload.ReadProduct(id) => {
                let present(ty) = self.product_id_type(id) else { return TypeId.unknown() }
                if let present(found) = self.find_view_entry(EntryKind.View, ty, ParameterMode.Read) { found } else { TypeId.unknown() }
            },
            CopyPayload.ReadEnumeration(id) => {
                let present(ty) = self.enumeration_id_type(id) else { return TypeId.unknown() }
                if let present(found) = self.find_view_entry(EntryKind.View, ty, ParameterMode.Read) { found } else { TypeId.unknown() }
            },
            CopyPayload.Callable(id) => if let present(ty) = self.native.callables.get(id) { *ty } else { TypeId.unknown() },
            CopyPayload.Erased(shape) => if let present(ty) = self.native.erasures.get(shape) { *ty } else { TypeId.unknown() },
            CopyPayload.Text => self.native.text_anon,
            CopyPayload.Store(ty) => ty
        }
    }

    // Interns the store form of a pointee; unknown when it names something unregistered.
    pub mut fn pointee_type(pointee: Pointee): TypeId {
        match pointee {
            Pointee.Scalar(scalar) => scalar_id(scalar),
            Pointee.Product(id) => if let present(ty) = self.product_id_type(id) { ty } else { TypeId.unknown() },
            Pointee.Enumeration(id) => if let present(ty) = self.enumeration_id_type(id) { ty } else { TypeId.unknown() },
            Pointee.Array(array) => {
                let count = self.constant(TypeId.usize(), array.count as i64)
                self.array_type(scalar_id(array.element), count)
            },
            Pointee.Optional(payload) => {
                let inner = self.copy_payload_type(payload)
                if inner.is_unknown() { return TypeId.unknown() }
                var components = List<TypeId>()
                components.push(inner)
                self.structural(AggregateKind.Optional, take components)
            },
            Pointee.Store(ty) => ty
        }
    }

    // Read-only form of `pointee_type`: the id when it is already interned.
    pub fn find_pointee(pointee: Pointee): TypeId? {
        match pointee {
            Pointee.Scalar(scalar) => present(scalar_id(scalar)),
            Pointee.Product(id) => self.product_id_type(id),
            Pointee.Enumeration(id) => self.enumeration_id_type(id),
            Pointee.Store(ty) => present(ty),
            _ => {
                for index in 0usize..self.entries.len() {
                    let ty = self.type_at(index)
                    if self.pointee_form(ty).identity_key() == pointee.identity_key() { return present(ty) }
                }
                none
            }
        }
    }

    // Canonical native form of a store type used as a pointee.
    pub fn pointee_form(ty: TypeId): Pointee {
        if let present(scalar) = id_scalar(ty) { return Pointee.Scalar(scalar) }
        if let present(id) = self.native_product(ty) { return Pointee.Product(id) }
        if let present(id) = self.native_enumeration(ty) { return Pointee.Enumeration(id) }
        if let present((element, count)) = self.array_parts(ty), let present(scalar) = id_scalar(element) {
            return Pointee.Array(ScalarArray(scalar, count as usize))
        }
        if let present(payload) = self.optional_payload(ty) {
            return Pointee.Optional(self.copy_payload_from_type(payload))
        }
        Pointee.Store(ty)
    }

    pub fn copy_payload_from_type(payload: TypeId): CopyPayload {
        if let present(scalar) = id_scalar(payload) { return CopyPayload.Scalar(scalar) }
        if let present(id) = self.native_product(payload) { return CopyPayload.Product(id) }
        if let present(id) = self.native_enumeration(payload) { return CopyPayload.Enumeration(id) }
        if let present((inner, mode)) = self.view_parts(payload), let ParameterMode.Read = mode {
            if let present(id) = self.native_product(inner) { return CopyPayload.ReadProduct(id) }
            if let present(id) = self.native_enumeration(inner) { return CopyPayload.ReadEnumeration(id) }
        }
        if let present(id) = self.native.callable_of.get(payload.index) { return CopyPayload.Callable(*id) }
        if let present(shape) = self.native.erased_of.get(payload.index) { return CopyPayload.Erased(*shape) }
        if !self.native.text_anon.is_unknown() && payload.same(self.native.text_anon) { return CopyPayload.Text }
        CopyPayload.Store(payload)
    }

    fn view_parts(ty: TypeId): (TypeId, ParameterMode)? {
        if !self.is_view(ty) { return none }
        let view = self.view(ty)
        present((view.payload, view.mode))
    }

    // Interned view or pointer entry, searched without mutating the lookup tables.
    fn find_view_entry(kind: EntryKind, payload: TypeId, mode: ParameterMode): TypeId? {
        if let EntryKind.View = kind {
            if let present(found) = self.lookup.views.get((payload.index, mode.ordinal(), 0u32)) {
                return present(TypeId(BUILTIN_TYPE_COUNT + *found))
            }
        } else if let present(found) = self.lookup.pointers.get((payload.index, mode.ordinal())) {
            return present(TypeId(BUILTIN_TYPE_COUNT + *found))
        }
        for index in self.lookup.synced..self.entries.len() {
            let entry = self.entries[index]
            if entry_ordinal(entry.kind) != entry_ordinal(kind) { continue }
            let view = read self.views[entry.index]
            if view.payload.same(payload) && view.mode.ordinal() == mode.ordinal() && view.lifetime.is_unspecified() {
                return present(self.type_at(index))
            }
        }
        none
    }

    // `read T` / `mut T` place.
    pub mut fn place_type(pointee: Pointee, access: PointerAccess): TypeId {
        let payload = self.pointee_type(pointee)
        if payload.is_unknown() { return TypeId.unknown() }
        self.view_type(payload, access_mode(access))
    }

    pub fn find_place(pointee: Pointee, access: PointerAccess): TypeId? {
        let present(payload) = self.find_pointee(pointee) else { return none }
        self.find_view_entry(EntryKind.View, payload, access_mode(access))
    }

    pub mut fn register_native_callable(id: usize): TypeId {
        if let present(found) = self.native.callables.get(id) { return *found }
        let result = self.next_type_id()
        self.entries.push(Entry(EntryKind.Callable, self.callables.len()))
        self.callables.push(CallableType.new())
        let key = result.index
        { let k = id; let v = result; let _ = self.native.callables.insert(k, v) }
        { let k = key; let v = id; let _ = self.native.callable_of.insert(k, v) }
        var ocomps = List<TypeId>()
        { let copied0 = result; ocomps.push(copied0) }
        let _ = self.structural(AggregateKind.Optional, take ocomps)
        result
    }

    pub mut fn define_native_callable(id: usize, read sig: CallableSignature): TypeId {
        let tid = self.register_native_callable(id)
        var params = List<CallableParameter>()
        for p in sig.parameters.as_slice() {
            let mode = if self.is_view(p.id()) { self.view(p.id()).mode } else { ParameterMode.Take }
            params.push(CallableParameter(p.id(), mode, List<u8>()))
        }
        let res_tid = if let present(o) = sig.outcome { self.outcome_data(o).id() } else { sig.result.id() }
        let err_tid = if let present(err) = sig.error { self.copy_value_type(err).id() } else { TypeId.unknown() }
        var desc = CallableType.new()
        desc.parameters = take params
        desc.result = res_tid
        desc.abi_result = res_tid
        desc.error = err_tid
        desc.unsafe_call = sig.unsafe_call
        if sig.c_abi { desc.abi = if sig.c_unwind { b"C-unwind".to_vec() } else { b"C".to_vec() } }
        let entry_idx = self.entry_index(tid)
        self.callables[entry_idx] = take desc
        tid
    }

    pub mut fn register_native_erased(shape: usize): TypeId {
        if let present(found) = self.native.erasures.get(shape) { return *found }
        let ptr_u8 = self.pointer_type(TypeId.u8(), ParameterMode.Read)
        let result = self.declare_product(b"<erased>".to_vec(), true)
        var fields = List<TypeField>()
        { let p = ptr_u8; fields.push(TypeField.named(b"data", p)) }
        { let p = ptr_u8; fields.push(TypeField.named(b"table", p)) }
        self.define_product(result, take fields)
        let key = result.index
        { let k = shape; let v = result; let _ = self.native.erasures.insert(k, v) }
        { let k = key; let v = shape; let _ = self.native.erased_of.insert(k, v) }
        var ocomps = List<TypeId>()
        { let copied0 = result; ocomps.push(copied0) }
        let _ = self.structural(AggregateKind.Optional, take ocomps)
        result
    }

    pub fn place_parts(ty: TypeId): (Pointee, PointerAccess)? {
        if self.native.read_atomic_of.contains_key(ty.index) || self.native.optional_cell_of.contains_key(ty.index) ||
            self.native.mut_bytes_of.contains_key(ty.index) || self.native.tracked_slice_of.contains_key(ty.index) { return none }
        let present((payload, mode)) = self.view_parts(ty) else { return none }
        if self.generic_param_slot(payload).is_present() ||
            (self.is_slice(payload) && self.generic_param_slot(self.slice(payload).element).is_present()) { return none }
        let present(access) = mode_access(mode) else { return none }
        present((self.pointee_form(payload), access))
    }

    // `ptr<read T>` / `ptr<mut T>`.
    pub mut fn thin_pointer_type(pointer: ThinPointer): TypeId {
        let payload = self.pointee_type(pointer.pointee)
        if payload.is_unknown() { return TypeId.unknown() }
        self.pointer_type(payload, access_mode(pointer.access))
    }

    pub fn find_thin_pointer(pointer: ThinPointer): TypeId? {
        let present(payload) = self.find_pointee(pointer.pointee) else { return none }
        self.find_view_entry(EntryKind.Pointer, payload, access_mode(pointer.access))
    }

    pub fn thin_pointer_parts(ty: TypeId): ThinPointer? {
        if !self.is_pointer(ty) { return none }
        let view = self.view(ty)
        if self.is_slice(view.payload) || self.is_erased(view.payload) || self.generic_param_slot(view.payload).is_present() { return none }
        let present(access) = mode_access(view.mode) else { return none }
        present(ThinPointer(access, self.pointee_form(view.payload)))
    }
}

extend TypeStore {
    // Interns `read`/`mut` views and `ptr<read>`/`ptr<mut>` pointers of every scalar, registered
    // nominal, array and optional, so read-only stages can name any place or thin pointer.
    pub mut fn intern_native_views() {
        if self.native.ordering.is_unknown() {
            self.native.ordering = self.structural(AggregateKind.Ordering, List<TypeId>())
        }
        if self.native.va_list.is_unknown() {
            self.native.va_list = self.structural(AggregateKind.VarArgs, List<TypeId>())
        }
        if self.native.unresolved_none.is_unknown() {
            self.native.unresolved_none = self.declare_product(b"<unresolved_none>".to_vec(), true)
        }
        if self.native.atomic_reads.is_empty() {
            for index in 1u32..19u32 {
                if let present(sc) = id_scalar(TypeId(index)), sc.has_scalar_storage() {
                    var comps = List<TypeId>()
                    comps.push(TypeId(index))
                    let atomic = self.structural(AggregateKind.Atomic, take comps)
                    let view = self.view_type(atomic, ParameterMode.Read)
                    let key = view.index
                    { let copied0 = view; let _ = self.native.atomic_reads.insert(sc as usize, copied0) }
                    let _ = self.native.read_atomic_of.insert(key, sc)
                }
            }
        }
        if self.native.byte_slice_read.is_unknown() {
            let byte_slice = self.slice_type(TypeId.u8())
            self.native.byte_slice_read = self.pointer_type(byte_slice, ParameterMode.Read)
            self.native.byte_slice_mut = self.pointer_type(byte_slice, ParameterMode.Mut)
        }
        let ptr_u8 = self.pointer_type(TypeId.u8(), ParameterMode.Read)
        if self.native.raw_byte_none.is_unknown() {
            let raw = self.declare_product(b"<raw_bytes>".to_vec(), true)
            var fields = List<TypeField>()
            { let copied0 = ptr_u8; fields.push(TypeField.named(b"data", copied0)) }
            fields.push(TypeField.named(b"len", TypeId.usize()))
            self.define_product(raw, take fields)
            self.native.raw_byte_none = raw
        }
        if self.native.text_anon.is_unknown() {
            let txt = self.declare_product(b"<text>".to_vec(), true)
            var tfields = List<TypeField>()
            { let copied0 = ptr_u8; tfields.push(TypeField.named(b"data", copied0)) }
            tfields.push(TypeField.named(b"len", TypeId.usize()))
            self.define_product(txt, take tfields)
            self.native.text_anon = txt
            var tcomps = List<TypeId>()
            { let copied0 = txt; tcomps.push(copied0) }
            let _ = self.structural(AggregateKind.Optional, take tcomps)
            let r_anon = RegionId.unspecified()
            let rkey = r_anon.index
            { let k = rkey; let v = txt; let _ = self.native.text_types.insert(k, v) }
            { let k = txt.index; let v = SliceBacking.Anonymous; let _ = self.native.text_backing_of.insert(k, v) }
        }
        var payloads = List<TypeId>()
        let first_pass = self.native.views_synced == 0usize
        if first_pass {
            self.native.in_primitive_init = true
            let _ = self.text_data(SliceBacking.Static)
            let _ = self.mutable_bytes(SliceBacking.Static)
            let _ = self.mutable_bytes(SliceBacking.Anonymous)
            let _ = self.tracked_slice(SliceElement.Byte, SliceBacking.Static)
            let _ = self.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)
            let _ = self.tracked_slice(SliceElement.Text, SliceBacking.Static)
            let _ = self.tracked_slice(SliceElement.Text, SliceBacking.Anonymous)
            for p_idx in 0usize..16usize {
                let pb = SliceBacking.Parameter(p_idx)
                let _ = self.text_data(pb)
                let _ = self.mutable_bytes(pb)
                let _ = self.tracked_slice(SliceElement.Byte, pb)
                let _ = self.tracked_slice(SliceElement.Text, pb)
            }
            for n in [1usize, 2usize, 4usize, 8usize, 16usize] {
                let _ = self.array_data(ScalarArray(Scalar.U8, n))
            }
            for index in 1u32..19u32 {
                payloads.push(TypeId(index))
                if let present(sc) = id_scalar(TypeId(index)), sc.has_scalar_storage() || sc.is(Scalar.Unit) {
                    var ocomps = List<TypeId>()
                    ocomps.push(TypeId(index))
                    let _ = self.structural(AggregateKind.Optional, take ocomps)
                    let _ = self.tracked_slice(SliceElement.Scalar(sc), SliceBacking.Static)
                    let _ = self.tracked_slice(SliceElement.Scalar(sc), SliceBacking.Anonymous)
                    for p_idx in 0usize..16usize {
                        let _ = self.tracked_slice(SliceElement.Scalar(sc), SliceBacking.Parameter(p_idx))
                    }
                }
            }
            let _ = self.field_byte_tail()
            let _ = self.field_mutable_region_bytes()
            self.intern_generic_params()
            self.native.in_primitive_init = false
        }
        for e_idx in self.native.erasures_synced..self.native.erasures.len() {
            let _ = self.field_erased_pointer(PointerAccess.Read, e_idx)
            let _ = self.field_erased_pointer(PointerAccess.Mut, e_idx)
        }
        self.native.erasures_synced = self.native.erasures.len()
        let stored = self.entries.len()
        for index in self.native.views_synced..stored {
            let ty = self.type_at(index)
            if self.is_symbolic_generic_type(ty) ||
                (self.is_slice(ty) && self.generic_param_slot(self.slice(ty).element).is_present()) {
                continue
            }
            if self.native_product(ty).is_present() || self.native_enumeration(ty).is_present() || self.is_array(ty) ||
                self.is_optional(ty) || self.is_product(ty) || self.is_pointer(ty) || self.is_slice(ty) || self.is_erased(ty) ||
                self.is_function_pointer(ty) || self.is_callable_entry(ty) {
                { let copied0 = ty; payloads.push(copied0) }
            }
            if self.is_array(ty) || self.is_erased(ty) {
                let _ = self.slice_type(ty)
            }
            if self.is_pointer(ty) || self.is_optional(ty) || self.is_array(ty) {
                var opt_comps = List<TypeId>()
                { let copied0 = ty; opt_comps.push(copied0) }
                let _ = self.structural(AggregateKind.Optional, take opt_comps)
            }
            if self.is_product(ty) && !self.native_product(ty).is_present() && !self.native_enumeration(ty).is_present() {
                let _ = self.tracked_slice(SliceElement.Store(ty), SliceBacking.Anonymous)
            }
            if self.is_pointer(ty) || self.is_optional(ty) {
                let _ = self.tracked_slice(SliceElement.Store(ty), SliceBacking.Anonymous)
            }
        }
        var used_param_regions = List<usize>()
        var new_param_regions = List<usize>()
        for pk in self.native.demand_param_regions.keys() {
            let p = *pk
            { let v = p; used_param_regions.push(v) }
            if !{ let k = p; self.native.synced_param_regions.contains_key(k) } {
                { let v = p; new_param_regions.push(v) }
            }
        }
        let old_known_enums = self.native.known_enumerations.len()
        let old_known_rprods = self.native.known_region_products.len()
        let old_known_prods = self.native.known_products.len()
        while let present(id) = self.native.pending_enumerations.pop() {
            let e_mod = id.module_index
            let e_idx = id.index
            let present(ty) = self.enumeration_id_type(EnumId(e_mod, e_idx)) else { continue }
            { let copied0 = ty; payloads.push(copied0) }
            var ecomps = List<TypeId>()
            { let copied0 = ty; ecomps.push(copied0) }
            let _ = self.structural(AggregateKind.Optional, take ecomps)
            let erview = self.view_type(ty, ParameterMode.Read)
            var ercomps = List<TypeId>()
            { let copied0 = erview; ercomps.push(copied0) }
            let _ = self.structural(AggregateKind.Optional, take ercomps)
            let _ = self.tracked_slice(SliceElement.Enumeration(EnumId(e_mod, e_idx)), SliceBacking.Static)
            let _ = self.tracked_slice(SliceElement.Enumeration(EnumId(e_mod, e_idx)), SliceBacking.Anonymous)
            for p_idx in used_param_regions.as_slice() {
                let _ = self.tracked_slice(SliceElement.Enumeration(EnumId(e_mod, e_idx)), SliceBacking.Parameter(p_idx))
            }
            self.native.known_enumerations.push(EnumId(e_mod, e_idx))
        }
        while let present(id) = self.native.pending_region_products.pop() {
            let p_mod = id.module_index
            let p_idx = id.index
            if self.product_id_type(ProductId(p_mod, p_idx)).is_none() { continue }
            let _ = self.region_product(ProductId(p_mod, p_idx), SliceBacking.Static)
            let _ = self.region_product(ProductId(p_mod, p_idx), SliceBacking.Anonymous)
            let _ = self.region_product(ProductId(p_mod, p_idx), SliceBacking.Parameter(0usize))
            let _ = self.exclusive_byte_descriptor(ProductId(p_mod, p_idx), SliceBacking.Static)
            let _ = self.exclusive_byte_descriptor(ProductId(p_mod, p_idx), SliceBacking.Anonymous)
            let _ = self.exclusive_byte_descriptor(ProductId(p_mod, p_idx), SliceBacking.Parameter(0usize))
            for rp_idx in used_param_regions.as_slice() {
                if rp_idx == 0usize { continue }
                let pb = SliceBacking.Parameter(rp_idx)
                let _ = self.region_product(ProductId(p_mod, p_idx), pb)
                let _ = self.exclusive_byte_descriptor(ProductId(p_mod, p_idx), pb)
            }
            self.native.known_region_products.push(ProductId(p_mod, p_idx))
        }
        while let present(id) = self.native.pending_products.pop() {
            let p_mod = id.module_index
            let p_idx = id.index
            let present(ty) = self.product_id_type(ProductId(p_mod, p_idx)) else { continue }
            { let copied0 = ty; payloads.push(copied0) }
            let _ = self.tracked_slice(SliceElement.Product(ProductId(p_mod, p_idx)), SliceBacking.Static)
            let _ = self.tracked_slice(SliceElement.Product(ProductId(p_mod, p_idx)), SliceBacking.Anonymous)
            for rp_idx in used_param_regions.as_slice() {
                let _ = self.tracked_slice(SliceElement.Product(ProductId(p_mod, p_idx)), SliceBacking.Parameter(rp_idx))
            }
            self.native.known_products.push(ProductId(p_mod, p_idx))
            if !self.native.read_byte_products.contains_key((p_mod, p_idx)) {
                let rb = self.declare_product(b"<read_bytes>".to_vec(), true)
                var rfields = List<TypeField>()
                { let copied0 = ptr_u8; rfields.push(TypeField.named(b"data", copied0)) }
                rfields.push(TypeField.named(b"len", TypeId.usize()))
                self.define_product(rb, take rfields)
                let rkey = rb.index
                { let k = (p_mod, p_idx); let v = rb; let _ = self.native.read_byte_products.insert(k, v) }
                { let k = rkey; let v = ProductId(p_mod, p_idx); let _ = self.native.read_byte_product_of.insert(k, v) }
            }
            if !self.native.raw_byte_products.contains_key((p_mod, p_idx)) {
                let raw = self.declare_product(b"<raw_bytes>".to_vec(), true)
                var bfields = List<TypeField>()
                { let copied0 = ptr_u8; bfields.push(TypeField.named(b"data", copied0)) }
                bfields.push(TypeField.named(b"len", TypeId.usize()))
                self.define_product(raw, take bfields)
                let bkey = raw.index
                { let k = (p_mod, p_idx); let v = raw; let _ = self.native.raw_byte_products.insert(k, v) }
                { let k = bkey; let v = ProductId(p_mod, p_idx); let _ = self.native.raw_byte_product_of.insert(k, v) }
            }
            if !self.native.optional_cells.contains_key((p_mod, p_idx, 0u8)) {
                var comps = List<TypeId>()
                { let copied0 = ty; comps.push(copied0) }
                let opt = self.structural(AggregateKind.Optional, take comps)
                let prview = self.view_type(ty, ParameterMode.Read)
                var prcomps = List<TypeId>()
                { let copied0 = prview; prcomps.push(copied0) }
                let _ = self.structural(AggregateKind.Optional, take prcomps)
                let rview = self.view_type(opt, ParameterMode.Read)
                let mview = self.view_type(opt, ParameterMode.Mut)
                let rkey = rview.index
                let mkey = mview.index
                { let k = (p_mod, p_idx, 0u8); let v = rview; let _ = self.native.optional_cells.insert(k, v) }
                { let k = (p_mod, p_idx, 1u8); let v = mview; let _ = self.native.optional_cells.insert(k, v) }
                { let k = rkey; let v = (ProductId(p_mod, p_idx), PointerAccess.Read); let _ = self.native.optional_cell_of.insert(k, v) }
                { let k = mkey; let v = (ProductId(p_mod, p_idx), PointerAccess.Mut); let _ = self.native.optional_cell_of.insert(k, v) }
            }
            let prod_rview = self.view_type(ty, ParameterMode.Read)
            var rpcomps = List<TypeId>()
            { let copied0 = prod_rview; rpcomps.push(copied0) }
            let _ = self.structural(AggregateKind.Optional, take rpcomps)
        }
        for p_idx in new_param_regions.as_slice() {
            let k = p_idx
            let _ = self.native.synced_param_regions.insert(k, true)
            let pb = SliceBacking.Parameter(p_idx)
            if p_idx >= 16usize {
                let _ = self.text_data(pb)
                let _ = self.mutable_bytes(pb)
                let _ = self.tracked_slice(SliceElement.Byte, pb)
                let _ = self.tracked_slice(SliceElement.Text, pb)
                for index in 1u32..19u32 {
                    if let present(sc) = id_scalar(TypeId(index)), sc.has_scalar_storage() || sc.is(Scalar.Unit) {
                        let _ = self.tracked_slice(SliceElement.Scalar(sc), pb)
                    }
                }
            }
            for ki in 0usize..old_known_enums {
                let id = self.native.known_enumerations[ki]
                let _ = self.tracked_slice(SliceElement.Enumeration(id), pb)
            }
            for ki in 0usize..old_known_rprods {
                let id = self.native.known_region_products[ki]
                let _ = self.region_product(id, pb)
                let _ = self.exclusive_byte_descriptor(id, pb)
            }
            for ki in 0usize..old_known_prods {
                let id = self.native.known_products[ki]
                let _ = self.tracked_slice(SliceElement.Product(id), pb)
            }
        }
        for index in stored..self.entries.len() {
            let ty = self.type_at(index)
            if self.is_optional(ty) || self.is_slice(ty) || self.is_product(ty) || self.is_array(ty) {
                { let copied0 = ty; payloads.push(copied0) }
            }
        }
        for payload in payloads.as_slice() {
            let _ = self.view_type(payload, ParameterMode.Read)
            let _ = self.view_type(payload, ParameterMode.Mut)
            let rp = self.pointer_type(payload, ParameterMode.Read)
            let mp = self.pointer_type(payload, ParameterMode.Mut)
            // Storage places for pointer-typed locals whose address is taken.
            let _ = self.view_type(rp, ParameterMode.Mut)
            let _ = self.view_type(mp, ParameterMode.Mut)
            if !self.is_pointer(payload) {
                let _ = self.pointer_type(rp, ParameterMode.Read)
                let _ = self.pointer_type(rp, ParameterMode.Mut)
                let _ = self.pointer_type(mp, ParameterMode.Read)
                let _ = self.pointer_type(mp, ParameterMode.Mut)
            }
        }
        self.sync_lookup()
        if first_pass {
            for index in 1u32..19u32 {
                if let present(sc) = id_scalar(TypeId(index)), sc.has_scalar_storage() {
                    let p = EffectPayload.Value(CopyPayload.Scalar(sc))
                    let _ = self.outcome_data(OutcomeType(p, p))
                    let pt = self.effect_thin_pointer(ThinPointer(PointerAccess.Mut, Pointee.Scalar(sc)))
                    let _ = self.outcome_data(OutcomeType(pt, pt))
                }
            }
            self.sync_lookup()
        }
        self.native.views_synced = self.entries.len()
    }

    pub mut fn ensure_place(pointee: Pointee, access: PointerAccess): DataType {
        if let present(found) = self.find_place(pointee, access) { return DataType.Store(found) }
        let payload = match pointee {
            Pointee.Array(array) => self.array_data(array).id(),
            Pointee.Optional(cp) => self.optional_data(cp).id(),
            Pointee.Product(id) => self.product_data(id).id(),
            Pointee.Enumeration(id) => self.enumeration_data(id).id(),
            Pointee.Scalar(s) => scalar_id(s),
            Pointee.Store(tid) => tid
        }
        DataType.Store(self.view_type(payload, access_mode(access)))
    }

    // `read T` / `mut T` as a DataType. Every place the frontend can name was interned by
    // `intern_native_views`; a missing one is a compiler bug.
    pub fn place(pointee: Pointee, access: PointerAccess): DataType {
        let present(ty) = self.find_place(pointee, access) else { panic("place type was not interned") }
        DataType.Store(ty)
    }

    pub fn thin_pointer_id(pointer: ThinPointer): TypeId {
        let present(ty) = self.find_thin_pointer(pointer) else { panic("thin pointer type was not interned") }
        ty
    }

    pub fn thin_pointer(pointer: ThinPointer): DataType {
        DataType.Store(self.thin_pointer_id(pointer))
    }

    pub mut fn ensure_thin_pointer(pointer: ThinPointer): DataType {
        DataType.Store(self.thin_pointer_type(pointer))
    }

    pub fn field_thin_pointer(pointer: ThinPointer): FieldType {
        FieldType.Store(self.thin_pointer_id(pointer))
    }

    pub fn field_pointer_of(field: FieldType): ThinPointer? {
        if let FieldType.Store(ty) = field { self.thin_pointer_parts(ty) } else { none }
    }

    pub fn effect_thin_pointer(pointer: ThinPointer): EffectPayload {
        EffectPayload.Value(CopyPayload.Store(self.thin_pointer_id(pointer)))
    }

    pub fn effect_pointer_of(effect: EffectPayload): ThinPointer? {
        if let EffectPayload.Value(CopyPayload.Store(ty)) = effect { self.thin_pointer_parts(ty) } else { none }
    }

    pub fn place_of(value: DataType): (Pointee, PointerAccess)? {
        if let DataType.Store(ty) = value { self.place_parts(ty) } else { none }
    }

    pub fn pointer_of(value: DataType): ThinPointer? {
        if let DataType.Store(ty) = value { self.thin_pointer_parts(ty) } else { none }
    }

    pub fn is_place(value: DataType): bool { self.place_of(value).is_present() }
    pub fn is_thin_pointer(value: DataType): bool { self.pointer_of(value).is_present() }

    // A place of a native pointee kind, as the closed `Place(Pointee.X(..), access)` patterns read it.
    pub fn product_place(value: DataType): (ProductId, PointerAccess)? {
        let present((pointee, access)) = self.place_of(value) else { return none }
        if let Pointee.Product(id) = pointee { present((id, access)) } else { none }
    }
    pub fn scalar_place(value: DataType): (Scalar, PointerAccess)? {
        let present((pointee, access)) = self.place_of(value) else { return none }
        if let Pointee.Scalar(scalar) = pointee { present((scalar, access)) } else { none }
    }
    pub fn enumeration_place(value: DataType): (EnumId, PointerAccess)? {
        let present((pointee, access)) = self.place_of(value) else { return none }
        if let Pointee.Enumeration(id) = pointee { present((id, access)) } else { none }
    }
    pub fn array_place(value: DataType): (ScalarArray, PointerAccess)? {
        let present((pointee, access)) = self.place_of(value) else { return none }
        if let Pointee.Array(array) = pointee { present((array, access)) } else { none }
    }
    pub fn read_product_place(value: DataType): ProductId? {
        let present((id, access)) = self.product_place(value) else { return none }
        if let PointerAccess.Read = access { present(id) } else { none }
    }
    pub fn read_enumeration_place(value: DataType): EnumId? {
        let present((id, access)) = self.enumeration_place(value) else { return none }
        if let PointerAccess.Read = access { present(id) } else { none }
    }
    pub fn mut_scalar_place(value: DataType): Scalar? {
        let present((scalar, access)) = self.scalar_place(value) else { return none }
        if let PointerAccess.Mut = access { present(scalar) } else { none }
    }
    pub fn mut_array_place(value: DataType): ScalarArray? {
        let present((array, access)) = self.array_place(value) else { return none }
        if let PointerAccess.Mut = access { present(array) } else { none }
    }
    pub fn product_data(id: ProductId): DataType {
        let present(ty) = self.product_id_type(id) else { panic("product was not registered") }
        DataType.Store(ty)
    }

    pub fn enumeration_data(id: EnumId): DataType {
        let present(ty) = self.enumeration_id_type(id) else { panic("enumeration was not registered") }
        DataType.Store(ty)
    }

    pub fn product_of(value: DataType): ProductId? {
        if let DataType.Store(ty) = value { self.native_product(ty) } else { none }
    }

    pub fn enumeration_of(value: DataType): EnumId? {
        if let DataType.Store(ty) = value { self.native_enumeration(ty) } else { none }
    }

    pub fn enum_discriminant(id: EnumId, ordinal: usize): u128 {
        if let present(ty) = self.enumeration_id_type(id) {
            let layout = read self.product(ty).layout
            if ordinal < layout.discriminants.len() {
                let value = read layout.discriminants[ordinal]
                let magnitude = (value.high as u128 << 64u32) | value.low as u128
                if value.negative {
                    let width = super.store.numeric.integer_width(layout.tag)
                    let mask = if width == 128u32 { 340282366920938463463374607431768211455u128 }
                        else if width == 0u32 { 0u128 } else { (1u128 << width) - 1u128 }
                    return mask - magnitude + 1u128
                }
                return magnitude
            }
        }
        ordinal as u128
    }

    pub fn slice_element_from_data(ty: DataType): SliceElement? {
        if let present(id) = self.product_of(ty) { return present(SliceElement.Product(id)) }
        if let present(id) = self.enumeration_of(ty) { return present(SliceElement.Enumeration(id)) }
        if let present(payload) = self.optional_payload_of(ty) { return present(SliceElement.Optional(payload)) }
        if self.text_backing_of(ty).is_present() { return present(SliceElement.Text) }
        SliceElement.from_data(ty)
    }

    pub fn pointee_value_type(pointee: Pointee): DataType {
        match pointee {
            Pointee.Product(id) => self.product_data(id),
            Pointee.Enumeration(id) => self.enumeration_data(id),
            Pointee.Array(array) => self.find_array_data(array).or_panic(),
            Pointee.Optional(payload) => self.find_optional_data(payload).or_panic(),
            _ => pointee.value_type()
        }
    }

    pub fn slice_element_value_type(element: SliceElement): DataType {
        match element {
            SliceElement.Product(id) => self.product_data(id),
            SliceElement.Enumeration(id) => self.enumeration_data(id),
            SliceElement.Optional(payload) => self.find_optional_data(payload).or_panic(),
            SliceElement.Text => self.find_text_data(SliceBacking.Anonymous).or_panic(),
            _ => element.value_type()
        }
    }

    pub fn slice_element_of(ty: DataType): DataType? {
        if self.mutable_bytes_of(ty).is_present() { return present(DataType.from_scalar(Scalar.U8)) }
        if let present((element, _)) = self.tracked_slice_of(ty) { present(self.slice_element_value_type(element)) } else { none }
    }

    pub fn ordering_data(): DataType {
        if self.native.ordering.is_unknown() { panic("ordering type was not interned") }
        DataType.Store(self.native.ordering)
    }

    pub fn is_ordering(value: DataType): bool {
        if let DataType.Store(ty) = value { !self.native.ordering.is_unknown() && ty.same(self.native.ordering) } else { false }
    }

    pub fn va_list_data(): DataType {
        if self.native.va_list.is_unknown() { panic("va_list type was not interned") }
        DataType.Store(self.native.va_list)
    }

    pub fn is_va_list(value: DataType): bool {
        if let DataType.Store(ty) = value { !self.native.va_list.is_unknown() && ty.same(self.native.va_list) } else { false }
    }

    pub fn read_atomic_pointer(scalar: Scalar): DataType {
        let present(found) = self.native.atomic_reads.get(scalar as usize) else { panic("atomic read pointer was not interned") }
        DataType.Store(*found)
    }

    pub fn read_atomic_of(value: DataType): Scalar? {
        if let DataType.Store(ty) = value, let present(found) = self.native.read_atomic_of.get(ty.index) { present(*found) } else { none }
    }

    pub fn byte_slice_pointer(access: PointerAccess): DataType {
        let ty = if let PointerAccess.Mut = access { self.native.byte_slice_mut } else { self.native.byte_slice_read }
        if ty.is_unknown() { panic("byte slice pointer was not interned") }
        DataType.Store(ty)
    }

    pub fn byte_slice_pointer_of(value: DataType): PointerAccess? {
        let DataType.Store(ty) = value else { return none }
        if !self.native.byte_slice_read.is_unknown() && ty.same(self.native.byte_slice_read) { return present(PointerAccess.Read) }
        if !self.native.byte_slice_mut.is_unknown() && ty.same(self.native.byte_slice_mut) { return present(PointerAccess.Mut) }
        none
    }

    pub fn callable_data(id: usize): DataType {
        let present(found) = self.native.callables.get(id) else { panic("callable type was not registered") }
        DataType.Store(*found)
    }

    pub fn callable_of(value: DataType): usize? {
        if let DataType.Store(ty) = value, let present(found) = self.native.callable_of.get(ty.index) { present(*found) } else { none }
    }

    pub fn erased_data(shape: usize): DataType {
        let present(found) = self.native.erasures.get(shape) else { panic("erased shape was not registered") }
        DataType.Store(*found)
    }

    pub fn erased_of(value: DataType): usize? {
        if let DataType.Store(ty) = value, let present(found) = self.native.erased_of.get(ty.index) { present(*found) } else { none }
    }

    pub fn read_byte_product(id: ProductId): DataType {
        let present(found) = self.native.read_byte_products.get((id.module_index, id.index)) else { panic("read byte product was not interned") }
        DataType.Store(*found)
    }

    pub fn find_read_byte_product(id: ProductId): DataType? {
        if let present(found) = self.native.read_byte_products.get((id.module_index, id.index)) { present(DataType.Store(*found)) } else { none }
    }

    pub fn read_byte_product_of(value: DataType): ProductId? {
        if let DataType.Store(ty) = value, let present(found) = self.native.read_byte_product_of.get(ty.index) { present(*found) } else { none }
    }

    pub fn unresolved_none_id(): TypeId {
        if self.native.unresolved_none.is_unknown() { panic("unresolved none sentinel was not interned") }
        self.native.unresolved_none
    }

    pub fn is_unresolved_none(ty: TypeId): bool {
        !self.native.unresolved_none.is_unknown() && ty.same(self.native.unresolved_none)
    }

    pub fn optional_cell(id: ProductId, access: PointerAccess): DataType {
        let tag = if let PointerAccess.Mut = access { 1u8 } else { 0u8 }
        let present(found) = self.native.optional_cells.get((id.module_index, id.index, tag)) else { panic("optional cell was not interned") }
        DataType.Store(*found)
    }

    pub fn optional_cell_of(value: DataType): (ProductId, PointerAccess)? {
        if let DataType.Store(ty) = value, let present(found) = self.native.optional_cell_of.get(ty.index) { present(*found) } else { none }
    }

    pub fn raw_byte_pointer(id: ProductId?): DataType {
        if let present(product) = id {
            let present(found) = self.native.raw_byte_products.get((product.module_index, product.index)) else { panic("raw byte product was not interned") }
            DataType.Store(*found)
        } else {
            if self.native.raw_byte_none.is_unknown() { panic("raw byte pointer was not interned") }
            DataType.Store(self.native.raw_byte_none)
        }
    }

    pub fn is_raw_byte_pointer(value: DataType): bool {
        let DataType.Store(ty) = value else { return false }
        (!self.native.raw_byte_none.is_unknown() && ty.same(self.native.raw_byte_none)) ||
            self.native.raw_byte_product_of.contains_key(ty.index)
    }

    pub fn raw_byte_pointer_product(value: DataType): ProductId? {
        if let DataType.Store(ty) = value, let present(found) = self.native.raw_byte_product_of.get(ty.index) { present(*found) } else { none }
    }

    pub mut fn array_data(array: ScalarArray): DataType {
        let count = self.constant(TypeId.usize(), array.count as i64)
        let tid = self.array_type(scalar_id(array.element), count)
        let _ = self.view_type(tid, ParameterMode.Read)
        let _ = self.view_type(tid, ParameterMode.Mut)
        let _ = self.pointer_type(tid, ParameterMode.Read)
        let _ = self.pointer_type(tid, ParameterMode.Mut)
        let _ = self.slice_type(tid)
        var opt_comps = List<TypeId>()
        { let copied0 = tid; opt_comps.push(copied0) }
        let _ = self.structural(AggregateKind.Optional, take opt_comps)
        DataType.Store(tid)
    }

    pub fn find_array_data(array: ScalarArray): DataType? {
        self.find_array_type(scalar_id(array.element), array.count as u64)
    }

    pub fn find_array_type(elem: TypeId, want: u64): DataType? {
        let elem_idx = elem.index
        var key = List<u32>()
        { let k = elem_idx; key.push(k) }
        if let present(candidates) = self.lookup.aggregates.get(key) {
            for index in candidates.as_slice() {
                let ty = self.type_at(index as usize)
                if let present((e, c)) = self.array_parts(ty), e.index == elem_idx && c == want {
                    return present(DataType.Store(ty))
                }
            }
        }
        for index in self.lookup.synced..self.entries.len() {
            let ty = self.type_at(index)
            if let present((e, c)) = self.array_parts(ty), e.index == elem_idx && c == want {
                return present(DataType.Store(ty))
            }
        }
        none
    }

    pub fn array_of(value: DataType): ScalarArray? {
        let DataType.Store(ty) = value else { return none }
        let present((elem, count)) = self.array_parts(ty) else { return none }
        let present(sc) = id_scalar(elem) else { return none }
        present(ScalarArray(sc, count as usize))
    }

    pub mut fn optional_data(payload: CopyPayload): DataType {
        let inner = self.copy_payload_type(payload)
        if inner.is_unknown() { panic("optional payload was not registered") }
        var comps = List<TypeId>()
        comps.push(inner)
        DataType.Store(self.structural(AggregateKind.Optional, take comps))
    }

    pub fn find_optional_data(payload: CopyPayload): DataType? {
        let inner = self.find_copy_payload_type(payload)
        if inner.is_unknown() { return none }
        let inner_idx = inner.index
        var key = List<u32>()
        { let k = inner_idx; key.push(k) }
        if let present(candidates) = self.lookup.aggregates.get(key) {
            for index in candidates.as_slice() {
                let ty = self.type_at(index as usize)
                if let present(p) = self.optional_payload(ty), p.index == inner_idx {
                    return present(DataType.Store(ty))
                }
            }
        }
        for index in self.lookup.synced..self.entries.len() {
            let ty = self.type_at(index)
            if let present(p) = self.optional_payload(ty), p.index == inner_idx {
                return present(DataType.Store(ty))
            }
        }
        none
    }

    pub fn optional_payload_of(value: DataType): CopyPayload? {
        let DataType.Store(ty) = value else { return none }
        let present(inner) = self.optional_payload(ty) else { return none }
        if self.generic_param_slot(inner).is_present() { return none }
        present(self.copy_payload_from_type(inner))
    }

    pub mut fn outcome_data(outcome: OutcomeType): DataType {
        let key = (outcome.ok.identity_key(), outcome.err.identity_key())
        if let present(found) = self.native.outcomes.get(key) { return DataType.Store(*found) }
        let tid = self.declare_product(b"<outcome>".to_vec(), false)
        let idx = tid.index
        { let k = key; let v = tid; let _ = self.native.outcomes.insert(k, v) }
        { let k = idx; let v = outcome; let _ = self.native.outcome_of.insert(k, v) }
        DataType.Store(tid)
    }

    pub fn find_outcome_data(outcome: OutcomeType): DataType? {
        let key = (outcome.ok.identity_key(), outcome.err.identity_key())
        if let present(found) = self.native.outcomes.get(key) { present(DataType.Store(*found)) } else { none }
    }

    pub fn outcome_of(value: DataType): OutcomeType? {
        if let DataType.Store(ty) = value, let present(found) = self.native.outcome_of.get(ty.index) { present(*found) } else { none }
    }

    pub mut fn demand_param_region(index: usize): Unit {
        let k = index
        let _ = self.native.demand_param_regions.insert(k, true)
    }

    pub mut fn backing_region(backing: SliceBacking): RegionId {
        match backing {
            SliceBacking.Static => RegionId.static_region(),
            SliceBacking.Anonymous => RegionId.unspecified(),
            SliceBacking.Parameter(index) => {
                if !self.native.in_primitive_init {
                    { let k = index; let _ = self.native.demand_param_regions.insert(k, true) }
                }
                if let present(found) = self.native.param_regions.get(index) { return *found }
                let reg = self.regions.bound(RegionScope(0u32, 0u32), b"param".to_vec())
                let rkey = reg.index
                { let k = index; let v = reg; let _ = self.native.param_regions.insert(k, v) }
                { let k = rkey; let v = index; let _ = self.native.region_params.insert(k, v) }
                reg
            },
            SliceBacking.Temporary(site) => {
                if let present(found) = self.native.temp_regions.get(site) { return *found }
                let reg = self.regions.local_region(RegionScope(0u32, 0u32))
                let rkey = reg.index
                { let k = site; let v = reg; let _ = self.native.temp_regions.insert(k, v) }
                { let k = rkey; let v = site; let _ = self.native.region_temps.insert(k, v) }
                reg
            }
        }
    }

    pub fn find_backing_region(backing: SliceBacking): RegionId? {
        match backing {
            SliceBacking.Static => present(RegionId.static_region()),
            SliceBacking.Anonymous => present(RegionId.unspecified()),
            SliceBacking.Parameter(index) => if let present(found) = self.native.param_regions.get(index) { present(*found) } else { none },
            SliceBacking.Temporary(site) => if let present(found) = self.native.temp_regions.get(site) { present(*found) } else { none }
        }
    }

    mut fn fat_pair_product(read tag_name: [u8], copy_requested: bool = true): TypeId {
        let ptr_u8 = self.pointer_type(TypeId.u8(), ParameterMode.Read)
        let tid = self.declare_product(tag_name.to_vec(), copy_requested)
        var fields = List<TypeField>()
        { let p = ptr_u8; fields.push(TypeField.named(b"data", p)) }
        fields.push(TypeField.named(b"len", TypeId.usize()))
        self.define_product(tid, take fields)
        tid
    }

    pub mut fn text_data(backing: SliceBacking): DataType {
        let reg = self.backing_region(backing)
        let rkey = reg.index
        if let present(found) = self.native.text_types.get(rkey) { return DataType.Store(*found) }
        let tid = if let SliceBacking.Anonymous = backing, !self.native.text_anon.is_unknown() {
            self.native.text_anon
        } else {
            self.fat_pair_product(b"<text>")
        }
        let tkey = tid.index
        { let k = rkey; let v = tid; let _ = self.native.text_types.insert(k, v) }
        { let k = tkey; let v = backing; let _ = self.native.text_backing_of.insert(k, v) }
        DataType.Store(tid)
    }

    pub fn find_text_data(backing: SliceBacking): DataType? {
        let present(reg) = self.find_backing_region(backing) else { return none }
        if let present(found) = self.native.text_types.get(reg.index) { present(DataType.Store(*found)) } else { none }
    }

    pub fn text_backing_of(value: DataType): SliceBacking? {
        if let DataType.Store(ty) = value, let present(found) = self.native.text_backing_of.get(ty.index) { present(*found) } else { none }
    }

    pub fn is_text_data(value: DataType): bool { self.text_backing_of(value).is_present() }

    pub mut fn mutable_bytes(backing: SliceBacking): DataType {
        let reg = self.backing_region(backing)
        let rkey = reg.index
        if let present(found) = self.native.mut_bytes_types.get(rkey) { return DataType.Store(*found) }
        let slice = self.slice_type(TypeId.u8())
        let tid = self.view_type(slice, ParameterMode.Mut, reg)
        let tkey = tid.index
        { let k = rkey; let v = tid; let _ = self.native.mut_bytes_types.insert(k, v) }
        { let k = tkey; let v = backing; let _ = self.native.mut_bytes_of.insert(k, v) }
        DataType.Store(tid)
    }

    pub fn find_mutable_bytes(backing: SliceBacking): DataType? {
        let present(reg) = self.find_backing_region(backing) else { return none }
        if let present(found) = self.native.mut_bytes_types.get(reg.index) { present(DataType.Store(*found)) } else { none }
    }

    pub fn mutable_bytes_of(value: DataType): SliceBacking? {
        if let DataType.Store(ty) = value, let present(found) = self.native.mut_bytes_of.get(ty.index) { present(*found) } else { none }
    }

    pub mut fn slice_element_type(element: SliceElement): TypeId {
        match element {
            SliceElement.Byte => TypeId.u8(),
            SliceElement.Scalar(sc) => scalar_id(sc),
            SliceElement.Product(id) => if let present(ty) = self.product_id_type(id) { ty } else { TypeId.unknown() },
            SliceElement.Enumeration(id) => if let present(ty) = self.enumeration_id_type(id) { ty } else { TypeId.unknown() },
            SliceElement.Text => self.native.text_anon,
            SliceElement.Optional(cp) => {
                let inner = self.copy_payload_type(cp)
                if inner.is_unknown() { return TypeId.unknown() }
                var comps = List<TypeId>()
                comps.push(inner)
                self.structural(AggregateKind.Optional, take comps)
            },
            SliceElement.Store(tid) => tid
        }
    }

    pub fn normalize_slice_element(element: SliceElement): SliceElement {
        if let SliceElement.Store(tid) = element {
            if let present(found) = self.slice_element_from_data(DataType.Store(tid)) {
                return found
            }
        }
        element.normalize_store()
    }

    pub mut fn tracked_slice(element: SliceElement, backing: SliceBacking): DataType {
        let normalized = self.normalize_slice_element(element)
        let reg = self.backing_region(backing)
        let key = (normalized.identity_key(), reg.index)
        if let present(found) = self.native.tracked_slices.get(key) { return DataType.Store(*found) }
        let is_u8_scalar = if let SliceElement.Scalar(Scalar.U8) = normalized { true } else { false }
        let tid = if is_u8_scalar {
            self.fat_pair_product(b"<slice_u8>")
        } else {
            let elem_tid = self.slice_element_type(normalized)
            if !elem_tid.is_unknown() {
                let slice = self.slice_type(elem_tid)
                let view = self.view_type(slice, ParameterMode.Read, reg)
                if !self.native.tracked_slice_of.contains_key(view.index) { view }
                else { self.fat_pair_product(b"<slice>") }
            } else {
                self.fat_pair_product(b"<slice>")
            }
        }
        let tkey = tid.index
        { let k = key; let v = tid; let _ = self.native.tracked_slices.insert(k, v) }
        { let k = tkey; let v = (normalized, backing); let _ = self.native.tracked_slice_of.insert(k, v) }
        DataType.Store(tid)
    }

    pub fn find_tracked_slice(element: SliceElement, backing: SliceBacking): DataType? {
        let normalized = self.normalize_slice_element(element)
        let present(reg) = self.find_backing_region(backing) else { return none }
        let key = (normalized.identity_key(), reg.index)
        if let present(found) = self.native.tracked_slices.get(key) { present(DataType.Store(*found)) } else { none }
    }

    pub fn tracked_slice_of(value: DataType): (SliceElement, SliceBacking)? {
        if let DataType.Store(ty) = value, let present(found) = self.native.tracked_slice_of.get(ty.index) { present(*found) } else { none }
    }

    pub fn slice_of(value: DataType): (SliceElement, SliceBacking)? { self.tracked_slice_of(value) }

    pub mut fn region_product(id: ProductId, backing: SliceBacking): DataType {
        let reg = self.backing_region(backing)
        let key = (id.module_index, id.index, reg.index)
        if let present(found) = self.native.region_products.get(key) { return DataType.Store(*found) }
        let tid = self.declare_product(b"<region_product>".to_vec(), true)
        let tkey = tid.index
        { let k = key; let v = tid; let _ = self.native.region_products.insert(k, v) }
        { let k = tkey; let v = (id, backing); let _ = self.native.region_product_of.insert(k, v) }
        DataType.Store(tid)
    }

    pub fn find_region_product(id: ProductId, backing: SliceBacking): DataType? {
        let present(reg) = self.find_backing_region(backing) else { return none }
        let key = (id.module_index, id.index, reg.index)
        if let present(found) = self.native.region_products.get(key) { present(DataType.Store(*found)) } else { none }
    }

    pub fn region_product_of(value: DataType): (ProductId, SliceBacking)? {
        if let DataType.Store(ty) = value, let present(found) = self.native.region_product_of.get(ty.index) { present(*found) } else { none }
    }

    pub mut fn exclusive_byte_descriptor(id: ProductId, backing: SliceBacking): DataType {
        let reg = self.backing_region(backing)
        let key = (id.module_index, id.index, reg.index)
        if let present(found) = self.native.exclusive_byte_descriptors.get(key) { return DataType.Store(*found) }
        let tid = self.fat_pair_product(b"<exclusive_bytes>", false)
        let tkey = tid.index
        { let k = key; let v = tid; let _ = self.native.exclusive_byte_descriptors.insert(k, v) }
        { let k = tkey; let v = (id, backing); let _ = self.native.exclusive_byte_descriptor_of.insert(k, v) }
        DataType.Store(tid)
    }

    pub fn find_exclusive_byte_descriptor(id: ProductId, backing: SliceBacking): DataType? {
        let present(reg) = self.find_backing_region(backing) else { return none }
        let key = (id.module_index, id.index, reg.index)
        if let present(found) = self.native.exclusive_byte_descriptors.get(key) { present(DataType.Store(*found)) } else { none }
    }

    pub fn exclusive_byte_descriptor_of(value: DataType): (ProductId, SliceBacking)? {
        if let DataType.Store(ty) = value, let present(found) = self.native.exclusive_byte_descriptor_of.get(ty.index) { present(*found) } else { none }
    }

    pub fn region_backing_of(value: DataType): SliceBacking? {
        if let present((_, backing)) = self.region_product_of(value) { return present(backing) }
        if let present((_, backing)) = self.exclusive_byte_descriptor_of(value) { return present(backing) }
        if let present(backing) = self.mutable_bytes_of(value) { return present(backing) }
        if let present(SliceBacking.Parameter(index)) = self.text_backing_of(value) { return present(SliceBacking.Parameter(index)) }
        if let present((_, backing)) = self.tracked_slice_of(value) { present(backing) } else { none }
    }

    pub fn temporary_site_of(value: DataType): u32? {
        if let present(SliceBacking.Temporary(site)) = self.region_backing_of(value) { present(site) } else { none }
    }

    pub fn region_parameter_of(value: DataType): usize? {
        if let present(SliceBacking.Parameter(index)) = self.region_backing_of(value) { present(index) } else { none }
    }

    pub fn call_backing_of(formal: DataType, actual: DataType): SliceBacking? {
        if let present(SliceBacking.Parameter(_)) = self.text_backing_of(formal) { return self.text_backing_of(actual) }
        if let present((id, _)) = self.region_product_of(formal), let present((found, backing)) = self.region_product_of(actual) {
            return if id.is(found) { present(backing) } else { none }
        }
        if let present((element, _)) = self.tracked_slice_of(formal), let present((found, backing)) = self.tracked_slice_of(actual), element.is(found) {
            return present(backing)
        }
        none
    }

    pub mut fn with_backing(formal: DataType, backing: SliceBacking): DataType? {
        if let present((id, _)) = self.region_product_of(formal) { return present(self.region_product(id, backing)) }
        if let present((element, _)) = self.tracked_slice_of(formal) { return present(self.tracked_slice(element, backing)) }
        if let present(SliceBacking.Parameter(_)) = self.text_backing_of(formal) {
            return if let SliceBacking.Temporary(_) = backing { none } else { present(self.text_data(backing)) }
        }
        none
    }

    pub fn find_with_backing(formal: DataType, backing: SliceBacking): DataType? {
        if let present((id, _)) = self.region_product_of(formal) { return self.find_region_product(id, backing) }
        if let present((element, _)) = self.tracked_slice_of(formal) { return self.find_tracked_slice(element, backing) }
        if let present(SliceBacking.Parameter(_)) = self.text_backing_of(formal) {
            return if let SliceBacking.Temporary(_) = backing { none } else { self.find_text_data(backing) }
        }
        none
    }

    pub fn is_static_bytes_data(value: DataType): bool {
        if let present((SliceElement.Byte, SliceBacking.Static)) = self.tracked_slice_of(value) { true } else { false }
    }

    pub fn is_borrowed_products_data(value: DataType): bool {
        if let present((SliceElement.Product(_), SliceBacking.Anonymous)) = self.tracked_slice_of(value) { true } else { false }
    }

    pub fn is_plain_view_data(value: DataType): bool {
        if let present((SliceElement.Byte, SliceBacking.Anonymous)) = self.tracked_slice_of(value) { return true }
        self.is_static_bytes_data(value) || self.is_borrowed_products_data(value)
    }

    pub fn is_byte_view_data(value: DataType): bool {
        if let present((SliceElement.Byte, _)) = self.tracked_slice_of(value) { true } else { false }
    }

    pub fn data_accepts(formal: DataType, actual: DataType): bool {
        if let present((element, backing)) = self.tracked_slice_of(formal), let present((found, origin)) = self.tracked_slice_of(actual) {
            return element.is(found) && backing.accepts(origin)
        }
        if let present((id, backing)) = self.region_product_of(formal), let present((found, origin)) = self.region_product_of(actual) {
            return id.is(found) && backing.accepts(origin)
        }
        if let present(backing) = self.text_backing_of(formal), let present(origin) = self.text_backing_of(actual) {
            return backing.accepts(origin)
        }
        formal.is(actual)
    }

    pub mut fn backing_view(backing: SliceBacking, element: SliceElement): DataType {
        self.tracked_slice(element, backing)
    }

    pub fn find_backing_view(backing: SliceBacking, element: SliceElement): DataType? {
        self.find_tracked_slice(element, backing)
    }

    pub mut fn backing_text_view(backing: SliceBacking): DataType? {
        if let SliceBacking.Temporary(_) = backing { none } else { present(self.text_data(backing)) }
    }

    pub fn find_backing_text_view(backing: SliceBacking): DataType? {
        if let SliceBacking.Temporary(_) = backing { none } else { self.find_text_data(backing) }
    }

    pub mut fn backing_byte_view(backing: SliceBacking, writable: bool): DataType {
        if writable { self.mutable_bytes(backing) } else { self.tracked_slice(SliceElement.Byte, backing) }
    }

    pub fn find_backing_byte_view(backing: SliceBacking, writable: bool): DataType? {
        if writable { self.find_mutable_bytes(backing) } else { self.find_tracked_slice(SliceElement.Byte, backing) }
    }

    // A product by value or through any place.
    pub fn product_or_place(value: DataType): ProductId? {
        if let present(id) = self.product_of(value) { return present(id) }
        let present((id, _)) = self.product_place(value) else { return none }
        present(id)
    }
    // An array by value or through any place.
    pub fn array_or_place(value: DataType): ScalarArray? {
        if let present(array) = self.array_of(value) { return present(array) }
        let present((array, _)) = self.array_place(value) else { return none }
        present(array)
    }
    pub fn product_or_place_opt(value: DataType?): ProductId? {
        let present(ty) = value else { return none }
        self.product_or_place(ty)
    }
    pub fn array_or_place_opt(value: DataType?): ScalarArray? {
        let present(ty) = value else { return none }
        self.array_or_place(ty)
    }
    // An enumeration by value or through a read place.
    pub fn enumeration_or_read_place(value: DataType): EnumId? {
        if let present(id) = self.enumeration_of(value) { return present(id) }
        self.read_enumeration_place(value)
    }
    pub fn mut_product_place(value: DataType): ProductId? {
        let present((id, access)) = self.product_place(value) else { return none }
        if let PointerAccess.Mut = access { present(id) } else { none }
    }

    pub fn copy_value_type(payload: CopyPayload): DataType {
        match payload {
            CopyPayload.Product(id) => self.product_data(id),
            CopyPayload.ReadProduct(id) => self.place(Pointee.Product(id), PointerAccess.Read),
            CopyPayload.Enumeration(id) => self.enumeration_data(id),
            CopyPayload.ReadEnumeration(id) => self.place(Pointee.Enumeration(id), PointerAccess.Read),
            CopyPayload.Callable(id) => self.callable_data(id),
            CopyPayload.Erased(shape) => self.erased_data(shape),
            CopyPayload.Text => self.find_text_data(SliceBacking.Anonymous).or_panic(),
            _ => payload.value_type()
        }
    }

    pub fn effect_value_type(payload: EffectPayload): DataType {
        match payload {
            EffectPayload.Value(inner) => self.copy_value_type(inner),
            EffectPayload.Optional(inner) => self.find_optional_data(inner).or_panic(),
            EffectPayload.ByteSlicePointer(access) => self.byte_slice_pointer(access),
            EffectPayload.BorrowedBytes => self.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic()
        }
    }

    pub fn copy_payload(value: DataType): CopyPayload? {
        if let present(id) = self.read_product_place(value) { return present(CopyPayload.ReadProduct(id)) }
        if let present((id, access)) = self.enumeration_place(value), let PointerAccess.Read = access { return present(CopyPayload.ReadEnumeration(id)) }
        if let present(id) = self.product_of(value) { return present(CopyPayload.Product(id)) }
        if let present(id) = self.enumeration_of(value) { return present(CopyPayload.Enumeration(id)) }
        if let present(id) = self.read_byte_product_of(value) { return present(CopyPayload.Product(id)) }
        if let present(id) = self.callable_of(value) { return present(CopyPayload.Callable(id)) }
        if let present(shape) = self.erased_of(value) { return present(CopyPayload.Erased(shape)) }
        if self.text_backing_of(value).is_present() { return present(CopyPayload.Text) }
        if self.optional_payload_of(value).is_present() { return present(CopyPayload.Store(value.id())) }
        if self.is_place(value) || self.is_thin_pointer(value) || self.is_ordering(value) ||
            self.read_atomic_of(value).is_present() || self.byte_slice_pointer_of(value).is_present() ||
            self.optional_cell_of(value).is_present() || self.is_raw_byte_pointer(value) ||
            self.array_of(value).is_present() ||
            self.outcome_of(value).is_present() || self.mutable_bytes_of(value).is_present() ||
            self.tracked_slice_of(value).is_present() || self.region_product_of(value).is_present() ||
            self.exclusive_byte_descriptor_of(value).is_present() { return none }
        value.copy_payload()
    }

    pub fn effect_payload(value: DataType): EffectPayload? {
        if let present((SliceElement.Byte, SliceBacking.Anonymous)) = self.tracked_slice_of(value) {
            return present(EffectPayload.BorrowedBytes)
        }
        if let present(access) = self.byte_slice_pointer_of(value) { return present(EffectPayload.ByteSlicePointer(access)) }
        if self.is_thin_pointer(value) { return present(EffectPayload.Value(CopyPayload.Store(value.id()))) }
        if let present(payload) = self.optional_payload_of(value) { return present(payload.as_effect(true)) }
        if let present(payload) = self.copy_payload(value) { return present(payload.as_effect()) }
        none
    }

    pub fn is_effect_success(value: DataType): bool {
        self.effect_payload(value).is_present() || value.is_scalar(Scalar.Never)
    }

    // A thin pointer or function pointer: one word a local can keep in storage.
    pub fn is_word_pointer(value: DataType): bool {
        let DataType.Store(ty) = value else { return false }
        self.is_pointer(ty) || self.is_callable_entry(ty) || self.is_raw_byte_pointer(value)
    }

    pub fn as_place(value: DataType): DataType? {
        if let present(scalar) = value.scalar() {
            return if scalar.has_scalar_storage() { present(self.place(Pointee.Scalar(scalar), PointerAccess.Mut)) } else { none }
        }
        if let present(id) = self.product_of(value) {
            return present(self.place(Pointee.Product(id), PointerAccess.Mut))
        }
        if let present(id) = self.enumeration_of(value) {
            return present(self.place(Pointee.Enumeration(id), PointerAccess.Mut))
        }
        if let present(array) = self.array_of(value) {
            return present(self.place(Pointee.Array(array), PointerAccess.Mut))
        }
        if let DataType.Store(ty) = value, self.is_array(ty),
            let present(place) = self.find_place(Pointee.Store(ty), PointerAccess.Mut) {
            return present(DataType.Store(place))
        }
        if let DataType.Store(ty) = value, self.is_word_pointer(value),
            let present(place) = self.find_place(Pointee.Store(ty), PointerAccess.Mut) {
            return present(DataType.Store(place))
        }
        none
    }

    pub fn as_read_place(value: DataType): DataType? {
        if let present(scalar) = value.scalar() {
            return if scalar.has_scalar_storage() { present(self.place(Pointee.Scalar(scalar), PointerAccess.Read)) } else { none }
        }
        if let present(id) = self.product_of(value) {
            return present(self.place(Pointee.Product(id), PointerAccess.Read))
        }
        if let present(id) = self.enumeration_of(value) {
            return present(self.place(Pointee.Enumeration(id), PointerAccess.Read))
        }
        if let present(array) = self.array_of(value) {
            return present(self.place(Pointee.Array(array), PointerAccess.Read))
        }
        if let DataType.Store(ty) = value, self.is_array(ty),
            let present(place) = self.find_place(Pointee.Store(ty), PointerAccess.Read) {
            return present(DataType.Store(place))
        }
        none
    }

    // The stored value type behind a place (the closed form's `stored_type`).
    pub fn stored_type(value: DataType): DataType? {
        let present((pointee, access)) = self.place_of(value) else { return none }
        match pointee {
            Pointee.Array(array) => self.find_array_data(array),
            Pointee.Scalar(scalar) => present(DataType.from_scalar(scalar)),
            Pointee.Product(id) => present(self.product_data(id)),
            Pointee.Enumeration(id) => present(self.enumeration_data(id)),
            Pointee.Store(ty) => if self.is_word_pointer(DataType.Store(ty)) || self.is_array(ty) { present(DataType.Store(ty)) } else { none },
            _ => none
        }
    }

    pub fn is_read_place(value: DataType): bool {
        let present((pointee, access)) = self.place_of(value) else { return false }
        if let PointerAccess.Mut = access { return false }
        match pointee {
            Pointee.Scalar(_) | Pointee.Product(_) | Pointee.Enumeration(_) | Pointee.Array(_) => true,
            Pointee.Store(ty) => self.is_array(ty),
            _ => false
        }
    }

    pub fn is_receiver_borrow(value: DataType): bool {
        if self.read_byte_product_of(value).is_present() { return true }
        self.read_product_place(value).is_present()
    }

    pub fn borrowed_field(value: DataType): DataType {
        if let present(CopyPayload.Product(id)) = self.optional_payload_of(value) { return self.optional_cell(id, PointerAccess.Mut) }
        if let present(place) = self.as_read_place(value) { place } else { value }
    }

    pub fn is_c_value(value: DataType): bool {
        if let present(pointer) = self.pointer_of(value) { return !pointer.is_scalar_pointee(Scalar.Char) }
        if self.callable_of(value).is_present() {
            let abi = self.callable(value.id()).abi.as_slice()
            return abi == b"C" || abi == b"C-unwind"
        }
        if self.product_of(value).is_present() || self.enumeration_of(value).is_present() {
            return super.store.layout.c_compatible(self, value.id())
        }
        value.is_c_value()
    }

    pub fn is_c_vararg(value: DataType): bool {
        if self.is_pointer(value.id()) || self.is_thin_pointer(value) { return true }
        value.is_c_vararg()
    }

    pub mut fn identity_named(pointee: Pointee): TypeIdentity {
        TypeIdentity.Store(self.pointee_type(pointee))
    }

    pub fn find_identity_named(pointee: Pointee): TypeIdentity? {
        if let present(tid) = self.find_pointee(pointee) { present(TypeIdentity.Store(tid)) } else { none }
    }

    pub mut fn identity_slice(pointee: Pointee): TypeIdentity {
        let elem = self.pointee_type(pointee)
        if elem.is_unknown() { TypeIdentity.unknown() } else { TypeIdentity.Store(self.slice_type(elem)) }
    }

    pub fn find_identity_slice(pointee: Pointee): TypeIdentity? {
        let present(elem) = self.find_pointee(pointee) else { return none }
        if let present(tid) = self.find_slice_type(elem) { present(TypeIdentity.Store(tid)) } else { none }
    }

    pub mut fn identity_optional(payload: CopyPayload): TypeIdentity {
        TypeIdentity.Store(self.optional_data(payload).id())
    }

    pub fn find_identity_optional(payload: CopyPayload): TypeIdentity? {
        if let present(dt) = self.find_optional_data(payload) { present(TypeIdentity.Store(dt.id())) } else { none }
    }

    pub mut fn identity_text(): TypeIdentity {
        TypeIdentity.Store(self.text_data(SliceBacking.Static).id())
    }

    pub fn find_identity_text(): TypeIdentity? {
        if let present(dt) = self.find_text_data(SliceBacking.Static) { present(TypeIdentity.Store(dt.id())) } else { none }
    }

    pub mut fn identity_erased(shape: usize): TypeIdentity {
        TypeIdentity.Store(self.register_native_erased(shape))
    }

    pub fn find_identity_erased(shape: usize): TypeIdentity? {
        if let present(found) = self.native.erasures.get(shape) { present(TypeIdentity.Store(*found)) } else { none }
    }

    pub fn identity_is_text(identity: TypeIdentity): bool {
        self.is_text_data(DataType.Store(identity.id()))
    }

    pub fn identity_erased_shape(identity: TypeIdentity): usize? {
        self.erased_of(DataType.Store(identity.id()))
    }

    pub fn identity_is_erased(identity: TypeIdentity): bool {
        let tid = identity.id()
        tid.is_unknown() || self.erased_of(DataType.Store(tid)).is_present()
    }

    pub fn identity_slice_element(identity: TypeIdentity): Pointee? {
        let tid = identity.id()
        if self.is_slice(tid) { present(self.pointee_form(self.slice(tid).element)) } else { none }
    }

    pub fn identity_optional_payload(identity: TypeIdentity): CopyPayload? {
        self.optional_payload_of(DataType.Store(identity.id()))
    }

    pub fn identity_pointee(identity: TypeIdentity): Pointee? {
        let tid = identity.id()
        if tid.is_unknown() || self.is_text_data(DataType.Store(tid)) || self.is_slice(tid) ||
            self.erased_of(DataType.Store(tid)).is_present() { return none }
        present(self.pointee_form(tid))
    }

    pub mut fn field_byte_tail(): FieldType {
        if self.native.field_byte_tail.is_unknown() {
            self.native.field_byte_tail = self.declare_product(b"<byte_tail>".to_vec(), false)
        }
        FieldType.Store(self.native.field_byte_tail)
    }

    pub fn find_field_byte_tail(): FieldType? {
        if self.native.field_byte_tail.is_unknown() { none } else { present(FieldType.Store(self.native.field_byte_tail)) }
    }

    pub fn is_byte_tail_field(field: FieldType): bool {
        if let FieldType.Store(ty) = field {
            !self.native.field_byte_tail.is_unknown() && ty.same(self.native.field_byte_tail)
        } else { false }
    }

    pub mut fn field_mutable_region_bytes(): FieldType {
        if self.native.field_mutable_region_bytes.is_unknown() {
            self.native.field_mutable_region_bytes = self.declare_product(b"<mut_region_bytes>".to_vec(), false)
        }
        FieldType.Store(self.native.field_mutable_region_bytes)
    }

    pub fn find_field_mutable_region_bytes(): FieldType? {
        if self.native.field_mutable_region_bytes.is_unknown() { none } else { present(FieldType.Store(self.native.field_mutable_region_bytes)) }
    }

    pub fn is_mutable_region_bytes_field(field: FieldType): bool {
        if let FieldType.Store(ty) = field {
            !self.native.field_mutable_region_bytes.is_unknown() && ty.same(self.native.field_mutable_region_bytes)
        } else { false }
    }

    pub mut fn field_region_product(id: ProductId, reg: usize, access: PointerAccess): FieldType {
        let tag = if let PointerAccess.Mut = access { 1u8 } else { 0u8 }
        let key = (id.module_index, id.index, reg, tag)
        if let present(found) = self.native.field_region_products.get(key) { return FieldType.Store(*found) }
        let tid = self.declare_product(b"<field_region_product>".to_vec(), false)
        let tkey = tid.index
        { let k = key; let v = tid; let _ = self.native.field_region_products.insert(k, v) }
        { let k = tkey; let v = (id, reg, access); let _ = self.native.field_region_product_of.insert(k, v) }
        FieldType.Store(tid)
    }

    pub fn find_field_region_product(id: ProductId, reg: usize, access: PointerAccess): FieldType? {
        let tag = if let PointerAccess.Mut = access { 1u8 } else { 0u8 }
        if let present(found) = self.native.field_region_products.get((id.module_index, id.index, reg, tag)) {
            present(FieldType.Store(*found))
        } else { none }
    }

    pub fn field_region_product_of(field: FieldType): (ProductId, usize, PointerAccess)? {
        if let FieldType.Store(ty) = field, let present(found) = self.native.field_region_product_of.get(ty.index) {
            present(*found)
        } else { none }
    }

    pub mut fn field_erased_mut_write(id: ProductId, reg: usize): FieldType {
        let key = (id.module_index, id.index, reg)
        if let present(found) = self.native.field_erased_mut_writes.get(key) { return FieldType.Store(*found) }
        let tid = self.declare_product(b"<erased_mut_write>".to_vec(), false)
        let tkey = tid.index
        { let k = key; let v = tid; let _ = self.native.field_erased_mut_writes.insert(k, v) }
        { let k = tkey; let v = (id, reg); let _ = self.native.field_erased_mut_write_of.insert(k, v) }
        FieldType.Store(tid)
    }

    pub fn find_field_erased_mut_write(id: ProductId, reg: usize): FieldType? {
        if let present(found) = self.native.field_erased_mut_writes.get((id.module_index, id.index, reg)) {
            present(FieldType.Store(*found))
        } else { none }
    }

    pub fn field_erased_mut_write_of(field: FieldType): (ProductId, usize)? {
        if let FieldType.Store(ty) = field, let present(found) = self.native.field_erased_mut_write_of.get(ty.index) {
            present(*found)
        } else { none }
    }

    pub mut fn field_erased_pointer(access: PointerAccess, shape: usize): FieldType {
        let tag = if let PointerAccess.Mut = access { 1u8 } else { 0u8 }
        let key = (tag, shape)
        if let present(found) = self.native.field_erased_pointers.get(key) { return FieldType.Store(*found) }
        let tid = self.declare_product(b"<erased_ptr>".to_vec(), true)
        let tkey = tid.index
        { let k = key; let v = tid; let _ = self.native.field_erased_pointers.insert(k, v) }
        { let k = tkey; let v = (access, shape); let _ = self.native.field_erased_pointer_of.insert(k, v) }
        FieldType.Store(tid)
    }

    pub fn find_field_erased_pointer(access: PointerAccess, shape: usize): FieldType? {
        let tag = if let PointerAccess.Mut = access { 1u8 } else { 0u8 }
        if let present(found) = self.native.field_erased_pointers.get((tag, shape)) {
            present(FieldType.Store(*found))
        } else { none }
    }

    pub fn field_erased_pointer_of(field: FieldType): (PointerAccess, usize)? {
        if let FieldType.Store(ty) = field, let present(found) = self.native.field_erased_pointer_of.get(ty.index) {
            present(*found)
        } else { none }
    }

    pub fn field_slice_element(pointee: Pointee): SliceElement {
        match pointee {
            Pointee.Scalar(Scalar.U8) => SliceElement.Byte,
            Pointee.Scalar(s) => SliceElement.Scalar(s),
            Pointee.Product(p) => SliceElement.Product(p),
            Pointee.Enumeration(e) => SliceElement.Enumeration(e),
            Pointee.Optional(cp) => SliceElement.Optional(cp),
            Pointee.Store(id) => SliceElement.Store(id),
            Pointee.Array(a) => SliceElement.Store(self.find_array_data(a).or_panic().id())
        }
    }

    pub mut fn field_slice(pointee: Pointee, backing: SliceBacking): FieldType {
        let elem = self.field_slice_element(pointee)
        FieldType.Store(self.tracked_slice(elem, backing).id())
    }

    pub fn find_field_slice(pointee: Pointee, backing: SliceBacking): FieldType? {
        let elem = self.field_slice_element(pointee)
        if let present(dt) = self.find_tracked_slice(elem, backing) { present(FieldType.Store(dt.id())) } else { none }
    }

    pub fn field_slice_of(field: FieldType): (Pointee, SliceBacking)? {
        let FieldType.Store(ty) = field else { return none }
        let present((se, backing)) = self.tracked_slice_of(DataType.Store(ty)) else { return none }
        let pt = match se {
            SliceElement.Byte => Pointee.Scalar(Scalar.U8),
            SliceElement.Scalar(s) => Pointee.Scalar(s),
            SliceElement.Product(p) => Pointee.Product(p),
            SliceElement.Enumeration(e) => Pointee.Enumeration(e),
            SliceElement.Optional(cp) => Pointee.Optional(cp),
            SliceElement.Store(id) => Pointee.Store(id),
            SliceElement.Text => Pointee.Store(self.native.text_anon)
        }
        present((pt, backing))
    }

    pub mut fn intern_generic_params() {
        if self.native.generic_params_interned { return }
        self.native.generic_params_interned = true
        for slot in 0usize..16usize {
            let _ = self.generic_param(slot)
            let _ = self.read_generic_param(slot)
            let _ = self.mut_generic_param(slot)
            let _ = self.optional_generic_param(slot)
            let _ = self.pointer_generic_param(PointerAccess.Read, slot)
            let _ = self.pointer_generic_param(PointerAccess.Mut, slot)
            for r in 0usize..8usize {
                let _ = self.read_slice_generic_param(slot, r)
            }
        }
    }

    pub mut fn generic_param(slot: usize): TypeId {
        if let present(found) = self.native.generic_params.get(slot) { return *found }
        var pname = List<u8>()
        pname.push(b'T')
        pname.push(b'0' + (slot % 10usize) as u8)
        let id = self.declare_parameter(take pname, false, true)
        let key = id.index
        { let k = slot; let v = id; let _ = self.native.generic_params.insert(k, v) }
        { let k = key; let v = slot; let _ = self.native.generic_param_of.insert(k, v) }
        id
    }

    pub fn find_generic_param(slot: usize): TypeId? {
        if let present(found) = self.native.generic_params.get(slot) { present(*found) } else { none }
    }

    pub fn generic_param_slot(ty: TypeId): usize? {
        if let present(found) = self.native.generic_param_of.get(ty.index) { present(*found) } else { none }
    }

    pub mut fn read_generic_param(slot: usize): TypeId {
        if let present(found) = self.native.read_generic_params.get(slot) { return *found }
        let tp = self.generic_param(slot)
        let id = self.view_type(tp, ParameterMode.Read)
        { let k = slot; let v = id; let _ = self.native.read_generic_params.insert(k, v) }
        id
    }

    pub fn find_read_generic_param(slot: usize): TypeId? {
        if let present(found) = self.native.read_generic_params.get(slot) { present(*found) } else { none }
    }

    pub fn read_generic_param_slot(ty: TypeId): usize? {
        if self.is_view(ty), let ParameterMode.Read = self.view(ty).mode {
            self.generic_param_slot(self.view(ty).payload)
        } else { none }
    }

    pub mut fn mut_generic_param(slot: usize): TypeId {
        if let present(found) = self.native.mut_generic_params.get(slot) { return *found }
        let tp = self.generic_param(slot)
        let id = self.view_type(tp, ParameterMode.Mut)
        { let k = slot; let v = id; let _ = self.native.mut_generic_params.insert(k, v) }
        id
    }

    pub fn find_mut_generic_param(slot: usize): TypeId? {
        if let present(found) = self.native.mut_generic_params.get(slot) { present(*found) } else { none }
    }

    pub fn mut_generic_param_slot(ty: TypeId): usize? {
        if self.is_view(ty), let ParameterMode.Mut = self.view(ty).mode {
            self.generic_param_slot(self.view(ty).payload)
        } else { none }
    }

    pub mut fn optional_generic_param(slot: usize): TypeId {
        if let present(found) = self.native.optional_generic_params.get(slot) { return *found }
        let tp = self.generic_param(slot)
        var comps = List<TypeId>()
        { let copied0 = tp; comps.push(copied0) }
        let id = self.structural(AggregateKind.Optional, take comps)
        { let k = slot; let v = id; let _ = self.native.optional_generic_params.insert(k, v) }
        id
    }

    pub fn find_optional_generic_param(slot: usize): TypeId? {
        if let present(found) = self.native.optional_generic_params.get(slot) { present(*found) } else { none }
    }

    pub fn optional_generic_param_slot(ty: TypeId): usize? {
        if self.is_optional(ty) && self.product(ty).components.len() == 1usize {
            self.generic_param_slot(self.product(ty).components[0usize])
        } else { none }
    }

    pub mut fn pointer_generic_param(access: PointerAccess, slot: usize): TypeId {
        let tag = if let PointerAccess.Mut = access { 1u8 } else { 0u8 }
        if let present(found) = self.native.pointer_generic_params.get((tag, slot)) { return *found }
        let tp = self.generic_param(slot)
        let id = self.pointer_type(tp, access_mode(access))
        { let k = (tag, slot); let v = id; let _ = self.native.pointer_generic_params.insert(k, v) }
        id
    }

    pub fn find_pointer_generic_param(access: PointerAccess, slot: usize): TypeId? {
        let tag = if let PointerAccess.Mut = access { 1u8 } else { 0u8 }
        if let present(found) = self.native.pointer_generic_params.get((tag, slot)) { present(*found) } else { none }
    }

    pub fn pointer_generic_param_of(ty: TypeId): (PointerAccess, usize)? {
        if self.is_pointer(ty), let present(acc) = mode_access(self.pointer(ty).mode),
            let present(slot) = self.generic_param_slot(self.pointer(ty).payload) {
            present((acc, slot))
        } else { none }
    }

    pub mut fn read_slice_generic_param(slot: usize, region_slot: usize): TypeId {
        if let present(found) = self.native.read_slice_generic_params.get((slot, region_slot)) { return *found }
        let tp = self.generic_param(slot)
        let sl = self.slice_type(tp)
        let reg = self.backing_region(SliceBacking.Parameter(region_slot))
        let id = self.view_type(sl, ParameterMode.Read, reg)
        { let k = (slot, region_slot); let v = id; let _ = self.native.read_slice_generic_params.insert(k, v) }
        id
    }

    pub fn find_read_slice_generic_param(slot: usize, region_slot: usize): TypeId? {
        if let present(found) = self.native.read_slice_generic_params.get((slot, region_slot)) { present(*found) } else { none }
    }

    pub fn read_slice_generic_param_of(ty: TypeId): (usize, usize)? {
        if self.is_view(ty), let ParameterMode.Read = self.view(ty).mode {
            let sl = self.view(ty).payload
            if self.is_slice(sl), let present(slot) = self.generic_param_slot(self.slice(sl).element),
                let present(rslot) = self.native.region_params.get(self.view(ty).lifetime.index) {
                return present((slot, *rslot))
            }
        }
        none
    }

    pub fn is_symbolic_generic_type(ty: TypeId): bool {
        self.generic_param_slot(ty).is_present() ||
        self.read_generic_param_slot(ty).is_present() ||
        self.mut_generic_param_slot(ty).is_present() ||
        self.optional_generic_param_slot(ty).is_present() ||
        self.pointer_generic_param_of(ty).is_present() ||
        self.read_slice_generic_param_of(ty).is_present()
    }

    pub mut fn seal_declared_nominals(read products: [usize], read enums: [usize]) {
        self.native.declared_product_counts = products.to_vec()
        self.native.declared_enum_counts = enums.to_vec()
    }

    pub fn is_declared_product(pid: ProductId): bool {
        pid.module_index < self.native.declared_product_counts.len() &&
        pid.index < self.native.declared_product_counts[pid.module_index]
    }

    pub fn is_declared_enum(eid: EnumId): bool {
        eid.module_index < self.native.declared_enum_counts.len() &&
        eid.index < self.native.declared_enum_counts[eid.module_index]
    }

    fn canonical_region_backing(reg: RegionId): SliceBacking? {
        if reg.is_unspecified() { return present(SliceBacking.Anonymous) }
        if reg.is_static() { return present(SliceBacking.Static) }
        if let present(idx) = self.native.region_params.get(reg.index) {
            return present(SliceBacking.Parameter(*idx))
        }
        none
    }

    pub fn push_structural_type_key(ty: TypeId, mut out: List<(usize, usize, usize)>, depth: usize = 0usize): bool {
        if depth > 32usize { return false }
        if ty.is_unknown() || ty.index < 19u32 {
            out.push((900usize, ty.index as usize, 0usize))
            return true
        }
        let dt = DataType.Store(ty)
        if let present(pid) = self.native_product(ty) {
            if !self.is_declared_product(pid) { return false }
            out.push((901usize, pid.module_index, pid.index))
            return true
        }
        if let present(eid) = self.native_enumeration(ty) {
            if !self.is_declared_enum(eid) { return false }
            out.push((902usize, eid.module_index, eid.index))
            return true
        }
        if let present((pid, backing)) = self.region_product_of(dt) {
            if !self.is_declared_product(pid) { return false }
            let present((bk0, bk1)) = canonical_backing_key(backing) else { return false }
            out.push((903usize, pid.module_index, pid.index))
            out.push((bk0, bk1, 0usize))
            return true
        }
        if let present((pid, backing)) = self.exclusive_byte_descriptor_of(dt) {
            if !self.is_declared_product(pid) { return false }
            let present((bk0, bk1)) = canonical_backing_key(backing) else { return false }
            out.push((904usize, pid.module_index, pid.index))
            out.push((bk0, bk1, 0usize))
            return true
        }
        if let present(pid) = self.read_byte_product_of(dt) {
            if !self.is_declared_product(pid) { return false }
            out.push((905usize, pid.module_index, pid.index))
            return true
        }
        if self.is_raw_byte_pointer(dt) {
            if let present(pid) = self.raw_byte_pointer_product(dt) {
                if !self.is_declared_product(pid) { return false }
                out.push((906usize, pid.module_index, pid.index))
            } else {
                out.push((907usize, 0usize, 0usize))
            }
            return true
        }
        if let present((pid, access)) = self.optional_cell_of(dt) {
            if !self.is_declared_product(pid) { return false }
            let tag = if let PointerAccess.Mut = access { 1usize } else { 0usize }
            out.push((908usize, pid.module_index, pid.index))
            out.push((tag, 0usize, 0usize))
            return true
        }
        if let present(backing) = self.text_backing_of(dt) {
            let present((bk0, bk1)) = canonical_backing_key(backing) else { return false }
            out.push((909usize, bk0, bk1))
            return true
        }
        if let present(backing) = self.mutable_bytes_of(dt) {
            let present((bk0, bk1)) = canonical_backing_key(backing) else { return false }
            out.push((910usize, bk0, bk1))
            return true
        }
        if let present(sc) = self.read_atomic_of(dt) {
            out.push((911usize, sc as usize, 0usize))
            return true
        }
        if let present(access) = self.byte_slice_pointer_of(dt) {
            let tag = if let PointerAccess.Mut = access { 1usize } else { 0usize }
            out.push((912usize, tag, 0usize))
            return true
        }
        if !self.native.ordering.is_unknown() && ty.same(self.native.ordering) {
            out.push((920usize, 0usize, 0usize))
            return true
        }
        if !self.native.va_list.is_unknown() && ty.same(self.native.va_list) {
            out.push((921usize, 0usize, 0usize))
            return true
        }
        if self.is_view(ty) {
            let v = self.view(ty)
            let present(backing) = self.canonical_region_backing(v.lifetime) else { return false }
            let present((bk0, bk1)) = canonical_backing_key(backing) else { return false }
            out.push((913usize, v.mode.ordinal() as usize, bk0))
            out.push((bk1, 0usize, 0usize))
            return self.push_structural_type_key(v.payload, mut out, depth + 1usize)
        }
        if self.is_pointer(ty) {
            let p = self.pointer(ty)
            out.push((914usize, p.mode.ordinal() as usize, 0usize))
            return self.push_structural_type_key(p.payload, mut out, depth + 1usize)
        }
        if self.is_slice(ty) {
            let elem = self.slice(ty).element
            out.push((915usize, 0usize, 0usize))
            return self.push_structural_type_key(elem, mut out, depth + 1usize)
        }
        if let present((elem, count)) = self.array_parts(ty) {
            out.push((916usize, count as usize, 0usize))
            return self.push_structural_type_key(elem, mut out, depth + 1usize)
        }
        if self.is_optional(ty) {
            let comps = read self.product(ty).components
            if comps.is_empty() { return false }
            let inner = comps[0usize]
            out.push((917usize, 0usize, 0usize))
            return self.push_structural_type_key(inner, mut out, depth + 1usize)
        }
        if self.is_outcome(ty) {
            let comps = read self.product(ty).components
            if comps.len() < 2usize { return false }
            let c0 = comps[0usize]
            let c1 = comps[1usize]
            out.push((918usize, 0usize, 0usize))
            if !self.push_structural_type_key(c0, mut out, depth + 1usize) { return false }
            return self.push_structural_type_key(c1, mut out, depth + 1usize)
        }
        if self.is_tuple(ty) {
            let comps = read self.product(ty).components
            out.push((919usize, comps.len(), 0usize))
            for idx in 0usize..comps.len() {
                if !self.push_structural_type_key(comps[idx], mut out, depth + 1usize) { return false }
            }
            return true
        }
        false
    }

    pub fn can_canonicalize_type(ty: TypeId): bool {
        var scratch = List<(usize, usize, usize)>()
        self.push_structural_type_key(ty, mut scratch, 0usize)
    }

    pub mut fn remap_type_from(read other: TypeStore, ty: TypeId, depth: usize = 0usize): TypeId? {
        if depth > 32usize { return none }
        if ty.is_unknown() || ty.index < 19u32 { return present(ty) }
        let dt = DataType.Store(ty)
        if let present(pid) = other.native_product(ty) {
            if !other.is_declared_product(pid) || !self.is_declared_product(pid) { return none }
            return self.product_id_type(pid)
        }
        if let present(eid) = other.native_enumeration(ty) {
            if !other.is_declared_enum(eid) || !self.is_declared_enum(eid) { return none }
            return self.enumeration_id_type(eid)
        }
        if let present((pid, backing)) = other.region_product_of(dt) {
            if !other.is_declared_product(pid) || !self.is_declared_product(pid) { return none }
            let present(_) = canonical_backing_key(backing) else { return none }
            if self.product_id_type(pid).is_none() { return none }
            return present(self.region_product(pid, backing).id())
        }
        if let present((pid, backing)) = other.exclusive_byte_descriptor_of(dt) {
            if !other.is_declared_product(pid) || !self.is_declared_product(pid) { return none }
            let present(_) = canonical_backing_key(backing) else { return none }
            if self.product_id_type(pid).is_none() { return none }
            return present(self.exclusive_byte_descriptor(pid, backing).id())
        }
        if let present(pid) = other.read_byte_product_of(dt) {
            if !other.is_declared_product(pid) || !self.is_declared_product(pid) { return none }
            if !self.native.read_byte_products.contains_key((pid.module_index, pid.index)) { return none }
            return present(self.read_byte_product(pid).id())
        }
        if other.is_raw_byte_pointer(dt) {
            if let present(pid) = other.raw_byte_pointer_product(dt) {
                if !other.is_declared_product(pid) || !self.is_declared_product(pid) { return none }
                if !self.native.raw_byte_products.contains_key((pid.module_index, pid.index)) { return none }
                return present(self.raw_byte_pointer(present(pid)).id())
            }
            if self.native.raw_byte_none.is_unknown() { return none }
            return present(self.raw_byte_pointer(none).id())
        }
        if let present((pid, access)) = other.optional_cell_of(dt) {
            if !other.is_declared_product(pid) || !self.is_declared_product(pid) { return none }
            let tag = if let PointerAccess.Mut = access { 1u8 } else { 0u8 }
            if !self.native.optional_cells.contains_key((pid.module_index, pid.index, tag)) { return none }
            return present(self.optional_cell(pid, access).id())
        }
        if let present(backing) = other.text_backing_of(dt) {
            let present(_) = canonical_backing_key(backing) else { return none }
            return present(self.text_data(backing).id())
        }
        if let present(backing) = other.mutable_bytes_of(dt) {
            let present(_) = canonical_backing_key(backing) else { return none }
            return present(self.mutable_bytes(backing).id())
        }
        if let present(sc) = other.read_atomic_of(dt) {
            if !self.native.atomic_reads.contains_key(sc as usize) { return none }
            return present(self.read_atomic_pointer(sc).id())
        }
        if let present(access) = other.byte_slice_pointer_of(dt) {
            let found = if let PointerAccess.Mut = access { self.native.byte_slice_mut } else { self.native.byte_slice_read }
            if found.is_unknown() { return none }
            return present(found)
        }
        if !other.native.ordering.is_unknown() && ty.same(other.native.ordering) {
            if self.native.ordering.is_unknown() { return none }
            return present(self.native.ordering)
        }
        if !other.native.va_list.is_unknown() && ty.same(other.native.va_list) {
            if self.native.va_list.is_unknown() { return none }
            return present(self.native.va_list)
        }
        if other.is_view(ty) {
            let v = other.view(ty)
            let present(backing) = other.canonical_region_backing(v.lifetime) else { return none }
            let present(_) = canonical_backing_key(backing) else { return none }
            let present(np) = self.remap_type_from(other, v.payload, depth + 1usize) else { return none }
            let nr = self.backing_region(backing)
            return present(self.view_type(np, v.mode, nr))
        }
        if other.is_pointer(ty) {
            let p = other.pointer(ty)
            let present(np) = self.remap_type_from(other, p.payload, depth + 1usize) else { return none }
            return present(self.pointer_type(np, p.mode))
        }
        if other.is_slice(ty) {
            let elem = other.slice(ty).element
            let present(ne) = self.remap_type_from(other, elem, depth + 1usize) else { return none }
            return present(self.slice_type(ne))
        }
        if let present((elem, count)) = other.array_parts(ty) {
            let present(ne) = self.remap_type_from(other, elem, depth + 1usize) else { return none }
            var comps = List<TypeId>()
            { let copied0 = ne; comps.push(copied0) }
            return present(self.structural(AggregateKind.Array, take comps, count as u32))
        }
        if other.is_optional(ty) {
            let comps = read other.product(ty).components
            if comps.is_empty() { return none }
            let present(ni) = self.remap_type_from(other, comps[0usize], depth + 1usize) else { return none }
            var ncomps = List<TypeId>()
            { let copied0 = ni; ncomps.push(copied0) }
            return present(self.structural(AggregateKind.Optional, take ncomps))
        }
        if other.is_outcome(ty) {
            let comps = read other.product(ty).components
            if comps.len() < 2usize { return none }
            let present(n0) = self.remap_type_from(other, comps[0usize], depth + 1usize) else { return none }
            let present(n1) = self.remap_type_from(other, comps[1usize], depth + 1usize) else { return none }
            var ncomps = List<TypeId>()
            { let copied0 = n0; ncomps.push(copied0) }
            { let copied1 = n1; ncomps.push(copied1) }
            return present(self.structural(AggregateKind.Outcome, take ncomps))
        }
        if other.is_tuple(ty) {
            let comps = read other.product(ty).components
            var ncomps = List<TypeId>()
            for idx in 0usize..comps.len() {
                let present(nc) = self.remap_type_from(other, comps[idx], depth + 1usize) else { return none }
                { let copied0 = nc; ncomps.push(copied0) }
            }
            return present(self.structural(AggregateKind.Tuple, take ncomps))
        }
        none
    }
}

fn canonical_backing_key(backing: SliceBacking): (usize, usize)? {
    match backing {
        SliceBacking.Static => present((1usize, 0usize)),
        SliceBacking.Anonymous => present((2usize, 0usize)),
        SliceBacking.Parameter(idx) => present((3usize, idx)),
        SliceBacking.Temporary(_) => none
    }
}
