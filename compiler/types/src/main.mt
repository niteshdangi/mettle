import alloc.vec.List
pub module store;
pub import store.records.TypeId
pub import store.store.TypeStore

pub copy enum Scalar { Unit, Bool, I32, U8, U32, U64, Usize, I8, I16, I64, Isize, U16, Never, U128, I128, Char, F32, F64 }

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
            _ => present(SliceElement.Optional(pointee.optional_payload().or_panic()))
        }
    }

    pub static fn from_data(ty: DataType): SliceElement? {
        match ty {
            DataType.Scalar(Scalar.U8) => present(SliceElement.Byte),
            DataType.Scalar(scalar) => present(SliceElement.Scalar(scalar)),
            DataType.Product(id) => present(SliceElement.Product(id)),
            DataType.Enumeration(id) => present(SliceElement.Enumeration(id)),
            DataType.Optional(payload) => present(SliceElement.Optional(payload)),
            DataType.StaticText | DataType.BorrowedText | DataType.NamedText(_) => present(SliceElement.Text),
            DataType.Store(id) => present(SliceElement.Store(id)),
            _ => none
        }
    }

    pub fn value_type(): DataType {
        match self {
            SliceElement.Byte => DataType.Scalar(Scalar.U8),
            SliceElement.Product(id) => DataType.Product(id),
            SliceElement.Scalar(scalar) => DataType.Scalar(scalar),
            SliceElement.Enumeration(id) => DataType.Enumeration(id),
            SliceElement.Optional(payload) => DataType.Optional(payload),
            SliceElement.Text => DataType.BorrowedText,
            SliceElement.Store(id) => DataType.Store(id)
        }
    }

    pub fn is(other: SliceElement): bool { self.value_type().is(other.value_type()) }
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

    pub fn view(element: SliceElement): DataType {
        match (element, self) {
            (SliceElement.Byte, SliceBacking.Static) => DataType.StaticBytes,
            (SliceElement.Byte, SliceBacking.Anonymous) => DataType.BorrowedBytes,
            (SliceElement.Product(id), SliceBacking.Anonymous) => DataType.BorrowedProducts(id),
            _ => DataType.TrackedSlice(element, self)
        }
    }

    pub fn text_view(): DataType? {
        match self {
            SliceBacking.Static => present(DataType.StaticText),
            SliceBacking.Anonymous => present(DataType.BorrowedText),
            SliceBacking.Parameter(index) => present(DataType.NamedText(index)),
            SliceBacking.Temporary(_) => none
        }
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
    Scalar(Scalar), Product(ProductId), RegionProduct(ProductId, SliceBacking), ExclusiveByteDescriptor(ProductId, SliceBacking), Enumeration(EnumId),
    Array(ScalarArray), ArrayPlace(ScalarArray), ReadArrayPlace(ScalarArray),
    StaticBytes, BorrowedBytes, MutableBytes(SliceBacking), TrackedSlice(SliceElement, SliceBacking), BorrowedProducts(ProductId),
    Pointer(ThinPointer), Callable(usize),
    ScalarPlace(Scalar), ProductPlace(ProductId), ReadScalarPlace(Scalar), ReadProductPlace(ProductId), ReadEnumPlace(EnumId),
    Outcome(OutcomeType), Optional(CopyPayload), StaticText, BorrowedText, NamedText(usize), ReadByteProduct(ProductId),
    RawBytePointer(ProductId?), ByteSlicePointer(PointerAccess), ReadAtomicPointer(Scalar), AtomicOrdering,
    ReadOptionalCell(ProductId), RawOptionalCell(ProductId),
    // A view of an erased (`any I`) value: its data pointer and the method table of an ErasedShape.
    Erased(usize),
    // A type represented directly in the compilation's TypeStore (strangler migration to TypeId).
    Store(TypeId)
}

pub copy enum CopyPayload { Scalar(Scalar), Product(ProductId), ReadProduct(ProductId), Enumeration(EnumId), ReadEnumeration(EnumId), Callable(usize), Text, Erased(usize), Store(TypeId) }
pub copy enum EffectPayload {
    Scalar(Scalar), Product(ProductId), Enumeration(EnumId), Pointer(ThinPointer),
    OptionalScalar(Scalar), OptionalProduct(ProductId), OptionalEnumeration(EnumId), Callable(usize), OptionalCallable(usize), Text, ByteSlicePointer(PointerAccess), BorrowedBytes, Erased(usize), OptionalErased(usize),
    Store(TypeId), OptionalStore(TypeId)
}
pub copy type OutcomeType { pub ok: EffectPayload; pub err: EffectPayload }

extend CopyPayload {
    pub fn value_type(): DataType {
        match self {
            CopyPayload.Scalar(scalar) => DataType.Scalar(scalar),
            CopyPayload.Product(id) => DataType.Product(id),
            CopyPayload.ReadProduct(id) => DataType.ReadProductPlace(id),
            CopyPayload.Enumeration(id) => DataType.Enumeration(id),
            CopyPayload.ReadEnumeration(id) => DataType.ReadEnumPlace(id),
            CopyPayload.Callable(id) => DataType.Callable(id),
            CopyPayload.Text => DataType.BorrowedText,
            CopyPayload.Erased(shape) => DataType.Erased(shape),
            CopyPayload.Store(id) => DataType.Store(id)
        }
    }
    pub fn as_effect(optional: bool = false): EffectPayload {
        match self {
            CopyPayload.Scalar(scalar) => if optional { EffectPayload.OptionalScalar(scalar) } else { EffectPayload.Scalar(scalar) },
            CopyPayload.Product(id) | CopyPayload.ReadProduct(id) => if optional { EffectPayload.OptionalProduct(id) } else { EffectPayload.Product(id) },
            CopyPayload.Enumeration(id) | CopyPayload.ReadEnumeration(id) => if optional { EffectPayload.OptionalEnumeration(id) } else { EffectPayload.Enumeration(id) },
            CopyPayload.Callable(id) => if optional { EffectPayload.OptionalCallable(id) } else { EffectPayload.Callable(id) },
            CopyPayload.Text => EffectPayload.Text,
            CopyPayload.Erased(shape) => if optional { EffectPayload.OptionalErased(shape) } else { EffectPayload.Erased(shape) },
            CopyPayload.Store(id) => if optional { EffectPayload.OptionalStore(id) } else { EffectPayload.Store(id) }
        }
    }
}

extend EffectPayload {
    pub fn value_type(): DataType {
        match self {
            EffectPayload.Scalar(scalar) => DataType.Scalar(scalar),
            EffectPayload.Product(id) => DataType.Product(id),
            EffectPayload.Enumeration(id) => DataType.Enumeration(id),
            EffectPayload.Pointer(pointer) => DataType.Pointer(pointer),
            EffectPayload.OptionalScalar(scalar) => DataType.Optional(CopyPayload.Scalar(scalar)),
            EffectPayload.OptionalProduct(id) => DataType.Optional(CopyPayload.Product(id)),
            EffectPayload.OptionalEnumeration(id) => DataType.Optional(CopyPayload.Enumeration(id)),
            EffectPayload.Callable(id) => DataType.Callable(id),
            EffectPayload.OptionalCallable(id) => DataType.Optional(CopyPayload.Callable(id)),
            EffectPayload.Text => DataType.BorrowedText,
            EffectPayload.BorrowedBytes => DataType.BorrowedBytes,
            EffectPayload.ByteSlicePointer(access) => DataType.ByteSlicePointer(access),
            EffectPayload.Erased(shape) => DataType.Erased(shape),
            EffectPayload.OptionalErased(shape) => DataType.Optional(CopyPayload.Erased(shape)),
            EffectPayload.Store(id) => DataType.Store(id),
            EffectPayload.OptionalStore(id) => DataType.Optional(CopyPayload.Store(id))
        }
    }

    pub fn identity_key(): (usize, usize, usize) {
        match self {
            EffectPayload.Scalar(scalar) => (0usize, scalar as usize, 0usize),
            EffectPayload.Product(id) => (1usize, id.module_index, id.index),
            EffectPayload.Enumeration(id) => (2usize, id.module_index, id.index),
            EffectPayload.Pointer(pointer) => {
                let (tag, a, b) = pointer.pointee.identity_key(3usize + (pointer.access as usize) * 3usize)
                (tag, a, b)
            },
            EffectPayload.OptionalScalar(scalar) => (9usize, scalar as usize, 0usize),
            EffectPayload.OptionalProduct(id) => (10usize, id.module_index, id.index),
            EffectPayload.OptionalEnumeration(id) => (11usize, id.module_index, id.index),
            EffectPayload.Text => (12usize, 0usize, 0usize),
            EffectPayload.Callable(id) => (13usize, id, 0usize),
            EffectPayload.OptionalCallable(id) => (14usize, id, 0usize),
            EffectPayload.ByteSlicePointer(access) => (15usize, access as usize, 0usize),
            EffectPayload.BorrowedBytes => (16usize, 0usize, 0usize),
            EffectPayload.Erased(shape) => (17usize, shape, 0usize),
            EffectPayload.OptionalErased(shape) => (18usize, shape, 0usize),
            EffectPayload.Store(id) => (19usize, id.index as usize, 0usize),
            EffectPayload.OptionalStore(id) => (20usize, id.index as usize, 0usize)
        }
    }
}

extend OutcomeType {
    pub fn is(other: OutcomeType): bool {
        self.ok.value_type().is(other.ok.value_type()) && self.err.value_type().is(other.err.value_type())
    }
}

extend DataType {
    pub fn is(other: DataType): bool {
        match (self, other) {
            (DataType.Array(left), DataType.Array(right)) | (DataType.ArrayPlace(left), DataType.ArrayPlace(right)) | (DataType.ReadArrayPlace(left), DataType.ReadArrayPlace(right)) =>
                left.is(right),
            (DataType.Scalar(left), DataType.Scalar(right)) => left.is(right),
            (DataType.ScalarPlace(left), DataType.ScalarPlace(right)) => left.is(right),
            (DataType.ProductPlace(left), DataType.ProductPlace(right)) => left.is(right),
            (DataType.ReadScalarPlace(left), DataType.ReadScalarPlace(right)) => left.is(right),
            (DataType.ReadProductPlace(left), DataType.ReadProductPlace(right)) => left.is(right),
            (DataType.ReadEnumPlace(left), DataType.ReadEnumPlace(right)) => left.is(right),
            (DataType.ReadByteProduct(left), DataType.ReadByteProduct(right)) => left.is(right),
            (DataType.RawBytePointer(left), DataType.RawBytePointer(right)) => match (left, right) {
                (none, none) => true,
                (present(a), present(b)) => a.is(b),
                _ => false
            },
            (DataType.Product(left), DataType.Product(right)) => left.is(right),
            (DataType.RegionProduct(left, a), DataType.RegionProduct(right, b)) => left.is(right) && a.is(b),
            (DataType.ExclusiveByteDescriptor(left, a), DataType.ExclusiveByteDescriptor(right, b)) => left.is(right) && a.is(b),
            (DataType.TrackedSlice(left, a), DataType.TrackedSlice(right, b)) => left.is(right) && a.is(b),
            (DataType.Enumeration(left), DataType.Enumeration(right)) => left.is(right),
            (DataType.StaticBytes, DataType.StaticBytes) => true,
            (DataType.BorrowedBytes, DataType.BorrowedBytes) => true,
            (DataType.MutableBytes(left), DataType.MutableBytes(right)) => left.is(right),
            (DataType.StaticText, DataType.StaticText) | (DataType.BorrowedText, DataType.BorrowedText) => true,
            (DataType.NamedText(left), DataType.NamedText(right)) => left == right,
            (DataType.BorrowedProducts(left), DataType.BorrowedProducts(right)) => left.is(right),
            (DataType.Callable(left), DataType.Callable(right)) => left == right,
            (DataType.Erased(left), DataType.Erased(right)) => left == right,
            (DataType.Store(left), DataType.Store(right)) => left.same(right),
            (DataType.Pointer(left), DataType.Pointer(right)) => left.is(right),
            (DataType.ReadAtomicPointer(left), DataType.ReadAtomicPointer(right)) => left.is(right),
            (DataType.ReadOptionalCell(left), DataType.ReadOptionalCell(right)) => left.is(right),
            (DataType.RawOptionalCell(left), DataType.RawOptionalCell(right)) => left.is(right),
            (DataType.AtomicOrdering, DataType.AtomicOrdering) => true,
            (DataType.ByteSlicePointer(left), DataType.ByteSlicePointer(right)) => left as u32 == right as u32,
            (DataType.Outcome(left), DataType.Outcome(right)) => left.is(right),
            (DataType.Optional(left), DataType.Optional(right)) => left.value_type().is(right.value_type()),
            _ => false
        }
    }

    pub fn scalar(): Scalar? {
        if let DataType.Scalar(scalar) = self { present(scalar) } else { none }
    }

    pub fn slice(): (SliceElement, SliceBacking)? {
        match self {
            DataType.StaticBytes => present((SliceElement.Byte, SliceBacking.Static)),
            DataType.BorrowedBytes => present((SliceElement.Byte, SliceBacking.Anonymous)),
            DataType.BorrowedProducts(id) => present((SliceElement.Product(id), SliceBacking.Anonymous)),
            DataType.TrackedSlice(element, backing) => present((element, backing)),
            _ => none
        }
    }

    pub fn region_backing(): SliceBacking? {
        match self {
            DataType.RegionProduct(_, backing) | DataType.ExclusiveByteDescriptor(_, backing) | DataType.MutableBytes(backing) => present(backing),
            DataType.NamedText(index) => present(SliceBacking.Parameter(index)),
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
        if let DataType.NamedText(_) = self { return actual.text_backing() }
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
        if let DataType.NamedText(_) = self {
            return match backing {
                SliceBacking.Static => present(DataType.StaticText),
                SliceBacking.Anonymous => present(DataType.BorrowedText),
                SliceBacking.Parameter(index) => present(DataType.NamedText(index)),
                SliceBacking.Temporary(_) => none
            }
        }
        none
    }

    pub fn is_byte_view(): bool {
        if let present((SliceElement.Byte, _)) = self.slice() { true } else { false }
    }

    pub fn slice_element(): DataType? {
        if let DataType.MutableBytes(_) = self { return present(DataType.Scalar(Scalar.U8)) }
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
        match self {
            DataType.StaticText => present(SliceBacking.Static),
            DataType.BorrowedText => present(SliceBacking.Anonymous),
            DataType.NamedText(index) => present(SliceBacking.Parameter(index)),
            _ => none
        }
    }

    pub fn is_text(): bool { self.text_backing().is_present() }

    pub fn is_effect_payload(): bool {
        self.effect_payload().is_present()
    }

    pub fn effect_payload(): EffectPayload? {
        if let DataType.BorrowedBytes = self { return present(EffectPayload.BorrowedBytes) }
        if let DataType.Pointer(pointer) = self { return present(EffectPayload.Pointer(pointer)) }
        if let DataType.ByteSlicePointer(access) = self { return present(EffectPayload.ByteSlicePointer(access)) }
        if let DataType.Optional(payload) = self { return present(payload.as_effect(true)) }
        if let present(payload) = self.copy_payload() { present(payload.as_effect()) } else { none }
    }

    pub fn is_effect_success(): bool {
        self.is_effect_payload() || self.is_scalar(Scalar.Never)
    }

    pub fn copy_payload(): CopyPayload? {
        match self {
            DataType.Scalar(Scalar.Never) => none,
            DataType.Scalar(scalar) => present(CopyPayload.Scalar(scalar)),
            DataType.Product(id) | DataType.ReadByteProduct(id) => present(CopyPayload.Product(id)),
            DataType.ReadProductPlace(id) => present(CopyPayload.ReadProduct(id)),
            DataType.Enumeration(id) => present(CopyPayload.Enumeration(id)),
            DataType.ReadEnumPlace(id) => present(CopyPayload.ReadEnumeration(id)),
            DataType.Callable(id) => present(CopyPayload.Callable(id)),
            DataType.BorrowedText | DataType.StaticText | DataType.NamedText(_) => present(CopyPayload.Text),
            DataType.Erased(shape) => present(CopyPayload.Erased(shape)),
            DataType.Store(id) => present(CopyPayload.Store(id)),
            _ => none
        }
    }

    pub fn as_place(): DataType? {
        match self {
            DataType.Array(array) => present(DataType.ArrayPlace(array)),
            DataType.Scalar(scalar) => if scalar.has_scalar_storage() { present(DataType.ScalarPlace(scalar)) } else { none },
            DataType.Product(id) => present(DataType.ProductPlace(id)),
            _ => none
        }
    }

    pub fn stored_type(): DataType? {
        match self {
            DataType.ArrayPlace(array) | DataType.ReadArrayPlace(array) => present(DataType.Array(array)),
            DataType.ScalarPlace(scalar) | DataType.ReadScalarPlace(scalar) => present(DataType.Scalar(scalar)),
            DataType.ProductPlace(id) | DataType.ReadProductPlace(id) => present(DataType.Product(id)),
            DataType.ReadEnumPlace(id) => present(DataType.Enumeration(id)),
            _ => none
        }
    }

    pub fn is_read_place(): bool {
        match self {
            DataType.ReadScalarPlace(_) | DataType.ReadProductPlace(_) | DataType.ReadEnumPlace(_) | DataType.ReadArrayPlace(_) => true,
            _ => false
        }
    }

    pub fn is_receiver_borrow(): bool {
        match self {
            DataType.ReadProductPlace(_) | DataType.ReadByteProduct(_) => true,
            _ => false
        }
    }

    pub fn as_read_place(): DataType? {
        match self {
            DataType.Array(array) => present(DataType.ReadArrayPlace(array)),
            DataType.Scalar(scalar) => if scalar.has_scalar_storage() { present(DataType.ReadScalarPlace(scalar)) } else { none },
            DataType.Product(id) => present(DataType.ReadProductPlace(id)),
            DataType.Enumeration(id) => present(DataType.ReadEnumPlace(id)),
            _ => none
        }
    }

    pub fn borrowed_field(): DataType {
        if let DataType.Optional(CopyPayload.Product(id)) = self { return DataType.RawOptionalCell(id) }
        if let present(place) = self.as_read_place() { place } else { self }
    }

    pub fn is_scalar(expected: Scalar): bool {
        if let DataType.Scalar(actual) = self { actual.is(expected) } else { false }
    }

    pub fn is_c_value(): bool {
        match self {
            DataType.Scalar(scalar) => !scalar.is(Scalar.Char) && scalar.integer_width() != 128u32,
            DataType.Pointer(pointer) => !pointer.is_scalar_pointee(Scalar.Char),
            _ => false
        }
    }

    pub fn is_c_vararg(): bool {
        match self {
            DataType.Scalar(scalar) => self.is_c_value() && scalar.has_scalar_storage(),
            DataType.Pointer(_) => true,
            _ => false
        }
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
    OptionalScalar(Scalar), OptionalProduct(ProductId), OptionalReadProduct(ProductId),
    OptionalEnumeration(EnumId), OptionalReadEnumeration(EnumId), OptionalCallable(usize), OptionalText, OptionalErased(usize),
    Store(TypeId), OptionalStore(TypeId)
}
extend Pointee {
    pub static fn from_optional(payload: CopyPayload): Pointee {
        match payload {
            CopyPayload.Scalar(scalar) => Pointee.OptionalScalar(scalar),
            CopyPayload.Product(id) => Pointee.OptionalProduct(id),
            CopyPayload.ReadProduct(id) => Pointee.OptionalReadProduct(id),
            CopyPayload.Enumeration(id) => Pointee.OptionalEnumeration(id),
            CopyPayload.ReadEnumeration(id) => Pointee.OptionalReadEnumeration(id),
            CopyPayload.Callable(id) => Pointee.OptionalCallable(id),
            CopyPayload.Text => Pointee.OptionalText,
            CopyPayload.Erased(shape) => Pointee.OptionalErased(shape),
            CopyPayload.Store(id) => Pointee.OptionalStore(id)
        }
    }

    pub fn optional_payload(): CopyPayload? {
        match self {
            Pointee.OptionalScalar(scalar) => present(CopyPayload.Scalar(scalar)),
            Pointee.OptionalProduct(id) => present(CopyPayload.Product(id)),
            Pointee.OptionalReadProduct(id) => present(CopyPayload.ReadProduct(id)),
            Pointee.OptionalEnumeration(id) => present(CopyPayload.Enumeration(id)),
            Pointee.OptionalReadEnumeration(id) => present(CopyPayload.ReadEnumeration(id)),
            Pointee.OptionalCallable(id) => present(CopyPayload.Callable(id)),
            Pointee.OptionalText => present(CopyPayload.Text),
            Pointee.OptionalErased(shape) => present(CopyPayload.Erased(shape)),
            Pointee.OptionalStore(id) => present(CopyPayload.Store(id)),
            _ => none
        }
    }

    pub fn value_type(): DataType {
        match self {
            Pointee.Scalar(scalar) => DataType.Scalar(scalar),
            Pointee.Product(id) => DataType.Product(id),
            Pointee.Enumeration(id) => DataType.Enumeration(id),
            Pointee.Array(array) => DataType.Array(array),
            Pointee.Store(id) => DataType.Store(id),
            _ => DataType.Optional(self.optional_payload().or_panic())
        }
    }

    pub fn identity_key(tag: usize = 0usize): (usize, usize, usize) {
        let optional = 21usize + tag * 7usize
        match self {
            Pointee.Scalar(scalar) => (tag, scalar as usize, 0usize),
            Pointee.Product(id) => (tag + 1usize, id.module_index, id.index),
            Pointee.Enumeration(id) => (tag + 2usize, id.module_index, id.index),
            Pointee.Array(array) => (100usize + tag, array.element as usize, array.count),
            Pointee.OptionalScalar(scalar) => (optional, scalar as usize, 0usize),
            Pointee.OptionalProduct(id) => (optional + 1usize, id.module_index, id.index),
            Pointee.OptionalEnumeration(id) => (optional + 2usize, id.module_index, id.index),
            Pointee.OptionalReadProduct(id) => (optional + 3usize, id.module_index, id.index),
            Pointee.OptionalCallable(id) => (optional + 4usize, 0usize, id),
            Pointee.OptionalText => (optional + 5usize, 0usize, 0usize),
            Pointee.OptionalReadEnumeration(id) => (optional + 6usize, id.module_index, id.index),
            Pointee.OptionalErased(shape) => (200usize + tag, shape, 0usize),
            Pointee.Store(id) => (300usize + tag, id.index as usize, 0usize),
            Pointee.OptionalStore(id) => (400usize + tag, id.index as usize, 0usize)
        }
    }
}

pub copy enum TypeIdentity { Named(Pointee), Text, Slice(Pointee), Optional(Pointee), Pointer(PointerAccess, Pointee), Erased,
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
            TypeIdentity.Pointer(access, value) => value.identity_key(if let PointerAccess.Mut = access { 10usize } else { 13usize }),
            TypeIdentity.Erased => (16usize, 0usize, 0usize),
            TypeIdentity.ErasedView(shape) => (17usize, shape, 0usize),
            TypeIdentity.Store(id) => (18usize, id.index as usize, 0usize)
        }
    }
}

pub copy enum FieldType {
    Scalar(Scalar), ThinPointer(PointerAccess, Pointee), ByteSlicePointer(PointerAccess), Product(ProductId), Enumeration(EnumId), StaticBytes,
    Optional(CopyPayload), Outcome(OutcomeType), StaticText, BorrowedText, RegionText(usize), RegionSlice(Pointee, usize), RegionReadProduct(ProductId, usize), RegionMutProduct(ProductId, usize),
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
