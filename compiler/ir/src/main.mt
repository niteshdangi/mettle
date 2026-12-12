import alloc.hash_map.Set
import alloc.vec.List
import mettle_foundation.Span
import mettle_types.{ AssemblyOptions, AssemblyPiece, AssemblyRegister, CallableSignature, CSymbol, DataType, Pointee, PointerAccess,
    CopyPayload, EnumId, EnumRepresentation, InlineHint, OutcomeType, ProductId, Scalar, ScalarArray, SliceBacking, SliceElement, TypeIdentity }

module verification;
module layout;
module ownership;
module control_flow;

pub import ownership.verify_result_initialization;

pub copy type FunctionId { pub module_index: usize; pub index: usize }
pub copy type StaticId { pub index: usize }

pub copy enum Arithmetic { Add, Subtract, Multiply, Divide, Remainder }
pub copy enum Comparison { Equal, NotEqual, Less, LessEqual, Greater, GreaterEqual }
pub copy enum Bitwise { And, Or, Xor }
pub copy enum Shift { Left, Right }

pub copy type ExtOp {
    pub kind: u8
    pub flags: u8
    pub type_kind: u8
    pub scalar: Scalar
    pub mod_idx: usize
    pub type_idx: usize
    pub a: usize
    pub b: usize
    pub c: usize
}

extend ExtOp {
    pub static fn encode_type(ty: DataType): (u8, Scalar, usize, usize) {
        match ty {
            DataType.Scalar(s) => (0u8, s, 0usize, 0usize),
            DataType.Product(p) => (1u8, Scalar.Unit, p.module_index, p.index),
            DataType.Enumeration(e) => (2u8, Scalar.Unit, e.module_index, e.index),
            DataType.Pointer(pt) => {
                let acc = if let mettle_types.PointerAccess.Mut = pt.access { 10u8 } else { 0u8 }
                match pt.pointee {
                    mettle_types.Pointee.Scalar(s) => (3u8 + acc, s, 0usize, 0usize),
                    mettle_types.Pointee.Product(p) => (4u8 + acc, Scalar.Unit, p.module_index, p.index),
                    mettle_types.Pointee.Enumeration(e) => (5u8 + acc, Scalar.Unit, e.module_index, e.index),
                    mettle_types.Pointee.Array(a) => (66u8 + acc, a.element, 0usize, a.count),
                    mettle_types.Pointee.Store(id) => (if acc == 0u8 { 83u8 } else { 84u8 }, Scalar.Unit, 0usize, id.index as usize),
                    other => {
                        let payload = other.optional_payload().or_panic()
                        let base = if acc == 0u8 { 50u8 } else { 56u8 }
                        match payload {
                            CopyPayload.Scalar(s) => (base, s, 0usize, 0usize),
                            CopyPayload.Product(p) => (base + 1u8, Scalar.Unit, p.module_index, p.index),
                            CopyPayload.ReadProduct(p) => (base + 2u8, Scalar.Unit, p.module_index, p.index),
                            CopyPayload.Enumeration(e) => (base + 3u8, Scalar.Unit, e.module_index, e.index),
                            CopyPayload.ReadEnumeration(e) => (64u8 + acc, Scalar.Unit, e.module_index, e.index),
                            CopyPayload.Text => (base + 4u8, Scalar.Unit, 0usize, 0usize),
                            CopyPayload.Callable(id) => (base + 5u8, Scalar.Unit, 0usize, id),
                            CopyPayload.Erased(shape) => (if acc == 0u8 { 80u8 } else { 81u8 }, Scalar.Unit, 0usize, shape),
                            CopyPayload.Store(id) => (if acc == 0u8 { 85u8 } else { 86u8 }, Scalar.Unit, 0usize, id.index as usize)
                        }
                    }
                }
            },
            DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) => (6u8, Scalar.U8, 0usize, 0usize),
            DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) => (46u8, Scalar.U8, 0usize, 0usize),
            DataType.TrackedSlice(SliceElement.Product(p), SliceBacking.Anonymous) => (7u8, Scalar.Unit, p.module_index, p.index),
            DataType.TrackedSlice(SliceElement.Byte, _) => (6u8, Scalar.U8, 0usize, 0usize),
            DataType.TrackedSlice(SliceElement.Scalar(s), _) => (8u8, s, 0usize, 0usize),
            DataType.TrackedSlice(SliceElement.Product(p), _) => (7u8, Scalar.Unit, p.module_index, p.index),
            DataType.TrackedSlice(SliceElement.Enumeration(e), _) => (9u8, Scalar.Unit, e.module_index, e.index),
            DataType.TrackedSlice(SliceElement.Text, _) => (24u8, Scalar.Unit, 0usize, 0usize),
            DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Scalar(s)), _) => (33u8, s, 0usize, 0usize),
            DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Product(p)), _) => (34u8, Scalar.Unit, p.module_index, p.index),
            DataType.TrackedSlice(SliceElement.Optional(CopyPayload.ReadProduct(p)), _) => (35u8, Scalar.Unit, p.module_index, p.index),
            DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Enumeration(e)), _) => (36u8, Scalar.Unit, e.module_index, e.index),
            DataType.TrackedSlice(SliceElement.Optional(CopyPayload.ReadEnumeration(e)), _) => (63u8, Scalar.Unit, e.module_index, e.index),
            DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Text), _) => (37u8, Scalar.Unit, 0usize, 0usize),
            DataType.Place(Pointee.Product(p), PointerAccess.Read) => (10u8, Scalar.Unit, p.module_index, p.index),
            DataType.Place(Pointee.Product(p), PointerAccess.Mut) => (11u8, Scalar.Unit, p.module_index, p.index),
            DataType.OptionalCell(p, PointerAccess.Mut) => (12u8, Scalar.Unit, p.module_index, p.index),
            DataType.Place(Pointee.Scalar(s), PointerAccess.Read) => (16u8, s, 0usize, 0usize),
            DataType.Place(Pointee.Scalar(s), PointerAccess.Mut) => (17u8, s, 0usize, 0usize),
            DataType.ByteSlicePointer(acc) => (if let mettle_types.PointerAccess.Mut = acc { 19u8 } else { 18u8 }, Scalar.U8, 0usize, 0usize),
            DataType.Place(Pointee.Enumeration(e), PointerAccess.Read) => (20u8, Scalar.Unit, e.module_index, e.index),
            DataType.Text(SliceBacking.Anonymous) | DataType.Text(SliceBacking.Parameter(_)) => (21u8, Scalar.U8, 0usize, 0usize),
            DataType.Text(SliceBacking.Static) => (47u8, Scalar.U8, 0usize, 0usize),
            DataType.ReadByteProduct(p) => (22u8, Scalar.Unit, p.module_index, p.index),
            DataType.MutableBytes(_) => (23u8, Scalar.U8, 0usize, 0usize),
            DataType.Optional(CopyPayload.Scalar(s)) => (25u8, s, 0usize, 0usize),
            DataType.Optional(CopyPayload.Product(p)) => (26u8, Scalar.Unit, p.module_index, p.index),
            DataType.Optional(CopyPayload.ReadProduct(p)) => (27u8, Scalar.Unit, p.module_index, p.index),
            DataType.Optional(CopyPayload.Enumeration(e)) => (28u8, Scalar.Unit, e.module_index, e.index),
            DataType.Optional(CopyPayload.ReadEnumeration(e)) => (62u8, Scalar.Unit, e.module_index, e.index),
            DataType.Optional(CopyPayload.Text) => (29u8, Scalar.Unit, 0usize, 0usize),
            DataType.Optional(CopyPayload.Callable(id)) => (48u8, Scalar.Unit, 0usize, id),
            DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Callable(id)), _) => (49u8, Scalar.Unit, 0usize, id),
            DataType.Erased(shape) => (77u8, Scalar.Unit, 0usize, shape),
            DataType.Store(id) => (82u8, Scalar.Unit, 0usize, id.index as usize),
            DataType.Optional(CopyPayload.Erased(shape)) => (78u8, Scalar.Unit, 0usize, shape),
            DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Erased(shape)), _) => (79u8, Scalar.Unit, 0usize, shape),
            DataType.Optional(CopyPayload.Store(id)) => (87u8, Scalar.Unit, 0usize, id.index as usize),
            DataType.TrackedSlice(SliceElement.Store(id), _) => (88u8, Scalar.Unit, 0usize, id.index as usize),
            DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Store(id)), _) => (89u8, Scalar.Unit, 0usize, id.index as usize),
            DataType.RegionProduct(p, _) => (30u8, Scalar.Unit, p.module_index, p.index),
            DataType.Callable(c) => (31u8, Scalar.Unit, 0usize, c),
            DataType.OptionalCell(p, PointerAccess.Read) => (32u8, Scalar.Unit, p.module_index, p.index),
            DataType.Array(a) => (38u8, a.element, a.count, 0usize),
            DataType.Place(Pointee.Array(a), PointerAccess.Mut) => (39u8, a.element, a.count, 0usize),
            DataType.Place(Pointee.Array(a), PointerAccess.Read) => (40u8, a.element, a.count, 0usize),
            DataType.AtomicOrdering => (41u8, Scalar.I32, 0usize, 0usize),
            DataType.ReadAtomicPointer(s) => (42u8, s, 0usize, 0usize),
            DataType.RawBytePointer(none) => (43u8, Scalar.U8, 0usize, 0usize),
            DataType.RawBytePointer(present(p)) => (44u8, Scalar.U8, p.module_index, p.index),
            DataType.ExclusiveByteDescriptor(p, _) => (45u8, Scalar.U8, p.module_index, p.index),
            _ => (0u8, Scalar.U8, 0usize, 0usize)
        }
    }

    pub fn decode_type(): DataType {
        if self.type_kind == 64u8 || self.type_kind == 65u8 {
            let access = if self.type_kind == 65u8 { mettle_types.PointerAccess.Mut } else { mettle_types.PointerAccess.Read }
            let payload = CopyPayload.ReadEnumeration(EnumId(self.mod_idx, self.type_idx))
            return DataType.Pointer(mettle_types.ThinPointer(access, mettle_types.Pointee.from_optional(payload)))
        }
        if self.type_kind >= 50u8 && self.type_kind <= 61u8 {
            let (access, payload_kind) = if self.type_kind >= 56u8 {
                (mettle_types.PointerAccess.Mut, self.type_kind - 56u8)
            } else { (mettle_types.PointerAccess.Read, self.type_kind - 50u8) }
            let payload = match payload_kind {
                0u8 => CopyPayload.Scalar(self.scalar),
                1u8 => CopyPayload.Product(ProductId(self.mod_idx, self.type_idx)),
                2u8 => CopyPayload.ReadProduct(ProductId(self.mod_idx, self.type_idx)),
                3u8 => CopyPayload.Enumeration(EnumId(self.mod_idx, self.type_idx)),
                4u8 => CopyPayload.Text,
                _ => CopyPayload.Callable(self.type_idx)
            }
            return DataType.Pointer(mettle_types.ThinPointer(access, mettle_types.Pointee.from_optional(payload)))
        }
        match self.type_kind {
            0u8 => DataType.Scalar(self.scalar),
            1u8 => DataType.Product(ProductId(self.mod_idx, self.type_idx)),
            2u8 => DataType.Enumeration(EnumId(self.mod_idx, self.type_idx)),
            3u8 => DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, mettle_types.Pointee.Scalar(self.scalar))),
            4u8 => DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, mettle_types.Pointee.Product(ProductId(self.mod_idx, self.type_idx)))),
            5u8 => DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, mettle_types.Pointee.Enumeration(EnumId(self.mod_idx, self.type_idx)))),
            13u8 => DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, mettle_types.Pointee.Scalar(self.scalar))),
            14u8 => DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, mettle_types.Pointee.Product(ProductId(self.mod_idx, self.type_idx)))),
            15u8 => DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, mettle_types.Pointee.Enumeration(EnumId(self.mod_idx, self.type_idx)))),
            6u8 => DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous),
            7u8 => DataType.TrackedSlice(SliceElement.Product(ProductId(self.mod_idx, self.type_idx)), SliceBacking.Anonymous),
            8u8 => DataType.TrackedSlice(SliceElement.Scalar(self.scalar), SliceBacking.Anonymous),
            9u8 => DataType.TrackedSlice(SliceElement.Enumeration(EnumId(self.mod_idx, self.type_idx)), SliceBacking.Anonymous),
            10u8 => DataType.Place(Pointee.Product(ProductId(self.mod_idx, self.type_idx)), PointerAccess.Read),
            11u8 => DataType.Place(Pointee.Product(ProductId(self.mod_idx, self.type_idx)), PointerAccess.Mut),
            12u8 => DataType.OptionalCell(ProductId(self.mod_idx, self.type_idx), PointerAccess.Mut),
            16u8 => DataType.Place(Pointee.Scalar(self.scalar), PointerAccess.Read),
            17u8 => DataType.Place(Pointee.Scalar(self.scalar), PointerAccess.Mut),
            18u8 => DataType.ByteSlicePointer(mettle_types.PointerAccess.Read),
            19u8 => DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut),
            20u8 => DataType.Place(Pointee.Enumeration(EnumId(self.mod_idx, self.type_idx)), PointerAccess.Read),
            21u8 => DataType.Text(SliceBacking.Anonymous),
            22u8 => DataType.ReadByteProduct(ProductId(self.mod_idx, self.type_idx)),
            23u8 => DataType.MutableBytes(SliceBacking.Anonymous),
            24u8 => DataType.TrackedSlice(SliceElement.Text, SliceBacking.Anonymous),
            25u8 => DataType.Optional(CopyPayload.Scalar(self.scalar)),
            26u8 => DataType.Optional(CopyPayload.Product(ProductId(self.mod_idx, self.type_idx))),
            27u8 => DataType.Optional(CopyPayload.ReadProduct(ProductId(self.mod_idx, self.type_idx))),
            28u8 => DataType.Optional(CopyPayload.Enumeration(EnumId(self.mod_idx, self.type_idx))),
            29u8 => DataType.Optional(CopyPayload.Text),
            30u8 => DataType.Product(ProductId(self.mod_idx, self.type_idx)),
            31u8 => DataType.Callable(self.type_idx),
            32u8 => DataType.OptionalCell(ProductId(self.mod_idx, self.type_idx), PointerAccess.Read),
            33u8 => DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Scalar(self.scalar)), SliceBacking.Anonymous),
            34u8 => DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Product(ProductId(self.mod_idx, self.type_idx))), SliceBacking.Anonymous),
            35u8 => DataType.TrackedSlice(SliceElement.Optional(CopyPayload.ReadProduct(ProductId(self.mod_idx, self.type_idx))), SliceBacking.Anonymous),
            36u8 => DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Enumeration(EnumId(self.mod_idx, self.type_idx))), SliceBacking.Anonymous),
            62u8 => DataType.Optional(CopyPayload.ReadEnumeration(EnumId(self.mod_idx, self.type_idx))),
            63u8 => DataType.TrackedSlice(SliceElement.Optional(CopyPayload.ReadEnumeration(EnumId(self.mod_idx, self.type_idx))), SliceBacking.Anonymous),
            37u8 => DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Text), SliceBacking.Anonymous),
            38u8 => DataType.Array(ScalarArray(self.scalar, self.mod_idx)),
            39u8 => DataType.Place(Pointee.Array(ScalarArray(self.scalar, self.mod_idx)), PointerAccess.Mut),
            40u8 => DataType.Place(Pointee.Array(ScalarArray(self.scalar, self.mod_idx)), PointerAccess.Read),
            41u8 => DataType.AtomicOrdering,
            42u8 => DataType.ReadAtomicPointer(self.scalar),
            43u8 => DataType.RawBytePointer(none),
            44u8 => DataType.RawBytePointer(present(ProductId(self.mod_idx, self.type_idx))),
            45u8 => DataType.ExclusiveByteDescriptor(ProductId(self.mod_idx, self.type_idx), SliceBacking.Anonymous),
            46u8 => DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Static),
            47u8 => DataType.Text(SliceBacking.Static),
            48u8 => DataType.Optional(CopyPayload.Callable(self.type_idx)),
            49u8 => DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Callable(self.type_idx)), SliceBacking.Anonymous),
            66u8 => DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, mettle_types.Pointee.Array(ScalarArray(self.scalar, self.type_idx)))),
            76u8 => DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, mettle_types.Pointee.Array(ScalarArray(self.scalar, self.type_idx)))),
            77u8 => DataType.Erased(self.type_idx),
            78u8 => DataType.Optional(CopyPayload.Erased(self.type_idx)),
            79u8 => DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Erased(self.type_idx)), SliceBacking.Anonymous),
            80u8 => DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, mettle_types.Pointee.Optional(CopyPayload.Erased(self.type_idx)))),
            81u8 => DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, mettle_types.Pointee.Optional(CopyPayload.Erased(self.type_idx)))),
            82u8 => DataType.Store(mettle_types.TypeId(self.type_idx as u32)),
            83u8 => DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, mettle_types.Pointee.Store(mettle_types.TypeId(self.type_idx as u32)))),
            84u8 => DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, mettle_types.Pointee.Store(mettle_types.TypeId(self.type_idx as u32)))),
            85u8 => DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, mettle_types.Pointee.Optional(CopyPayload.Store(mettle_types.TypeId(self.type_idx as u32))))),
            86u8 => DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, mettle_types.Pointee.Optional(CopyPayload.Store(mettle_types.TypeId(self.type_idx as u32))))),
            87u8 => DataType.Optional(CopyPayload.Store(mettle_types.TypeId(self.type_idx as u32))),
            88u8 => DataType.TrackedSlice(SliceElement.Store(mettle_types.TypeId(self.type_idx as u32)), SliceBacking.Anonymous),
            89u8 => DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Store(mettle_types.TypeId(self.type_idx as u32))), SliceBacking.Anonymous),
            _ => DataType.Scalar(Scalar.Unit)
        }
    }

    pub static fn make(kind: u8, ty: DataType, a: usize, b: usize = 0usize, c: usize = 0usize, flags: u8 = 0u8): ExtOp {
        let (tk, sc, mi, ti) = ExtOp.encode_type(ty)
        ExtOp(kind, flags, tk, sc, mi, ti, a, b, c)
    }
}

pub enum Operation {
    Integer(Scalar, u128), TypeIdentity(TypeIdentity), Boolean(bool), Unit, BlackBox(DataType, usize), EnumVariant(EnumId, u128), EnumTest(EnumId, u128, usize),
    ConstructVariant(EnumId, usize, List<usize>),
    Parameter(usize),
    LocalStorage(DataType, usize), StaticAddress(StaticId), LoadStorage(usize), StoreStorage(usize, usize),
    ProjectOptionalCell(usize), ReplaceOptionalCell(ProductId, usize, usize),
    AtomicOrder(mettle_types.AtomicOrdering), AtomicLoad(usize, usize),
    AtomicCompareExchange(usize, usize, usize, usize, usize),
    ConstructArray(ScalarArray, List<usize>), RepeatArray(ScalarArray, usize), IndexArray(ScalarArray, usize, usize, Scalar),
    IntegerBigEndianBytes(Scalar, usize),
    InitOwned(usize, usize), MoveOwned(usize), BorrowOwned(usize, bool), DropOwned(usize),
    SplitOwned(ProductId, usize, List<usize?>),
    OwnedOptionalPresent(usize),
    StoreOptionalField(ProductId, usize, usize, usize?), BorrowOptionalField(ProductId, usize, usize),
    DropOptionalField(ProductId, usize, usize),
    ProjectStorage(ProductId, usize, usize), LoadField(ProductId, usize, usize), ProjectByteTail(ProductId, usize),
    ProjectOptionalField(ProductId, ProductId, usize, usize),
    ByteFromRef(usize), ByteTransmute(ProductId, usize), ByteReborrow(ProductId, usize),
    Arithmetic(Arithmetic, Scalar, usize, usize),
    Float(Scalar, u64), Negate(Scalar, usize),
    TrailingZeros(Scalar, usize), WrappingSub(Scalar, usize, usize), WrappingAdd(Scalar, usize, usize),
    WrappingMul(Scalar, usize, usize), RotateRight(Scalar, usize, usize),
    Bitwise(Bitwise, Scalar, usize, usize),
    Shift(Shift, Scalar, Scalar, usize, usize),
    Compare(Comparison, Scalar, usize, usize),
    Cast(Scalar, Scalar, usize),
    NullPointer(mettle_types.ThinPointer), PointerEqual(bool, usize, usize),
    PointerAdd(Scalar, usize, usize), PointerCast(Scalar, usize), PointerReadUnaligned(Scalar, usize),
    Ext(ExtOp),
    ByteSliceToRaw(mettle_types.PointerAccess, usize), RawToByteSlice(usize),
    FunctionAddress(FunctionId, usize), IndirectCall(usize, usize, List<usize>, bool),
    // Erased dispatch (port of bootstrap/lowering/erasure.cpp): erase a place to `any I` with a
    // constant method table, call table method `index` with the data pointer as receiver, and read a
    // direct parent's table for a superinterface upcast.
    ErasedData(usize, mettle_types.ThinPointer), ErasedSize(usize), ErasedAlign(usize), ErasedDrop(usize),
    EraseView(mettle_types.ErasedTable, usize), ErasedCall(usize, usize, List<usize>), ErasedUpcast(usize, usize),
    Call(FunctionId, List<usize>), RawWitnessCall(FunctionId, usize, List<usize>), CaptureCall(FunctionId, List<usize>),
    CallVariadic(FunctionId, List<usize>, List<DataType>),
    CallWithArrays(FunctionId, List<usize>, List<ArrayArgument>),
    ConstructOutcome(OutcomeType, bool, usize),
    ConstructOptional(CopyPayload, usize?),
    Construct(ProductId, List<usize>), ConstructStorage(ProductId, List<usize>),
    InitializeResultField(ProductId, usize, usize), ReadResultField(ProductId, usize), FinishResult,
    Project(ProductId, usize, usize),
    StaticView(List<u8>, bool), StaticArrayIndex(usize, usize, Scalar), StaticArrayView(usize),
    SliceLength(usize), SliceIndex(usize, usize, Scalar, DataType, bool),
    SliceRange(usize, usize, usize?, bool, DataType), StackSlice(u32, ProductId, List<usize>), SliceLiteral(SliceElement, List<usize>), CallerLocation(ProductId),
    ByteArrayView(u32, usize, usize, bool, ProductId?), ByteSliceReborrow(u32, usize, bool, ProductId?),
    TextBytes(usize), ByteParts(ProductId, usize),
    InlineAssembly(Assembly), AssemblyOutput(usize, usize)
}

pub type ArrayArgument {
    pub position: usize
    pub element: ProductId
    pub values: List<usize>
}

pub type Assembly {
    pub template: List<AssemblyPiece>
    pub inputs: List<(usize, Scalar, AssemblyRegister, usize?)>
    pub outputs: List<(Scalar, AssemblyRegister)>
    pub options: AssemblyOptions
}

pub type Instruction { pub operation: Operation; pub span: Span }
pub type Edge { pub block: usize; pub arguments: List<usize> }
pub copy enum InvokeTarget { Direct(FunctionId), DirectOwned(FunctionId, usize?, usize?), Indirect(usize, usize) }
pub enum Terminator {
    Return(usize), Raise(usize), Jump(Edge), Branch(usize, Edge, Edge), Abort, Panic(usize),
    CallNever(FunctionId, List<usize>, List<DataType>, Span), Invoke(InvokeTarget, List<usize>, Edge?, Edge, Span),
    SwitchOutcome(OutcomeType, usize, Edge, Edge), SwitchOptional(CopyPayload, usize, Edge, Edge),
    SwitchOwnedOutcome(OutcomeType, usize, usize?, usize?, Edge, Edge),
    SwitchOwnedOptional(CopyPayload, usize, usize, Edge, Edge),
    BranchVariant(EnumId, usize, usize, Edge, Edge),
    BranchOwnedVariant(EnumId, usize, usize, List<usize?>, Edge, Edge),
    BranchReadVariant(EnumId, usize, usize, Edge, Edge),
    BranchOptionalCell(ProductId, usize, Edge, Edge)
}
pub type Block {
    pub parameters: List<DataType>
    pub instructions: List<Instruction>
    pub terminator: Terminator
    pub span: Span
}
pub copy type OwnedRoot { pub value_type: DataType; pub parameter: usize? }
pub type Function {
    pub parameters: List<DataType>
    pub result: DataType
    pub blocks: List<Block>
    pub span: Span
    pub inline_hint: InlineHint
    pub track_caller: bool
    pub unsafe_call: bool
    pub c_symbol: CSymbol?
    pub error: DataType?
    pub result_source: usize?
    pub owned: List<OwnedRoot>
}

extend Function {
    pub fn constructed_result(): ProductId? {
        if self.result_source.is_none(), let DataType.Place(Pointee.Product(id), PointerAccess.Mut) = self.result {
            for block in self.blocks.as_slice() {
                for instruction in block.instructions.as_slice() {
                    match read instruction.operation {
                        Operation.FinishResult | Operation.InitializeResultField(_, _, _) | Operation.ConstructStorage(_, _) => { return present(id) },
                        _ => {}
                    }
                }
            }
        }
        none
    }
}
pub type Product { pub fields: List<DataType>; pub span: Span; pub byte_tail: bool; pub region_field: usize?; pub copyable: bool; pub destructor: FunctionId? }

extend Product {
    internal fn regional_text(index: usize): bool {
        self.region_field.is_present() && self.fields[index].is(DataType.Text(SliceBacking.Anonymous))
    }

    internal fn regional_slice(index: usize): SliceElement? {
        if self.region_field.is_none() { return none }
        if let present((element, SliceBacking.Anonymous)) = self.fields[index].slice() { return present(element) }
        none
    }
}
pub type VariantFields { pub first: usize; pub types: List<DataType> }
pub type Enumeration {
    pub representation: EnumRepresentation
    pub tags: Set<u128>
    pub variants: List<VariantFields>
    pub copyable: bool
    pub span: Span
}
pub type Module {
    pub functions: List<Function>
    pub products: List<Product?>
    pub enumerations: List<Enumeration?>
}
pub type StaticArray { pub element: Scalar; pub values: List<u128>; pub span: Span; pub static_storage: bool }
pub copy type StaticStorage { pub initializer: mettle_types.StaticInitializer; pub span: Span }
pub type Program {
    pub modules: List<Module>
    pub entry: FunctionId?
    pub callables: List<CallableSignature>
    pub static_arrays: List<StaticArray>
    pub statics: List<StaticStorage>
    pub erased: List<mettle_types.ErasedShape>
    pub types: mettle_types.TypeStore
}
pub type VerifiedProgram { program: Program }

extend VerifiedProgram {
    pub fn program(): read Program from self { read self.program }
}

pub copy enum Violation {
    Entry, Parameter, Operand, CallTarget, ArgumentCount, ArgumentType,
    Return, BranchCondition, BranchTarget, EdgeArguments, UnreachableBlock, Product, Enumeration, CImport, Effect, Ownership,
    Uninitialized, UninitializedResult
}
pub copy type InvalidIr { pub violation: Violation; pub span: Span }

pub fn nominal_product(read program: Program, id: ProductId): (read Product from program)? {
    if id.module_index >= program.modules.len() { return none }
    let products = read program.modules[id.module_index].products
    if id.index >= products.len() { return none }
    products[id.index].as_view()
}

pub fn product(read program: Program, id: ProductId): (read Product from program)? {
    if let present(item) = nominal_product(program, id), !item.byte_tail && item.region_field.is_none() {
        present(item)
    } else { none }
}

pub fn enumeration(read program: Program, id: EnumId): (read Enumeration from program)? {
    if id.module_index >= program.modules.len() { return none }
    let enumerations = read program.modules[id.module_index].enumerations
    if id.index >= enumerations.len() { return none }
    enumerations[id.index].as_view()
}

pub fn read_variant_field(read program: Program, field: DataType): DataType {
    if is_owned(program, field) { field.borrowed_field() } else { field }
}

pub fn is_owned(read program: Program, value: DataType): bool {
    if let DataType.Store(id) = value { return program.types.contains(id) && program.types.needs_drop(id) }
    if let DataType.Product(id) | DataType.RegionProduct(id, _) = value,
        let present(item) = nominal_product(program, id) { return !item.copyable && !item.byte_tail }
    if let DataType.Enumeration(id) = value, let present(item) = enumeration(program, id) { return !item.copyable }
    if let DataType.Optional(payload) = value { return is_owned(program, payload.value_type()) }
    if let DataType.Outcome(outcome) = value {
        return is_owned(program, outcome.ok.value_type()) || is_owned(program, outcome.err.value_type())
    }
    false
}

pub fn verify(take program: Program): VerifiedProgram throws InvalidIr {
    var issues = List<InvalidIr>()
    try verification.check_program(program, mut issues)
    VerifiedProgram(take program)
}

// Like `verify`, but every invalid function is listed in `issues`.
pub fn verify_collecting(take program: Program, mut issues: List<InvalidIr>): VerifiedProgram throws InvalidIr {
    let failed = capture verification.check_program(program, mut issues)
    // METTLE_SKIP_VERIFY=1 lets `--emit ir` dump an invalid program for debugging (tests/native-gaps/run.sh).
    if let failure(issue) = failed, std.env.var_os(std.ffi.os_str_from_text("METTLE_SKIP_VERIFY")).is_none() {
        if issues.is_empty() { issues.push(issue) }
        throw issues[0usize]
    }
    VerifiedProgram(take program)
}
