import alloc.vec.List
pub module store;
pub module native;
pub import store.records.TypeId
pub import store.store.TypeStore

pub copy enum Scalar { Unit, Bool, I32, U8, U32, U64, Usize, I8, I16, I64, Isize, U16, Never, U128, I128, Char, F32, F64 }

pub fn scalar_id(scalar: Scalar): TypeId {
    match scalar {
        Scalar.I32 => TypeId(1u32), Scalar.Bool => TypeId(2u32), Scalar.Unit => TypeId(3u32), Scalar.Never => TypeId(4u32),
        Scalar.Char => TypeId(5u32), Scalar.U8 => TypeId(6u32), Scalar.I8 => TypeId(7u32), Scalar.I16 => TypeId(8u32),
        Scalar.I64 => TypeId(9u32), Scalar.I128 => TypeId(10u32), Scalar.Isize => TypeId(11u32), Scalar.U16 => TypeId(12u32),
        Scalar.U32 => TypeId(13u32), Scalar.U64 => TypeId(14u32), Scalar.U128 => TypeId(15u32), Scalar.Usize => TypeId(16u32),
        Scalar.F32 => TypeId(17u32), Scalar.F64 => TypeId(18u32)
    }
}

pub fn id_scalar(ty: TypeId): Scalar? {
    match ty.index {
        1u32 => present(Scalar.I32), 2u32 => present(Scalar.Bool), 3u32 => present(Scalar.Unit), 4u32 => present(Scalar.Never),
        5u32 => present(Scalar.Char), 6u32 => present(Scalar.U8), 7u32 => present(Scalar.I8), 8u32 => present(Scalar.I16),
        9u32 => present(Scalar.I64), 10u32 => present(Scalar.I128), 11u32 => present(Scalar.Isize), 12u32 => present(Scalar.U16),
        13u32 => present(Scalar.U32), 14u32 => present(Scalar.U64), 15u32 => present(Scalar.U128), 16u32 => present(Scalar.Usize),
        17u32 => present(Scalar.F32), 18u32 => present(Scalar.F64),
        _ => none
    }
}

pub copy enum AssemblyOperand { Input(usize), Output(usize) }
pub copy enum AssemblyPiece { Byte(u8), Operand(AssemblyOperand, u8) }
pub copy enum AssemblyRegister { General, Vector }
extend AssemblyRegister {
    pub fn accepts(scalar: Scalar): bool {
        let width = scalar.integer_width()
        width == 32u32 || (self.is_vector() && width == 128u32)
    }

    pub fn accepts_modifier(modifier: u8): bool {
        modifier == 0u8 || match self {
            AssemblyRegister.General => modifier == b'e',
            AssemblyRegister.Vector => modifier == b'x'
        }
    }

    pub fn is_vector(): bool {
        match self { AssemblyRegister.Vector => true, AssemblyRegister.General => false }
    }
}
pub copy type AssemblyOptions {
    pub pure: bool
    pub nomem: bool
    pub nostack: bool
    pub preserves_flags: bool
}
pub copy enum InlineHint { Default, Hint, Always, Never }

pub type CSymbol { pub name: List<u8>; pub variadic: bool }

extend CSymbol {
    pub fn duplicate(): CSymbol { CSymbol(self.name.as_slice().to_vec(), self.variadic) }
}

pub fn hosted_c_symbol(read name: [u8]): bool {
    let bytes = read name[..]
    if bytes.is_empty() || bytes == b"main" || bytes == b"mettle_rt_main" || bytes == b"mettle_rt_panic" {
        return false
    }
    for index in 0usize..name.len() {
        let byte = name[index]
        if !(byte == b'_' || (byte >= b'a' && byte <= b'z') || (byte >= b'A' && byte <= b'Z') ||
            (index != 0usize && byte >= b'0' && byte <= b'9')) { return false }
    }
    true
}

pub fn same_c_signature(left: DataType, read left_parameters: [DataType],
    right: DataType, read right_parameters: [DataType]): bool {
    if !left.is(right) || left_parameters.len() != right_parameters.len() { return false }
    for index in 0usize..left_parameters.len() {
        if !left_parameters[index].is(right_parameters[index]) { return false }
    }
    true
}

extend Scalar {
    pub fn integer_width(): u32 {
        match self {
            Scalar.I32 | Scalar.U32 => 32u32,
            Scalar.I8 | Scalar.U8 => 8u32,
            Scalar.I16 | Scalar.U16 => 16u32,
            Scalar.I64 | Scalar.Isize | Scalar.U64 | Scalar.Usize => 64u32,
            Scalar.I128 | Scalar.U128 => 128u32,
            Scalar.Unit | Scalar.Bool | Scalar.Never | Scalar.Char | Scalar.F32 | Scalar.F64 => 0u32
        }
    }

    pub fn is_float(): bool {
        match self {
            Scalar.F32 | Scalar.F64 => true,
            _ => false
        }
    }

    pub fn float_width(): u32 {
        match self {
            Scalar.F32 => 32u32,
            Scalar.F64 => 64u32,
            _ => 0u32
        }
    }

    pub fn is_signed(): bool {
        match self {
            Scalar.I8 | Scalar.I16 | Scalar.I32 | Scalar.I64 | Scalar.Isize | Scalar.I128 => true,
            _ => false
        }
    }

    pub fn integer_mask(): u128 {
        let width = self.integer_width()
        if width == 0u32 { return 0u128 }
        0xffffffffffffffffffffffffffffffffu128 >> (128u32 - width)
    }

    pub fn has_scalar_storage(): bool {
        self.is(Scalar.Bool) || self.is(Scalar.Char) || self.integer_width() != 0u32 || self.is_float()
    }

    pub fn casts_to(target: Scalar): bool {
        if target.is(Scalar.Char) { return self.is(Scalar.U8) }
        if self.is_float() || target.is_float() {
            return (self.is_float() || self.integer_width() != 0u32) &&
                (target.is_float() || target.integer_width() != 0u32)
        }
        target.integer_width() != 0u32 && (self.is(Scalar.Bool) || self.is(Scalar.Char) || self.integer_width() != 0u32)
    }

    pub fn numeric_storage_width(): u32 {
        if self.is(Scalar.Char) { 32u32 }
        else if self.is_float() { self.float_width() }
        else { self.integer_width() }
    }
}

extend Scalar {
    pub fn is(other: Scalar): bool { (self as u32) == (other as u32) }

    pub fn spelling(): read Text from static {
        match self {
            Scalar.Unit => "Unit",
            Scalar.Bool => "bool",
            Scalar.I8 => "i8",
            Scalar.I16 => "i16",
            Scalar.I32 => "i32",
            Scalar.I64 => "i64",
            Scalar.I128 => "i128",
            Scalar.Isize => "isize",
            Scalar.U8 => "u8",
            Scalar.U16 => "u16",
            Scalar.U32 => "u32",
            Scalar.U64 => "u64",
            Scalar.U128 => "u128",
            Scalar.Usize => "usize",
            Scalar.Char => "char",
            Scalar.F32 => "f32",
            Scalar.F64 => "f64",
            Scalar.Never => "Never"
        }
    }
}

pub copy enum PointerAccess { Read, Mut }

pub copy enum AtomicOrdering { Relaxed, Release, Acquire, AcqRel, SeqCst }
pub copy enum StaticInitializer { Scalar(Scalar, u128), MutableScalar(Scalar, u128), AtomicNull(Scalar), EmptyOptionalCell(ProductId) }

pub copy type ProductId { pub module_index: usize; pub index: usize }

extend ProductId {
    pub fn is(other: ProductId): bool { self.module_index == other.module_index && self.index == other.index }
}

pub copy type ThinPointer { pub access: PointerAccess; pub pointee: Pointee }

extend ThinPointer {
    pub fn is(other: ThinPointer): bool {
        if self.access as u32 != other.access as u32 { return false }
        self.pointee.identity_key() == other.pointee.identity_key()
    }

    pub fn scalar(): Scalar? {
        if let Pointee.Scalar(scalar) = self.pointee { present(scalar) } else { none }
    }

    pub fn is_scalar_pointee(expected: Scalar): bool {
        if let present(scalar) = self.scalar() { scalar.is(expected) } else { false }
    }
}

pub type CallableSignature {
    pub parameters: alloc.vec.List<DataType>
    pub result: Scalar
    pub error: CopyPayload?
    pub outcome: OutcomeType?
    pub unsafe_call: bool
}

pub copy enum SliceElement { Byte, Product(ProductId), Scalar(Scalar), Enumeration(EnumId), Optional(CopyPayload), Text, Store(TypeId) }
extend SliceElement {
    pub static fn from_pointee(pointee: Pointee): SliceElement? {
        match pointee {
            Pointee.Scalar(Scalar.U8) => present(SliceElement.Byte),
            Pointee.Scalar(scalar) => present(SliceElement.Scalar(scalar)),
            Pointee.Product(id) => present(SliceElement.Product(id)),
            Pointee.Enumeration(id) => present(SliceElement.Enumeration(id)),
            Pointee.Store(id) => present(SliceElement.Store(id)),
            Pointee.Optional(payload) => present(SliceElement.Optional(payload)),
            Pointee.Array(_) => none
        }
    }

    pub static fn from_data(ty: DataType): SliceElement? {
        if let present(scalar) = ty.scalar() {
            return if scalar.is(Scalar.U8) { present(SliceElement.Byte) } else { present(SliceElement.Scalar(scalar)) }
        }
        match ty {
            DataType.Optional(payload) => present(SliceElement.Optional(payload)),
            DataType.Text(_) => present(SliceElement.Text),
            DataType.Store(id) => present(SliceElement.Store(id)),
            _ => none
        }
    }

    pub fn value_type(): DataType {
        match self {
            SliceElement.Byte => DataType.from_scalar(Scalar.U8),
            SliceElement.Product(_) => panic("products are store types: use TypeStore.slice_element_value_type"),
            SliceElement.Scalar(scalar) => DataType.from_scalar(scalar),
            SliceElement.Enumeration(_) => panic("enumerations are store types: use TypeStore.slice_element_value_type"),
            SliceElement.Optional(payload) => DataType.Optional(payload),
            SliceElement.Text => DataType.Text(SliceBacking.Anonymous),
            SliceElement.Store(id) => DataType.Store(id)
        }
    }

    pub fn is(other: SliceElement): bool {
        match (self, other) {
            (SliceElement.Byte, SliceElement.Byte) => true,
            (SliceElement.Byte, SliceElement.Scalar(s)) | (SliceElement.Scalar(s), SliceElement.Byte) => s.is(Scalar.U8),
            (SliceElement.Scalar(a), SliceElement.Scalar(b)) => a.is(b),
            (SliceElement.Product(a), SliceElement.Product(b)) => a.is(b),
            (SliceElement.Enumeration(a), SliceElement.Enumeration(b)) => a.is(b),
            (SliceElement.Optional(a), SliceElement.Optional(b)) => a.same_value_type(b),
            (SliceElement.Text, SliceElement.Text) => true,
            (SliceElement.Store(a), SliceElement.Store(b)) => a.same(b),
            _ => false
        }
    }
}

pub copy enum SliceBacking { Static, Anonymous, Parameter(usize), Temporary(u32) }
extend SliceBacking {
    pub fn is(other: SliceBacking): bool {
        match (self, other) {
            (SliceBacking.Static, SliceBacking.Static) | (SliceBacking.Anonymous, SliceBacking.Anonymous) => true,
            (SliceBacking.Parameter(a), SliceBacking.Parameter(b)) => a == b,
            (SliceBacking.Temporary(a), SliceBacking.Temporary(b)) => a == b,
            _ => false
        }
    }

    pub fn accepts(actual: SliceBacking): bool {
        match (self, actual) {
            (SliceBacking.Temporary(_), _) | (_, SliceBacking.Temporary(_)) => self.is(actual),
            (_, SliceBacking.Static) | (SliceBacking.Anonymous, _) => true,
            _ => self.is(actual)
        }
    }

    pub fn common(other: SliceBacking): SliceBacking? {
        if self.is(other) { return present(self) }
        if let SliceBacking.Static = self { return present(other) }
        if let SliceBacking.Static = other { return present(self) }
        if let SliceBacking.Temporary(_) = self { return none }
        if let SliceBacking.Temporary(_) = other { return none }
        present(SliceBacking.Anonymous)
    }

    pub fn view(element: SliceElement): DataType { DataType.TrackedSlice(element, self) }

    pub fn text_view(): DataType? {
        if let SliceBacking.Temporary(_) = self { none } else { present(DataType.Text(self)) }
    }

    pub fn byte_view(writable: bool): DataType {
        if writable { DataType.MutableBytes(self) } else { self.view(SliceElement.Byte) }
    }
}

pub copy type ScalarArray { pub element: Scalar; pub count: usize }

extend ScalarArray {
    pub fn is(other: ScalarArray): bool { self.element.is(other.element) && self.count == other.count }

    pub fn hosted_layout(): ObjectLayout? {
        if !self.element.has_scalar_storage() { return none }
        let element = self.element.hosted_layout()
        if !element.array_fits(self.count) { return none }
        present(ObjectLayout(element.size * self.count as u64, element.alignment))
    }
}

pub copy enum DataType {
    RegionProduct(ProductId, SliceBacking), ExclusiveByteDescriptor(ProductId, SliceBacking),
    Array(ScalarArray),
    MutableBytes(SliceBacking), TrackedSlice(SliceElement, SliceBacking),
    Callable(usize),
    Outcome(OutcomeType), Optional(CopyPayload), Text(SliceBacking), ReadByteProduct(ProductId),
    RawBytePointer(ProductId?), ByteSlicePointer(PointerAccess), ReadAtomicPointer(Scalar), AtomicOrdering,
    // A `read T?` parameter place (Read) or the writable cell pointer derived from it (Mut).
    OptionalCell(ProductId, PointerAccess),
    // A view of an erased (`any I`) value: its data pointer and the method table of an ErasedShape.
    Erased(usize),
    // A type represented directly in the compilation's TypeStore (strangler migration to TypeId).
    Store(TypeId)
}

pub copy enum CopyPayload { Scalar(Scalar), Product(ProductId), ReadProduct(ProductId), Enumeration(EnumId), ReadEnumeration(EnumId), Callable(usize), Text, Erased(usize), Store(TypeId) }
pub copy enum EffectPayload {
    Value(CopyPayload),
    Optional(CopyPayload),
    ByteSlicePointer(PointerAccess),
    BorrowedBytes
}
pub copy type OutcomeType { pub ok: EffectPayload; pub err: EffectPayload }

extend CopyPayload {
    pub fn value_type(): DataType {
        match self {
            CopyPayload.Scalar(scalar) => DataType.from_scalar(scalar),
            CopyPayload.Product(_) => panic("products are store types: use TypeStore.copy_value_type"),
            CopyPayload.ReadProduct(_) => panic("read payloads are places: use TypeStore.copy_value_type"),
            CopyPayload.Enumeration(_) => panic("enumerations are store types: use TypeStore.copy_value_type"),
            CopyPayload.ReadEnumeration(_) => panic("read payloads are places: use TypeStore.copy_value_type"),
            CopyPayload.Callable(id) => DataType.Callable(id),
            CopyPayload.Text => DataType.Text(SliceBacking.Anonymous),
            CopyPayload.Erased(shape) => DataType.Erased(shape),
            CopyPayload.Store(id) => DataType.Store(id)
        }
    }
    // Whether two payloads have the same value type, without the TypeStore.
    pub fn same_value_type(other: CopyPayload): bool {
        if let CopyPayload.ReadProduct(a) = self { return if let CopyPayload.ReadProduct(b) = other { a.is(b) } else { false } }
        if let CopyPayload.ReadEnumeration(a) = self { return if let CopyPayload.ReadEnumeration(b) = other { a.is(b) } else { false } }
        if let CopyPayload.Product(a) = self { return if let CopyPayload.Product(b) = other { a.is(b) } else { false } }
        if let CopyPayload.Enumeration(a) = self { return if let CopyPayload.Enumeration(b) = other { a.is(b) } else { false } }
        if let CopyPayload.ReadProduct(_) | CopyPayload.ReadEnumeration(_) | CopyPayload.Product(_) | CopyPayload.Enumeration(_) = other { return false }
        self.value_type().is(other.value_type())
    }
    pub fn as_effect(optional: bool = false): EffectPayload {
        if optional { return EffectPayload.Optional(self) }
        match self {
            CopyPayload.ReadProduct(id) => EffectPayload.Value(CopyPayload.Product(id)),
            CopyPayload.ReadEnumeration(id) => EffectPayload.Value(CopyPayload.Enumeration(id)),
            _ => EffectPayload.Value(self)
        }
    }
}

extend EffectPayload {
    // Whether two payloads have the same value type, without the TypeStore.
    pub fn same_value_type(other: EffectPayload): bool {
        if let EffectPayload.Value(a) = self, let EffectPayload.Value(b) = other { return a.same_value_type(b) }
        if let EffectPayload.Value(CopyPayload.ReadProduct(_) | CopyPayload.ReadEnumeration(_)) = self { return false }
        if let EffectPayload.Value(CopyPayload.ReadProduct(_) | CopyPayload.ReadEnumeration(_)) = other { return false }
        self.value_type().is(other.value_type())
    }
    pub fn value_type(): DataType {
        match self {
            EffectPayload.Value(payload) => payload.value_type(),
            EffectPayload.Optional(payload) => DataType.Optional(payload),
            EffectPayload.BorrowedBytes => DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous),
            EffectPayload.ByteSlicePointer(access) => DataType.ByteSlicePointer(access)
        }
    }

    pub fn identity_key(): (usize, usize, usize) {
        match self {
            EffectPayload.Value(payload) => match payload {
                CopyPayload.Scalar(scalar) => (0usize, scalar as usize, 0usize),
                CopyPayload.Product(id) | CopyPayload.ReadProduct(id) => (1usize, id.module_index, id.index),
                CopyPayload.Enumeration(id) | CopyPayload.ReadEnumeration(id) => (2usize, id.module_index, id.index),
                CopyPayload.Text => (12usize, 0usize, 0usize),
                CopyPayload.Callable(id) => (13usize, id, 0usize),
                CopyPayload.Erased(shape) => (17usize, shape, 0usize),
                CopyPayload.Store(id) => (19usize, id.index as usize, 0usize)
            },
            EffectPayload.Optional(payload) => match payload {
                CopyPayload.Scalar(scalar) => (9usize, scalar as usize, 0usize),
                CopyPayload.Product(id) | CopyPayload.ReadProduct(id) => (10usize, id.module_index, id.index),
                CopyPayload.Enumeration(id) | CopyPayload.ReadEnumeration(id) => (11usize, id.module_index, id.index),
                CopyPayload.Callable(id) => (14usize, id, 0usize),
                CopyPayload.Text => (21usize, 0usize, 0usize),
                CopyPayload.Erased(shape) => (18usize, shape, 0usize),
                CopyPayload.Store(id) => (20usize, id.index as usize, 0usize)
            },
            EffectPayload.ByteSlicePointer(access) => (15usize, access as usize, 0usize),
            EffectPayload.BorrowedBytes => (16usize, 0usize, 0usize)
        }
    }
}

extend OutcomeType {
    pub fn is(other: OutcomeType): bool {
        self.ok.same_value_type(other.ok) && self.err.same_value_type(other.err)
    }
}

extend DataType {
    pub fn is(other: DataType): bool {
        match (self, other) {
            (DataType.Array(left), DataType.Array(right)) => left.is(right),
            (DataType.ReadByteProduct(left), DataType.ReadByteProduct(right)) => left.is(right),
            (DataType.RawBytePointer(left), DataType.RawBytePointer(right)) => match (left, right) {
                (none, none) => true,
                (present(a), present(b)) => a.is(b),
                _ => false
            },
            (DataType.RegionProduct(left, a), DataType.RegionProduct(right, b)) => left.is(right) && a.is(b),
            (DataType.ExclusiveByteDescriptor(left, a), DataType.ExclusiveByteDescriptor(right, b)) => left.is(right) && a.is(b),
            (DataType.TrackedSlice(left, a), DataType.TrackedSlice(right, b)) => left.is(right) && a.is(b),
            (DataType.MutableBytes(left), DataType.MutableBytes(right)) => left.is(right),
            (DataType.Text(left), DataType.Text(right)) => left.is(right),
            (DataType.Callable(left), DataType.Callable(right)) => left == right,
            (DataType.Erased(left), DataType.Erased(right)) => left == right,
            (DataType.Store(left), DataType.Store(right)) => left.same(right),
            (DataType.ReadAtomicPointer(left), DataType.ReadAtomicPointer(right)) => left.is(right),
            (DataType.OptionalCell(left, a), DataType.OptionalCell(right, b)) => left.is(right) && a as u32 == b as u32,
            (DataType.AtomicOrdering, DataType.AtomicOrdering) => true,
            (DataType.ByteSlicePointer(left), DataType.ByteSlicePointer(right)) => left as u32 == right as u32,
            (DataType.Outcome(left), DataType.Outcome(right)) => left.is(right),
            (DataType.Optional(left), DataType.Optional(right)) => left.same_value_type(right),
            _ => false
        }
    }

    pub static fn from_scalar(scalar: Scalar): DataType { DataType.Store(scalar_id(scalar)) }

    pub fn scalar(): Scalar? {
        if let DataType.Store(ty) = self { id_scalar(ty) } else { none }
    }

    pub fn slice(): (SliceElement, SliceBacking)? {
        if let DataType.TrackedSlice(element, backing) = self { present((element, backing)) } else { none }
    }

    pub fn region_backing(): SliceBacking? {
        match self {
            DataType.RegionProduct(_, backing) | DataType.ExclusiveByteDescriptor(_, backing) | DataType.MutableBytes(backing) => present(backing),
            DataType.Text(SliceBacking.Parameter(index)) => present(SliceBacking.Parameter(index)),
            _ => if let present((_, backing)) = self.slice() { present(backing) } else { none }
        }
    }

    pub fn temporary_site(): u32? {
        if let present(SliceBacking.Temporary(site)) = self.region_backing() { present(site) } else { none }
    }

    pub fn region_parameter(): usize? {
        if let present(SliceBacking.Parameter(index)) = self.region_backing() { present(index) } else { none }
    }

    pub fn call_backing(actual: DataType): SliceBacking? {
        if let DataType.Text(SliceBacking.Parameter(_)) = self { return actual.text_backing() }
        if let DataType.RegionProduct(id, _) = self, let DataType.RegionProduct(found, backing) = actual {
            return if id.is(found) { present(backing) } else { none }
        }
        if let present((element, _)) = self.slice(), let present((found, backing)) = actual.slice(), element.is(found) {
            return present(backing)
        }
        none
    }

    pub fn with_backing(backing: SliceBacking): DataType? {
        if let DataType.RegionProduct(id, _) = self { return present(DataType.RegionProduct(id, backing)) }
        if let present((element, _)) = self.slice() { return present(backing.view(element)) }
        if let DataType.Text(SliceBacking.Parameter(_)) = self { return backing.text_view() }
        none
    }

    // `[u8] from static` and `read [P]`: the views that had dedicated DataType variants before slices moved onto TrackedSlice.
    pub fn is_static_bytes(): bool { if let DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) = self { true } else { false } }

    pub fn is_borrowed_products(): bool { if let DataType.TrackedSlice(SliceElement.Product(_), SliceBacking.Anonymous) = self { true } else { false } }

    pub fn is_plain_view(): bool {
        if let DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) = self { return true }
        self.is_static_bytes() || self.is_borrowed_products()
    }

    pub fn is_byte_view(): bool {
        if let present((SliceElement.Byte, _)) = self.slice() { true } else { false }
    }

    pub fn slice_element(): DataType? {
        if let DataType.MutableBytes(_) = self { return present(DataType.from_scalar(Scalar.U8)) }
        if let present((element, _)) = self.slice() { present(element.value_type()) } else { none }
    }

    pub fn accepts(actual: DataType): bool {
        if let present((element, backing)) = self.slice(), let present((found, origin)) = actual.slice() {
            return element.is(found) && backing.accepts(origin)
        }
        if let DataType.RegionProduct(id, backing) = self, let DataType.RegionProduct(found, origin) = actual {
            return id.is(found) && backing.accepts(origin)
        }
        if let present(backing) = self.text_backing(), let present(origin) = actual.text_backing() {
            return backing.accepts(origin)
        }
        self.is(actual)
    }


    pub fn text_backing(): SliceBacking? {
        if let DataType.Text(backing) = self { present(backing) } else { none }
    }

    pub fn is_text(): bool { self.text_backing().is_present() }

    pub fn is_effect_payload(): bool {
        self.effect_payload().is_present()
    }

    pub fn effect_payload(): EffectPayload? {
        if let DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) = self { return present(EffectPayload.BorrowedBytes) }
        if let DataType.ByteSlicePointer(access) = self { return present(EffectPayload.ByteSlicePointer(access)) }
        if let DataType.Optional(payload) = self { return present(payload.as_effect(true)) }
        if let present(payload) = self.copy_payload() { present(payload.as_effect()) } else { none }
    }

    pub fn is_effect_success(): bool {
        self.is_effect_payload() || self.is_scalar(Scalar.Never)
    }

    pub fn copy_payload(): CopyPayload? {
        if let present(scalar) = self.scalar() {
            return if scalar.is(Scalar.Never) { none } else { present(CopyPayload.Scalar(scalar)) }
        }
        match self {
            DataType.ReadByteProduct(id) => present(CopyPayload.Product(id)),
            DataType.Callable(id) => present(CopyPayload.Callable(id)),
            DataType.Text(_) => present(CopyPayload.Text),
            DataType.Erased(shape) => present(CopyPayload.Erased(shape)),
            DataType.Store(id) => present(CopyPayload.Store(id)),
            _ => none
        }
    }

    pub fn is_scalar(expected: Scalar): bool {
        if let present(actual) = self.scalar() { actual.is(expected) } else { false }
    }

    pub fn is_c_value(): bool {
        if let present(scalar) = self.scalar() { return !scalar.is(Scalar.Char) && scalar.integer_width() != 128u32 }
        false
    }

    pub fn is_c_vararg(): bool {
        if let present(scalar) = self.scalar() { return self.is_c_value() && scalar.has_scalar_storage() }
        false
    }
}

pub copy type EnumId { pub module_index: usize; pub index: usize }

extend EnumId {
    pub fn is(other: EnumId): bool { self.module_index == other.module_index && self.index == other.index }
}

pub copy enum EnumRepresentation { Uninhabited, Native, Integer(Scalar) }

extend EnumRepresentation {
    pub fn tag(): Scalar? {
        match self {
            EnumRepresentation.Uninhabited => none,
            EnumRepresentation.Native => present(Scalar.I32),
            EnumRepresentation.Integer(tag) => present(tag)
        }
    }

    pub fn hosted_layout(): ObjectLayout {
        if let present(tag) = self.tag() { tag.hosted_layout() } else { ObjectLayout(0u64, 1u64) }
    }
}

pub copy enum Pointee {
    Scalar(Scalar), Product(ProductId), Enumeration(EnumId), Array(ScalarArray),
    Optional(CopyPayload), Store(TypeId)
}
extend Pointee {
    pub static fn from_optional(payload: CopyPayload): Pointee { Pointee.Optional(payload) }

    pub fn optional_payload(): CopyPayload? {
        if let Pointee.Optional(payload) = self { present(payload) } else { none }
    }

    pub fn value_type(): DataType {
        match self {
            Pointee.Scalar(scalar) => DataType.from_scalar(scalar),
            Pointee.Product(_) => panic("products are store types: use TypeStore.pointee_value_type"),
            Pointee.Enumeration(_) => panic("enumerations are store types: use TypeStore.pointee_value_type"),
            Pointee.Array(array) => DataType.Array(array),
            Pointee.Optional(payload) => DataType.Optional(payload),
            Pointee.Store(id) => DataType.Store(id)
        }
    }

    pub fn identity_key(tag: usize = 0usize): (usize, usize, usize) {
        let optional = 21usize + tag * 7usize
        match self {
            Pointee.Scalar(scalar) => (tag, scalar as usize, 0usize),
            Pointee.Product(id) => (tag + 1usize, id.module_index, id.index),
            Pointee.Enumeration(id) => (tag + 2usize, id.module_index, id.index),
            Pointee.Array(array) => (100usize + tag, array.element as usize, array.count),
            Pointee.Optional(payload) => match payload {
                CopyPayload.Scalar(scalar) => (optional, scalar as usize, 0usize),
                CopyPayload.Product(id) => (optional + 1usize, id.module_index, id.index),
                CopyPayload.Enumeration(id) => (optional + 2usize, id.module_index, id.index),
                CopyPayload.ReadProduct(id) => (optional + 3usize, id.module_index, id.index),
                CopyPayload.Callable(id) => (optional + 4usize, 0usize, id),
                CopyPayload.Text => (optional + 5usize, 0usize, 0usize),
                CopyPayload.ReadEnumeration(id) => (optional + 6usize, id.module_index, id.index),
                CopyPayload.Erased(shape) => (200usize + tag, shape, 0usize),
                CopyPayload.Store(id) => (400usize + tag, id.index as usize, 0usize)
            },
            Pointee.Store(id) => (300usize + tag, id.index as usize, 0usize)
        }
    }
}

pub copy enum TypeIdentity { Named(Pointee), Text, Slice(Pointee), Optional(Pointee), Erased,
    // An `any I` type argument with its erased shape (Declarations.erased_shapes); `Erased` alone is an unknown argument.
    ErasedView(usize),
    // Canonical TypeStore identity for types outside the closed enum.
    Store(TypeId) }
extend TypeIdentity {
    pub fn key(): (usize, usize, usize) {
        match self {
            TypeIdentity.Named(value) => value.identity_key(),
            TypeIdentity.Slice(value) => value.identity_key(3usize),
            TypeIdentity.Text => (6usize, 0usize, 0usize),
            TypeIdentity.Optional(value) => value.identity_key(7usize),
            TypeIdentity.Erased => (16usize, 0usize, 0usize),
            TypeIdentity.ErasedView(shape) => (17usize, shape, 0usize),
            TypeIdentity.Store(id) => (18usize, id.index as usize, 0usize)
        }
    }
}

pub copy enum FieldType {
    Scalar(Scalar), ByteSlicePointer(PointerAccess), Product(ProductId), Enumeration(EnumId),
    Optional(CopyPayload), Outcome(OutcomeType), Text(SliceBacking), Slice(Pointee, SliceBacking), RegionProduct(ProductId, usize, PointerAccess),
    ErasedMutWrite(ProductId, usize), MutableRegionBytes, ByteTail, Callable(usize), Array(ScalarArray),
    // `ptr<access any I>` in a generic owner (`Heap<any I>.p`): data pointer and method table, like DataType.Erased.
    ErasedPointer(PointerAccess, usize),
    // Field represented directly by its TypeStore TypeId.
    Store(TypeId)
}

pub copy type ObjectLayout {
    pub size: u64
    pub alignment: u64
}

extend Scalar {
    pub fn hosted_layout(): ObjectLayout {
        let size = match self {
            Scalar.Unit => 0u64,
            Scalar.Bool => 1u64,
            _ => (self.numeric_storage_width() / 8u32) as u64
        }
        ObjectLayout(size, if size == 0u64 { 1u64 } else { size })
    }
}

pub copy type ProductLayout {
    size: u64
    alignment: u64
}

const HOSTED_MAX_OBJECT_BYTES: u64 = 9223372036854775807u64

extend ProductLayout {
    pub static fn new(): ProductLayout { ProductLayout(0u64, 1u64) }

    pub mut fn append(layout: ObjectLayout): u64? {
        let maximum = HOSTED_MAX_OBJECT_BYTES
        if layout.alignment == 0u64 || layout.alignment > maximum ||
            (layout.alignment & (layout.alignment - 1u64)) != 0u64 { return none }
        let offset = align_up(self.size, layout.alignment)
        if offset > maximum || layout.size > maximum - offset { return none }
        let alignment = if self.alignment > layout.alignment { self.alignment } else { layout.alignment }
        let size = offset + layout.size
        if align_up(size, alignment) > maximum { return none }
        self.size = size
        self.alignment = alignment
        present(offset)
    }

    pub fn finish(): ObjectLayout { ObjectLayout(align_up(self.size, self.alignment), self.alignment) }
}

extend ObjectLayout {
    pub fn array_fits(count: usize): bool {
        self.size == 0u64 || count as u64 <= HOSTED_MAX_OBJECT_BYTES / self.size
    }

    pub fn tagged_optional(): ObjectLayout? {
        var layout = ProductLayout.new()
        let _ = layout.append(Scalar.I32.hosted_layout())
        let present(_) = layout.append(self) else { return none }
        present(layout.finish())
    }

    pub fn tagged_outcome(err: ObjectLayout): ObjectLayout? {
        var layout = ProductLayout.new()
        let _ = layout.append(Scalar.Bool.hosted_layout())
        let present(_) = layout.append(self) else { return none }
        let present(_) = layout.append(err) else { return none }
        present(layout.finish())
    }
}

fn align_up(value: u64, alignment: u64): u64 {
    let mask = alignment - 1u64
    (value + mask) & (18446744073709551615u64 ^ mask)
}

// Port of the erased-dispatch records of bootstrap/types/erasure.cpp and lowering/erasure.cpp.
// One method of an erased interface: the receiver is the erased data pointer, viewed `read` or `mut`.
pub type ErasedMethod {
    pub name: alloc.vec.List<u8>
    pub mutable: bool
    pub parameters: alloc.vec.List<DataType>
    pub result: DataType
    // Non-empty: why a call through the erased view is rejected (async methods).
    pub unavailable: alloc.vec.List<u8>
}

// The dispatch shape of `any I`: I's methods in declaration order, then one slot per direct parent
// interface holding that parent's table (superinterface upcasts read it).
pub type ErasedShape {
    pub name: alloc.vec.List<u8>
    pub methods: alloc.vec.List<ErasedMethod>
    pub parents: alloc.vec.List<usize>
    // Non-empty: why the interface cannot be erased at all (methods taking Self inputs).
    pub blocked: alloc.vec.List<u8>
}

pub copy type FunctionRef { pub module_index: usize; pub index: usize }

// The constant method table of one concrete type erased to one shape.
pub type ErasedTable {
    pub shape: usize
    pub functions: alloc.vec.List<FunctionRef>
    pub parents: alloc.vec.List<ErasedTable>
}

extend ErasedTable {
    pub fn duplicate(): ErasedTable {
        var functions = alloc.vec.List<FunctionRef>()
        for function in self.functions.as_slice() { { let copied0 = function; functions.push(copied0) } }
        var parents = alloc.vec.List<ErasedTable>()
        for parent in self.parents.as_slice() { parents.push(parent.duplicate()) }
        ErasedTable(self.shape, take functions, take parents)
    }
    pub fn same(read other: ErasedTable): bool {
        if self.shape != other.shape || self.functions.len() != other.functions.len() || self.parents.len() != other.parents.len() {
            return false
        }
        for index in 0usize..self.functions.len() {
            if self.functions[index].module_index != other.functions[index].module_index ||
                self.functions[index].index != other.functions[index].index { return false }
        }
        for index in 0usize..self.parents.len() {
            if !self.parents[index].same(other.parents[index]) { return false }
        }
        true
    }
}

extend ErasedMethod {
    pub fn duplicate(): ErasedMethod {
        var parameters = alloc.vec.List<DataType>()
        for parameter in self.parameters.as_slice() { { let copied0 = parameter; parameters.push(copied0) } }
        ErasedMethod(self.name.as_slice().to_vec(), self.mutable, take parameters, self.result, self.unavailable.as_slice().to_vec())
    }
}

extend ErasedShape {
    pub fn duplicate(): ErasedShape {
        var methods = alloc.vec.List<ErasedMethod>()
        for method in self.methods.as_slice() { methods.push(method.duplicate()) }
        var parents = alloc.vec.List<usize>()
        for parent in self.parents.as_slice() { { let copied0 = parent; parents.push(copied0) } }
        ErasedShape(self.name.as_slice().to_vec(), take methods, take parents, self.blocked.as_slice().to_vec())
    }
}
