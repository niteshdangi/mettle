// Bridge between the native nominal ids (ProductId, EnumId, Scalar) and TypeStore ids, and the
// store forms of borrowed places (views) and thin pointers. Places are `read T`/`mut T` views and
// thin pointers are `ptr<read T>`/`ptr<mut T>` store pointers, as in the seed's TypeStore.
import alloc.hash_map.Map
import alloc.vec.List
import super.{ CopyPayload, DataType, EffectPayload, EnumId, FieldType, Pointee, PointerAccess, ProductId, Scalar, ScalarArray, SliceElement, ThinPointer }
pub import super.{ id_scalar, scalar_id }
import super.store.records.{ AggregateKind, BUILTIN_TYPE_COUNT, ParameterMode, TypeId }
import super.store.store.{ EntryKind, TypeStore, entry_ordinal }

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
}

extend NativeNominals {
    pub static fn new(): NativeNominals {
        NativeNominals(Map<(usize, usize), TypeId>(), Map<(usize, usize), TypeId>(), Map<u32, ProductId>(), Map<u32, EnumId>(),
            TypeId.unknown(), Map<usize, TypeId>(), Map<u32, Scalar>(), TypeId.unknown(), TypeId.unknown())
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
            CopyPayload.Store(ty) => ty,
            _ => TypeId.unknown()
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
            if let present(scalar) = id_scalar(payload) { return Pointee.Optional(CopyPayload.Scalar(scalar)) }
            if let present(id) = self.native_product(payload) { return Pointee.Optional(CopyPayload.Product(id)) }
            if let present(id) = self.native_enumeration(payload) { return Pointee.Optional(CopyPayload.Enumeration(id)) }
            if let present((inner, mode)) = self.view_parts(payload), let ParameterMode.Read = mode {
                if let present(id) = self.native_product(inner) { return Pointee.Optional(CopyPayload.ReadProduct(id)) }
                if let present(id) = self.native_enumeration(inner) { return Pointee.Optional(CopyPayload.ReadEnumeration(id)) }
            }
            return Pointee.Optional(CopyPayload.Store(payload))
        }
        Pointee.Store(ty)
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

    pub fn place_parts(ty: TypeId): (Pointee, PointerAccess)? {
        if self.native.read_atomic_of.contains_key(ty.index) { return none }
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
        var payloads = List<TypeId>()
        for index in 1u32..19u32 { payloads.push(TypeId(index)) }
        let stored = self.entries.len()
        for index in 0usize..stored {
            let ty = self.type_at(index)
            if self.native_product(ty).is_present() || self.native_enumeration(ty).is_present() || self.is_array(ty) ||
                self.is_optional(ty) || self.is_product(ty) || self.is_pointer(ty) || self.is_slice(ty) || self.is_erased(ty) {
                payloads.push(ty)
            }
        }
        for payload in payloads.as_slice() {
            let _ = self.view_type(payload, ParameterMode.Read)
            let _ = self.view_type(payload, ParameterMode.Mut)
            let _ = self.pointer_type(payload, ParameterMode.Read)
            let _ = self.pointer_type(payload, ParameterMode.Mut)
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
        SliceElement.from_data(ty)
    }

    pub fn pointee_value_type(pointee: Pointee): DataType {
        match pointee {
            Pointee.Product(id) => self.product_data(id),
            Pointee.Enumeration(id) => self.enumeration_data(id),
            _ => pointee.value_type()
        }
    }

    pub fn slice_element_value_type(element: SliceElement): DataType {
        match element {
            SliceElement.Product(id) => self.product_data(id),
            SliceElement.Enumeration(id) => self.enumeration_data(id),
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

    // A product by value or through any place.
    pub fn product_or_place(value: DataType): ProductId? {
        if let present(id) = self.product_of(value) { return present(id) }
        let present((id, _)) = self.product_place(value) else { return none }
        present(id)
    }
    // An array by value or through any place.
    pub fn array_or_place(value: DataType): ScalarArray? {
        if let DataType.Array(array) = value { return present(array) }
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
            _ => payload.value_type()
        }
    }

    pub fn effect_value_type(payload: EffectPayload): DataType {
        match payload {
            EffectPayload.Value(inner) => self.copy_value_type(inner),
            EffectPayload.ByteSlicePointer(access) => self.byte_slice_pointer(access),
            _ => payload.value_type()
        }
    }

    pub fn copy_payload(value: DataType): CopyPayload? {
        if let present(id) = self.read_product_place(value) { return present(CopyPayload.ReadProduct(id)) }
        if let present((id, access)) = self.enumeration_place(value), let PointerAccess.Read = access { return present(CopyPayload.ReadEnumeration(id)) }
        if let present(id) = self.product_of(value) { return present(CopyPayload.Product(id)) }
        if let present(id) = self.enumeration_of(value) { return present(CopyPayload.Enumeration(id)) }
        if self.is_place(value) || self.is_thin_pointer(value) || self.is_ordering(value) ||
            self.read_atomic_of(value).is_present() || self.byte_slice_pointer_of(value).is_present() { return none }
        value.copy_payload()
    }

    pub fn effect_payload(value: DataType): EffectPayload? {
        if let present(access) = self.byte_slice_pointer_of(value) { return present(EffectPayload.ByteSlicePointer(access)) }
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
        match value {
            DataType.Array(array) => present(self.place(Pointee.Array(array), PointerAccess.Mut)),
            _ => none
        }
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
        match value {
            DataType.Array(array) => present(self.place(Pointee.Array(array), PointerAccess.Read)),
            _ => none
        }
    }

    // The stored value type behind a place (the closed form's `stored_type`).
    pub fn stored_type(value: DataType): DataType? {
        let present((pointee, access)) = self.place_of(value) else { return none }
        match pointee {
            Pointee.Array(array) => present(DataType.Array(array)),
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
        if let DataType.ReadByteProduct(_) = value { return true }
        self.read_product_place(value).is_present()
    }

    pub fn borrowed_field(value: DataType): DataType {
        if let DataType.Optional(CopyPayload.Product(id)) = value { return DataType.OptionalCell(id, PointerAccess.Mut) }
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
