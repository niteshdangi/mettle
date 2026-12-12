// Bridge between the native nominal ids (ProductId, EnumId, Scalar) and TypeStore ids, and the
// store forms of borrowed places (views) and thin pointers. Places are `read T`/`mut T` views and
// thin pointers are `ptr<read T>`/`ptr<mut T>` store pointers, as in the seed's TypeStore.
import alloc.hash_map.Map
import alloc.vec.List
import super.{ CopyPayload, DataType, EffectPayload, EnumId, FieldType, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, ScalarArray, SliceElement, ThinPointer }
pub import super.{ id_scalar, scalar_id }
import super.store.records.{ AggregateKind, BUILTIN_TYPE_COUNT, CallableType, ParameterMode, TypeField, TypeId }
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
}

extend NativeNominals {
    pub static fn new(): NativeNominals {
        NativeNominals(Map<(usize, usize), TypeId>(), Map<(usize, usize), TypeId>(), Map<u32, ProductId>(), Map<u32, EnumId>(),
            TypeId.unknown(), Map<usize, TypeId>(), Map<u32, Scalar>(), TypeId.unknown(), TypeId.unknown(),
            Map<usize, TypeId>(), Map<u32, usize>(), Map<usize, TypeId>(), Map<u32, usize>(),
            Map<(usize, usize), TypeId>(), Map<u32, ProductId>(),
            Map<(usize, usize, u8), TypeId>(), Map<u32, (ProductId, PointerAccess)>(),
            TypeId.unknown(), Map<(usize, usize), TypeId>(), Map<u32, ProductId>(),
            TypeId.unknown(), Map<((usize, usize, usize), (usize, usize, usize)), TypeId>(), Map<u32, OutcomeType>())
    }
}

extend TypeStore {
    pub mut fn register_native_product(id: ProductId, ty: TypeId) {
        let key = ty.index
        let _ = self.native.products.insert((id.module_index, id.index), ty)
        if !self.native.product_of.contains_key(key) { let _ = self.native.product_of.insert(key, id) }
    }

    pub mut fn register_native_enumeration(id: EnumId, ty: TypeId) {
        let key = ty.index
        let _ = self.native.enumerations.insert((id.module_index, id.index), ty)
        if !self.native.enumeration_of.contains_key(key) { let _ = self.native.enumeration_of.insert(key, id) }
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
        if self.native.read_atomic_of.contains_key(ty.index) || self.native.optional_cell_of.contains_key(ty.index) { return none }
        let present((payload, mode)) = self.view_parts(ty) else { return none }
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
        if self.is_slice(view.payload) || self.is_erased(view.payload) { return none }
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
        }
        for n in [1usize, 2usize, 4usize, 8usize, 16usize] {
            let _ = self.array_data(ScalarArray(Scalar.U8, n))
        }
        var payloads = List<TypeId>()
        for index in 1u32..19u32 {
            payloads.push(TypeId(index))
            if let present(sc) = id_scalar(TypeId(index)), sc.has_scalar_storage() || sc.is(Scalar.Unit) {
                var ocomps = List<TypeId>()
                ocomps.push(TypeId(index))
                let _ = self.structural(AggregateKind.Optional, take ocomps)
            }
        }
        let stored = self.entries.len()
        for index in 0usize..stored {
            let ty = self.type_at(index)
            if self.native_product(ty).is_present() || self.native_enumeration(ty).is_present() || self.is_array(ty) ||
                self.is_optional(ty) || self.is_product(ty) || self.is_pointer(ty) || self.is_slice(ty) || self.is_erased(ty) {
                { let copied0 = ty; payloads.push(copied0) }
            }
            if self.native_enumeration(ty).is_present() {
                var ecomps = List<TypeId>()
                { let copied0 = ty; ecomps.push(copied0) }
                let _ = self.structural(AggregateKind.Optional, take ecomps)
                let erview = self.view_type(ty, ParameterMode.Read)
                var ercomps = List<TypeId>()
                { let copied0 = erview; ercomps.push(copied0) }
                let _ = self.structural(AggregateKind.Optional, take ercomps)
            }
            if let present(id) = self.native_product(ty) {
                let pkey = (id.module_index, id.index)
                if !self.native.read_byte_products.contains_key(pkey) {
                    let rb = self.declare_product(b"<read_bytes>".to_vec(), true)
                    var rfields = List<TypeField>()
                    { let copied0 = ptr_u8; rfields.push(TypeField.named(b"data", copied0)) }
                    rfields.push(TypeField.named(b"len", TypeId.usize()))
                    self.define_product(rb, take rfields)
                    let rkey = rb.index
                    { let k = pkey; let v = rb; let _ = self.native.read_byte_products.insert(k, v) }
                    { let k = rkey; let v = id; let _ = self.native.read_byte_product_of.insert(k, v) }
                }
                if !self.native.raw_byte_products.contains_key(pkey) {
                    let raw = self.declare_product(b"<raw_bytes>".to_vec(), true)
                    var bfields = List<TypeField>()
                    { let copied0 = ptr_u8; bfields.push(TypeField.named(b"data", copied0)) }
                    bfields.push(TypeField.named(b"len", TypeId.usize()))
                    self.define_product(raw, take bfields)
                    let bkey = raw.index
                    { let k = pkey; let v = raw; let _ = self.native.raw_byte_products.insert(k, v) }
                    { let k = bkey; let v = id; let _ = self.native.raw_byte_product_of.insert(k, v) }
                }
                if !self.native.optional_cells.contains_key((id.module_index, id.index, 0u8)) {
                    var comps = List<TypeId>()
                    { let copied0 = ty; comps.push(copied0) }
                    let opt = self.structural(AggregateKind.Optional, take comps)
                    let rview = self.view_type(opt, ParameterMode.Read)
                    let mview = self.view_type(opt, ParameterMode.Mut)
                    let rkey = rview.index
                    let mkey = mview.index
                    { let k = (id.module_index, id.index, 0u8); let v = rview; let _ = self.native.optional_cells.insert(k, v) }
                    { let k = (id.module_index, id.index, 1u8); let v = mview; let _ = self.native.optional_cells.insert(k, v) }
                    { let k = rkey; let v = (id, PointerAccess.Read); let _ = self.native.optional_cell_of.insert(k, v) }
                    { let k = mkey; let v = (id, PointerAccess.Mut); let _ = self.native.optional_cell_of.insert(k, v) }
                }
                let prod_rview = self.view_type(ty, ParameterMode.Read)
                var rpcomps = List<TypeId>()
                { let copied0 = prod_rview; rpcomps.push(copied0) }
                let _ = self.structural(AggregateKind.Optional, take rpcomps)
            }
        }
        for payload in payloads.as_slice() {
            let _ = self.view_type(payload, ParameterMode.Read)
            let _ = self.view_type(payload, ParameterMode.Mut)
            let _ = self.pointer_type(payload, ParameterMode.Read)
            let _ = self.pointer_type(payload, ParameterMode.Mut)
        }
        self.sync_lookup()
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

    pub fn slice_element_from_data(ty: DataType): SliceElement? {
        if let present(id) = self.product_of(ty) { return present(SliceElement.Product(id)) }
        if let present(id) = self.enumeration_of(ty) { return present(SliceElement.Enumeration(id)) }
        if let present(payload) = self.optional_payload_of(ty) { return present(SliceElement.Optional(payload)) }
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
            _ => element.value_type()
        }
    }

    pub fn slice_element_of(ty: DataType): DataType? {
        if let DataType.MutableBytes(_) = ty { return present(DataType.from_scalar(Scalar.U8)) }
        if let present((element, _)) = ty.slice() { present(self.slice_element_value_type(element)) } else { none }
    }

    pub fn ordering_data(): DataType {
        if self.native.ordering.is_unknown() { panic("ordering type was not interned") }
        DataType.Store(self.native.ordering)
    }

    pub fn is_ordering(value: DataType): bool {
        if let DataType.Store(ty) = value { !self.native.ordering.is_unknown() && ty.same(self.native.ordering) } else { false }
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

    pub fn read_byte_product_of(value: DataType): ProductId? {
        if let DataType.Store(ty) = value, let present(found) = self.native.read_byte_product_of.get(ty.index) { present(*found) } else { none }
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
        DataType.Store(self.array_type(scalar_id(array.element), count))
    }

    pub fn find_array_data(array: ScalarArray): DataType? {
        let elem = scalar_id(array.element)
        let elem_idx = elem.index
        let want = array.count as u64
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
            _ => payload.value_type()
        }
    }

    pub fn effect_value_type(payload: EffectPayload): DataType {
        match payload {
            EffectPayload.Value(inner) => self.copy_value_type(inner),
            EffectPayload.Optional(inner) => self.find_optional_data(inner).or_panic(),
            EffectPayload.ByteSlicePointer(access) => self.byte_slice_pointer(access),
            _ => payload.value_type()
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
        if self.is_place(value) || self.is_thin_pointer(value) || self.is_ordering(value) ||
            self.read_atomic_of(value).is_present() || self.byte_slice_pointer_of(value).is_present() ||
            self.optional_cell_of(value).is_present() || self.is_raw_byte_pointer(value) ||
            self.array_of(value).is_present() || self.optional_payload_of(value).is_present() ||
            self.outcome_of(value).is_present() { return none }
        value.copy_payload()
    }

    pub fn effect_payload(value: DataType): EffectPayload? {
        if let present(access) = self.byte_slice_pointer_of(value) { return present(EffectPayload.ByteSlicePointer(access)) }
        if let present(payload) = self.optional_payload_of(value) { return present(payload.as_effect(true)) }
        if self.is_place(value) {
            return if let present(payload) = self.copy_payload(value) { present(payload.as_effect()) } else { none }
        }
        value.effect_payload()
    }

    pub fn is_effect_success(value: DataType): bool {
        self.effect_payload(value).is_present() || value.is_scalar(Scalar.Never)
    }

    pub fn as_place(value: DataType): DataType? {
        if let present(scalar) = value.scalar() {
            return if scalar.has_scalar_storage() { present(self.place(Pointee.Scalar(scalar), PointerAccess.Mut)) } else { none }
        }
        if let present(id) = self.product_of(value) {
            return present(self.place(Pointee.Product(id), PointerAccess.Mut))
        }
        if let present(array) = self.array_of(value) {
            return present(self.place(Pointee.Array(array), PointerAccess.Mut))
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
        none
    }

    // The stored value type behind a place (the closed form's `stored_type`).
    pub fn stored_type(value: DataType): DataType? {
        let present((pointee, access)) = self.place_of(value) else { return none }
        match pointee {
            Pointee.Array(array) => self.find_array_data(array),
            Pointee.Scalar(scalar) => present(DataType.from_scalar(scalar)),
            Pointee.Product(id) => present(self.product_data(id)),
            Pointee.Enumeration(id) => if let PointerAccess.Read = access { present(self.enumeration_data(id)) } else { none },
            _ => none
        }
    }

    pub fn is_read_place(value: DataType): bool {
        let present((pointee, access)) = self.place_of(value) else { return false }
        if let PointerAccess.Mut = access { return false }
        match pointee { Pointee.Scalar(_) | Pointee.Product(_) | Pointee.Enumeration(_) | Pointee.Array(_) => true, _ => false }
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
        value.is_c_value()
    }

    pub fn is_c_vararg(value: DataType): bool {
        if self.is_thin_pointer(value) { return true }
        value.is_c_vararg()
    }
}
