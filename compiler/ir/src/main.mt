import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import mettle_foundation.{ Span, invalid_utf8 }
import mettle_types.{ AssemblyOperand, AssemblyOptions, AssemblyPiece, AssemblyRegister, CallableSignature, CSymbol, DataType,
    CopyPayload, EffectPayload, EnumId, EnumRepresentation, InlineHint, ObjectLayout, OutcomeType, Pointee, ProductId, ProductLayout, Scalar, ScalarArray, SliceBacking, SliceElement, TypeIdentity }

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
                    mettle_types.Pointee.Enumeration(e) => (5u8 + acc, Scalar.Unit, e.module_index, e.index)
                }
            },
            DataType.BorrowedBytes => (6u8, Scalar.U8, 0usize, 0usize),
            DataType.StaticBytes => (46u8, Scalar.U8, 0usize, 0usize),
            DataType.BorrowedProducts(p) => (7u8, Scalar.Unit, p.module_index, p.index),
            DataType.TrackedSlice(SliceElement.Byte, _) => (6u8, Scalar.U8, 0usize, 0usize),
            DataType.TrackedSlice(SliceElement.Scalar(s), _) => (8u8, s, 0usize, 0usize),
            DataType.TrackedSlice(SliceElement.Product(p), _) => (7u8, Scalar.Unit, p.module_index, p.index),
            DataType.TrackedSlice(SliceElement.Enumeration(e), _) => (9u8, Scalar.Unit, e.module_index, e.index),
            DataType.TrackedSlice(SliceElement.Text, _) => (24u8, Scalar.Unit, 0usize, 0usize),
            DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Scalar(s)), _) => (33u8, s, 0usize, 0usize),
            DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Product(p)), _) => (34u8, Scalar.Unit, p.module_index, p.index),
            DataType.TrackedSlice(SliceElement.Optional(CopyPayload.ReadProduct(p)), _) => (35u8, Scalar.Unit, p.module_index, p.index),
            DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Enumeration(e)), _) => (36u8, Scalar.Unit, e.module_index, e.index),
            DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Text), _) => (37u8, Scalar.Unit, 0usize, 0usize),
            DataType.ReadProductPlace(p) => (10u8, Scalar.Unit, p.module_index, p.index),
            DataType.ProductPlace(p) => (11u8, Scalar.Unit, p.module_index, p.index),
            DataType.RawOptionalCell(p) => (12u8, Scalar.Unit, p.module_index, p.index),
            DataType.ReadScalarPlace(s) => (16u8, s, 0usize, 0usize),
            DataType.ScalarPlace(s) => (17u8, s, 0usize, 0usize),
            DataType.ByteSlicePointer(acc) => (if let mettle_types.PointerAccess.Mut = acc { 19u8 } else { 18u8 }, Scalar.U8, 0usize, 0usize),
            DataType.ReadEnumPlace(e) => (20u8, Scalar.Unit, e.module_index, e.index),
            DataType.BorrowedText | DataType.NamedText(_) => (21u8, Scalar.U8, 0usize, 0usize),
            DataType.StaticText => (47u8, Scalar.U8, 0usize, 0usize),
            DataType.ReadByteProduct(p) => (22u8, Scalar.Unit, p.module_index, p.index),
            DataType.MutableBytes(_) => (23u8, Scalar.U8, 0usize, 0usize),
            DataType.Optional(CopyPayload.Scalar(s)) => (25u8, s, 0usize, 0usize),
            DataType.Optional(CopyPayload.Product(p)) => (26u8, Scalar.Unit, p.module_index, p.index),
            DataType.Optional(CopyPayload.ReadProduct(p)) => (27u8, Scalar.Unit, p.module_index, p.index),
            DataType.Optional(CopyPayload.Enumeration(e)) => (28u8, Scalar.Unit, e.module_index, e.index),
            DataType.Optional(CopyPayload.Text) => (29u8, Scalar.Unit, 0usize, 0usize),
            DataType.RegionProduct(p, _) => (30u8, Scalar.Unit, p.module_index, p.index),
            DataType.Callable(c) => (31u8, Scalar.Unit, 0usize, c),
            DataType.ReadOptionalCell(p) => (32u8, Scalar.Unit, p.module_index, p.index),
            DataType.Array(a) => (38u8, a.element, a.count, 0usize),
            DataType.ArrayPlace(a) => (39u8, a.element, a.count, 0usize),
            DataType.ReadArrayPlace(a) => (40u8, a.element, a.count, 0usize),
            DataType.AtomicOrdering => (41u8, Scalar.I32, 0usize, 0usize),
            DataType.ReadAtomicPointer(s) => (42u8, s, 0usize, 0usize),
            DataType.RawBytePointer(none) => (43u8, Scalar.U8, 0usize, 0usize),
            DataType.RawBytePointer(present(p)) => (44u8, Scalar.U8, p.module_index, p.index),
            DataType.ExclusiveByteDescriptor(p, _) => (45u8, Scalar.U8, p.module_index, p.index),
            _ => (0u8, Scalar.U8, 0usize, 0usize)
        }
    }

    pub fn decode_type(): DataType {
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
            6u8 => DataType.BorrowedBytes,
            7u8 => DataType.BorrowedProducts(ProductId(self.mod_idx, self.type_idx)),
            8u8 => DataType.TrackedSlice(SliceElement.Scalar(self.scalar), SliceBacking.Anonymous),
            9u8 => DataType.TrackedSlice(SliceElement.Enumeration(EnumId(self.mod_idx, self.type_idx)), SliceBacking.Anonymous),
            10u8 => DataType.ReadProductPlace(ProductId(self.mod_idx, self.type_idx)),
            11u8 => DataType.ProductPlace(ProductId(self.mod_idx, self.type_idx)),
            12u8 => DataType.RawOptionalCell(ProductId(self.mod_idx, self.type_idx)),
            16u8 => DataType.ReadScalarPlace(self.scalar),
            17u8 => DataType.ScalarPlace(self.scalar),
            18u8 => DataType.ByteSlicePointer(mettle_types.PointerAccess.Read),
            19u8 => DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut),
            20u8 => DataType.ReadEnumPlace(EnumId(self.mod_idx, self.type_idx)),
            21u8 => DataType.BorrowedText,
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
            32u8 => DataType.ReadOptionalCell(ProductId(self.mod_idx, self.type_idx)),
            33u8 => DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Scalar(self.scalar)), SliceBacking.Anonymous),
            34u8 => DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Product(ProductId(self.mod_idx, self.type_idx))), SliceBacking.Anonymous),
            35u8 => DataType.TrackedSlice(SliceElement.Optional(CopyPayload.ReadProduct(ProductId(self.mod_idx, self.type_idx))), SliceBacking.Anonymous),
            36u8 => DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Enumeration(EnumId(self.mod_idx, self.type_idx))), SliceBacking.Anonymous),
            37u8 => DataType.TrackedSlice(SliceElement.Optional(CopyPayload.Text), SliceBacking.Anonymous),
            38u8 => DataType.Array(ScalarArray(self.scalar, self.mod_idx)),
            39u8 => DataType.ArrayPlace(ScalarArray(self.scalar, self.mod_idx)),
            40u8 => DataType.ReadArrayPlace(ScalarArray(self.scalar, self.mod_idx)),
            41u8 => DataType.AtomicOrdering,
            42u8 => DataType.ReadAtomicPointer(self.scalar),
            43u8 => DataType.RawBytePointer(none),
            44u8 => DataType.RawBytePointer(present(ProductId(self.mod_idx, self.type_idx))),
            45u8 => DataType.ExclusiveByteDescriptor(ProductId(self.mod_idx, self.type_idx), SliceBacking.Anonymous),
            46u8 => DataType.StaticBytes,
            47u8 => DataType.StaticText,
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
    StoreOptionalField(ProductId, usize, usize, usize?), BorrowOptionalField(ProductId, usize, usize),
    DropOptionalField(ProductId, usize, usize),
    ProjectStorage(ProductId, usize, usize), LoadField(ProductId, usize, usize), ProjectByteTail(ProductId, usize),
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
    Return(usize), Raise(usize), Jump(Edge), Branch(usize, Edge, Edge), Abort,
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
        if self.result_source.is_none(), let DataType.ProductPlace(id) = self.result {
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

fn lookup(read program: Program, id: FunctionId): (read Function from program)? {
    if id.module_index >= program.modules.len() { return none }
    let module_ir = read program.modules[id.module_index]
    if id.index >= module_ir.functions.len() { return none }
    present(read module_ir.functions[id.index])
}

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

fn region_product(read program: Program, id: ProductId): (read Product from program)? {
    if let present(item) = nominal_product(program, id), !item.byte_tail && item.copyable && item.region_field.is_present() {
        present(item)
    } else { none }
}

fn exclusive_byte_descriptor(read item: Product): bool {
    !item.copyable && !item.byte_tail && item.destructor.is_none() && item.region_field == present(0usize) &&
        item.fields.len() == 1usize && item.fields[0usize].is(DataType.MutableBytes(SliceBacking.Anonymous))
}

fn scoped_byte_view(read program: Program, descriptor: ProductId?, site: u32, writable: bool, span: Span): DataType throws InvalidIr {
    let backing = SliceBacking.Temporary(site)
    if let present(id) = descriptor {
        let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, span) }
        if !writable || !exclusive_byte_descriptor(item) { throw InvalidIr(Violation.Product, span) }
        return DataType.ExclusiveByteDescriptor(id, backing)
    }
    backing.byte_view(writable)
}

fn has_byte_tail(read program: Program, id: ProductId): bool {
    if let present(item) = nominal_product(program, id) { item.byte_tail } else { false }
}

pub fn enumeration(read program: Program, id: EnumId): (read Enumeration from program)? {
    if id.module_index >= program.modules.len() { return none }
    let enumerations = read program.modules[id.module_index].enumerations
    if id.index >= enumerations.len() { return none }
    enumerations[id.index].as_view()
}

fn verify_edge(read function: Function, read values: List<DataType>, read live: Map<u32, usize>, read edge: Edge, span: Span,
    payload: DataType? = none): Unit throws InvalidIr {
    if let present(ty) = payload { try verify_edge_fields(function, values, live, edge, span, [ty]) }
    else {
        let empty = [DataType.Scalar(Scalar.Unit); 0]
        try verify_edge_fields(function, values, live, edge, span, read empty[..])
    }
}

fn compatible_operand(expected: DataType, actual: DataType): bool {
    if expected.accepts(actual) { return true }
    if expected.is_read_place(), let present(stored) = actual.stored_type(),
        let present(read_place) = stored.as_read_place(), read_place.is(expected) { return true }
    match expected {
        DataType.ByteSlicePointer(mettle_types.PointerAccess.Read) =>
            actual.is_byte_view() || actual.is_text() || actual.slice().is_present() || actual.is_receiver_borrow() || actual.stored_type().is_present() ||
            (if let DataType.Pointer(_) | DataType.ByteSlicePointer(_) | DataType.MutableBytes(_) = actual { true } else { false }),
        DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut) | DataType.MutableBytes(_) =>
            (if let DataType.MutableBytes(_) | DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut) | DataType.ArrayPlace(_) | DataType.ProductPlace(_) = actual { true } else { false }),
        DataType.BorrowedBytes | DataType.TrackedSlice(SliceElement.Byte, _) =>
            actual.is_byte_view() || match actual {
                DataType.ByteSlicePointer(_) | DataType.MutableBytes(_) | DataType.TrackedSlice(SliceElement.Scalar(Scalar.U8), _) => true,
                DataType.Array(arr) => arr.element.is(Scalar.U8),
                DataType.ArrayPlace(arr) => arr.element.is(Scalar.U8),
                DataType.ReadArrayPlace(arr) => arr.element.is(Scalar.U8),
                _ => false
            },
        DataType.BorrowedProducts(ep) => match actual {
            DataType.TrackedSlice(SliceElement.Product(ap), _) | DataType.BorrowedProducts(ap) => ep.is(ap),
            DataType.ByteSlicePointer(_) => true,
            _ => false
        },
        DataType.TrackedSlice(el, _) => match actual {
            DataType.TrackedSlice(al, _) => el.is(al) || (el.value_type().is(al.value_type())),
            DataType.BorrowedProducts(ap) => if let SliceElement.Product(ep) = el { ep.is(ap) } else { false },
            DataType.BorrowedBytes | DataType.StaticBytes | DataType.MutableBytes(_) => el.value_type().is_scalar(Scalar.U8),
            DataType.Array(arr) => el.value_type().is_scalar(arr.element),
            DataType.ArrayPlace(arr) => el.value_type().is_scalar(arr.element),
            DataType.ReadArrayPlace(arr) => el.value_type().is_scalar(arr.element),
            DataType.ByteSlicePointer(_) => true,
            _ => false
        },
        DataType.BorrowedText | DataType.StaticText | DataType.NamedText(_) => actual.is_text(),
        DataType.Pointer(_) =>
            (if let DataType.Pointer(_) | DataType.ProductPlace(_) | DataType.ReadProductPlace(_) | DataType.ScalarPlace(_) | DataType.ReadScalarPlace(_) | DataType.ReadEnumPlace(_) | DataType.ArrayPlace(_) | DataType.ReadArrayPlace(_) | DataType.RawOptionalCell(_) | DataType.ReadOptionalCell(_) = actual { true } else { false }),
        DataType.ReadByteProduct(ep) =>
            (if let DataType.Product(ap) | DataType.ReadProductPlace(ap) | DataType.ProductPlace(ap) | DataType.RegionProduct(ap, _) = actual { ep.is(ap) } else { false }),
        DataType.ProductPlace(ep) => match actual {
            DataType.ReadProductPlace(ap) | DataType.ReadByteProduct(ap) => ep.is(ap),
            DataType.Pointer(pt) => if let mettle_types.Pointee.Product(ap) = pt.pointee { ep.is(ap) } else { false },
            _ => false
        },
        DataType.ReadProductPlace(ep) => match actual {
            DataType.ProductPlace(ap) | DataType.ReadByteProduct(ap) | DataType.Product(ap) | DataType.RegionProduct(ap, _) => ep.is(ap),
            DataType.Pointer(pt) => if let mettle_types.Pointee.Product(ap) = pt.pointee { ep.is(ap) } else { false },
            _ => false
        },
        DataType.Array(ea) => match actual {
            DataType.ArrayPlace(aa) => ea.is(aa),
            DataType.ReadArrayPlace(aa) => ea.is(aa),
            _ => false
        },
        DataType.ArrayPlace(ea) => match actual {
            DataType.ReadArrayPlace(aa) => ea.is(aa),
            _ => false
        },
        DataType.ReadScalarPlace(es) => match actual {
            DataType.ScalarPlace(as_) => es.is(as_),
            DataType.Pointer(pt) => pt.is_scalar_pointee(es),
            _ => false
        },
        DataType.ScalarPlace(es) => match actual {
            DataType.ReadScalarPlace(as_) => es.is(as_),
            DataType.Pointer(pt) => pt.is_scalar_pointee(es),
            _ => false
        },
        DataType.ReadEnumPlace(ee) => match actual {
            DataType.Enumeration(ae) => ee.is(ae),
            DataType.Pointer(pt) => if let mettle_types.Pointee.Enumeration(ae) = pt.pointee { ee.is(ae) } else { false },
            _ => false
        },
        DataType.Scalar(es) => match actual {
            DataType.ScalarPlace(as_) | DataType.ReadScalarPlace(as_) => es.is(as_),
            _ => false
        },
        DataType.Enumeration(ee) => match actual {
            DataType.ReadEnumPlace(ae) => ee.is(ae),
            _ => false
        },
        DataType.Product(ep) => match actual {
            DataType.ProductPlace(ap) | DataType.ReadProductPlace(ap) | DataType.ReadByteProduct(ap) => ep.is(ap),
            DataType.RegionProduct(ap, _) => ep.is(ap),
            _ => false
        },
        DataType.RegionProduct(ep, _) => match actual {
            DataType.Product(ap) | DataType.ProductPlace(ap) | DataType.ReadProductPlace(ap) | DataType.ReadByteProduct(ap) | DataType.RegionProduct(ap, _) => ep.is(ap),
            _ => false
        },
        DataType.Optional(CopyPayload.Product(ep)) => match actual {
            DataType.Optional(CopyPayload.ReadProduct(ap)) => ep.is(ap),
            DataType.RawOptionalCell(ap) => ep.is(ap),
            DataType.ReadOptionalCell(ap) => ep.is(ap),
            _ => false
        },
        DataType.Optional(CopyPayload.ReadProduct(ep)) =>
            (if let DataType.Optional(CopyPayload.Product(ap)) = actual { ep.is(ap) } else { false }),
        _ => false
    }
}

fn verify_edge_fields(read function: Function, read values: List<DataType>, read live: Map<u32, usize>, read edge: Edge, span: Span,
    read fields: [DataType], prefix: bool = false): Unit throws InvalidIr {
    if edge.block == 0usize || edge.block >= function.blocks.len() {
        throw InvalidIr(Violation.BranchTarget, span)
    }
    let parameters = read function.blocks[edge.block].parameters
    let count = edge.arguments.len()
    if count + fields.len() != parameters.len() {
        throw InvalidIr(Violation.EdgeArguments, span)
    }
    for index in 0usize..fields.len() {
        let parameter = if prefix { index } else { count + index }
        if !compatible_operand(parameters[parameter], fields[index]) { throw InvalidIr(Violation.EdgeArguments, span) }
    }
    for index in 0usize..count {
        let argument = edge.arguments[index]
        let parameter = if prefix { fields.len() + index } else { index }
        if argument >= values.len() || !compatible_operand(parameters[parameter], values[argument]) {
            throw InvalidIr(Violation.EdgeArguments, span)
        }
        if let present(site) = values[argument].temporary_site() {
            let present(slot) = live.get(site) else { throw InvalidIr(Violation.EdgeArguments, span) }
            if *slot != argument { throw InvalidIr(Violation.EdgeArguments, span) }
        }
    }
}

fn verify_place(read values: List<DataType>, operand: usize, span: Span): DataType throws InvalidIr {
    if operand < values.len(), let present(stored) = values[operand].stored_type() { return stored }
    throw InvalidIr(Violation.Operand, span)
}

pub fn read_variant_field(read program: Program, field: DataType): DataType {
    if is_owned(program, field) { field.as_read_place().or(field) } else { field }
}

pub fn is_owned(read program: Program, value: DataType): bool {
    if let DataType.Product(id) = value, let present(item) = product(program, id) { return !item.copyable && !item.byte_tail }
    if let DataType.Enumeration(id) = value, let present(item) = enumeration(program, id) { return !item.copyable }
    if let DataType.Optional(payload) = value { return is_owned(program, payload.value_type()) }
    if let DataType.Outcome(outcome) = value {
        return is_owned(program, outcome.ok.value_type()) || is_owned(program, outcome.err.value_type())
    }
    false
}

fn owned_root(read function: Function, index: usize, span: Span): DataType throws InvalidIr {
    if index >= function.owned.len() { throw InvalidIr(Violation.Ownership, span) }
    function.owned[index].value_type
}

fn verify_payload(read program: Program, payload: CopyPayload, span: Span, allow_owned: bool = false): Unit throws InvalidIr {
    match payload {
        CopyPayload.Scalar(Scalar.Never) => { throw InvalidIr(Violation.Effect, span) },
        CopyPayload.Scalar(_) => {},
        CopyPayload.Product(id) => {
            if !allow_owned && is_owned(program, DataType.Product(id)) { throw InvalidIr(Violation.Ownership, span) }
            if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, span) }
        },
        CopyPayload.ReadProduct(id) => {
            if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, span) }
        },
        CopyPayload.Enumeration(id) => {
            let present(item) = enumeration(program, id) else { throw InvalidIr(Violation.Enumeration, span) }
            if item.tags.is_empty() { throw InvalidIr(Violation.Enumeration, span) }
            if !allow_owned && !item.copyable { throw InvalidIr(Violation.Ownership, span) }
        },
        CopyPayload.Text => {}
    }
}

fn verify_outcome(read program: Program, outcome: OutcomeType, span: Span): Unit throws InvalidIr {
    try verify_effect_payload(program, outcome.ok, span)
    try verify_effect_payload(program, outcome.err, span)
}

fn verify_effect_payload(read program: Program, effect: EffectPayload, span: Span): Unit throws InvalidIr {
    let ty = effect.value_type()
    if let DataType.Pointer(pointer) = ty {
        try verify_thin_pointer(program, pointer, span)
        return
    }
    let payload = if let DataType.Optional(value) = ty { value }
        else {
            let present(value) = ty.copy_payload() else { throw InvalidIr(Violation.Effect, span) }
            value
        }
    try verify_payload(program, payload, span, true)
}

fn result_edge_payload(read program: Program, read function: Function, target: usize?,
    ty: DataType, span: Span): DataType? throws InvalidIr {
    if is_owned(program, ty) {
        let present(root) = target else { throw InvalidIr(Violation.Ownership, span) }
        if !compatible_operand(try owned_root(function, root, span), ty) {
            throw InvalidIr(Violation.Ownership, span)
        }
        return none
    }
    if let present(root) = target {
        if !compatible_operand(try owned_root(function, root, span), ty) {
            throw InvalidIr(Violation.Ownership, span)
        }
        return none
    }
    present(ty)
}

fn verify_integer_operands(read values: List<DataType>, scalar: Scalar, count: Scalar,
    left: usize, right: usize, span: Span): DataType throws InvalidIr {
    if left >= values.len() || right >= values.len() ||
        scalar.integer_width() == 0u32 || count.integer_width() == 0u32 ||
        !values[left].is(DataType.Scalar(scalar)) || !values[right].is(DataType.Scalar(count)) {
        throw InvalidIr(Violation.Operand, span)
    }
    DataType.Scalar(scalar)
}

fn is_destructor(read program: Program, id: FunctionId, read function: Function): bool {
    if function.parameters.is_empty() { return false }
    let DataType.ProductPlace(owner) = function.parameters[0usize] else { return false }
    let present(item) = product(program, owner) else { return false }
    let present(destructor) = item.destructor else { return false }
    destructor.module_index == id.module_index && destructor.index == id.index
}

fn verify_call(read program: Program, read values: List<DataType>, mut live: Map<u32, usize>, target: FunctionId,
    read arguments: List<usize>, span: Span, read arrays: List<ArrayArgument> = List<ArrayArgument>(),
    raw_receiver: DataType? = none, read variadic: List<DataType> = List<DataType>()): (DataType, DataType?) throws InvalidIr {
    let present(callee) = lookup(program, target) else { throw InvalidIr(Violation.CallTarget, span) }
    if is_destructor(program, target, callee) { throw InvalidIr(Violation.Ownership, span) }
    if raw_receiver.is_present() && (!callee.unsafe_call || callee.c_symbol.is_present() || callee.track_caller ||
        callee.error.is_present() || !callee.result.is_scalar(Scalar.Unit) || callee.parameters.is_empty()) {
        throw InvalidIr(Violation.CallTarget, span)
    }
    if variadic.len() > arguments.len() { throw InvalidIr(Violation.ArgumentCount, span) }
    let fixed = arguments.len() - variadic.len()
    if fixed > callee.parameters.len() || arrays.len() != callee.parameters.len() - fixed {
        throw InvalidIr(Violation.ArgumentCount, span)
    }
    if !variadic.is_empty() {
        let present(symbol) = callee.c_symbol.as_view() else { throw InvalidIr(Violation.CallTarget, span) }
        if !symbol.variadic { throw InvalidIr(Violation.CallTarget, span) }
        for index in 0usize..variadic.len() {
            let operand = arguments[fixed + index]
            if operand >= values.len() || !variadic[index].is_c_vararg() || !variadic[index].is(values[operand]) {
                throw InvalidIr(Violation.ArgumentType, span)
            }
        }
    }
    if !arrays.is_empty() {
        if callee.c_symbol.is_present() { throw InvalidIr(Violation.CallTarget, span) }
        if is_owned(program, callee.result) { throw InvalidIr(Violation.Ownership, span) }
        for parameter in callee.parameters.as_slice() {
            if is_owned(program, parameter) { throw InvalidIr(Violation.Ownership, span) }
        }
    }
    var array_index = 0usize
    var value_index = 0usize
    var result = callee.result
    for index in 0usize..callee.parameters.len() {
        let expected = callee.parameters[index]
        if array_index < arrays.len() && arrays[array_index].position == index {
            let array = read arrays[array_index]
            if is_owned(program, DataType.Product(array.element)) { throw InvalidIr(Violation.Ownership, span) }
            if !expected.is(DataType.BorrowedProducts(array.element)) || array.values.is_empty() {
                throw InvalidIr(Violation.ArgumentType, span)
            }
            for operand in array.values.as_slice() {
                if operand >= values.len() || !values[operand].is(DataType.Product(array.element)) {
                    throw InvalidIr(Violation.ArgumentType, span)
                }
            }
            array_index += 1usize
            continue
        }
        if value_index == arguments.len() { throw InvalidIr(Violation.ArgumentCount, span) }
        let argument = arguments[value_index]
        value_index += 1usize
        if argument >= values.len() { throw InvalidIr(Violation.ArgumentType, span) }
        let actual = values[argument]
        if let present(field) = raw_receiver, index == 0usize {
            let DataType.ProductPlace(product) = expected else { throw InvalidIr(Violation.ArgumentType, span) }
            let pointer = mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, mettle_types.Pointee.Product(product))
            if !field.is(DataType.Pointer(pointer)) || !actual.is(field) { throw InvalidIr(Violation.ArgumentType, span) }
            continue
        }
        if let DataType.MutableBytes(_) | DataType.ExclusiveByteDescriptor(_, _) = expected {
            if let present(site) = actual.temporary_site() {
                let scoped = if let DataType.ExclusiveByteDescriptor(id, _) = expected {
                    DataType.ExclusiveByteDescriptor(id, SliceBacking.Temporary(site))
                } else { DataType.MutableBytes(SliceBacking.Temporary(site)) }
                if !actual.is(scoped) || result.is_receiver_borrow() || result.region_backing().is_present() ||
                    live.remove(site) != present(argument) {
                    throw InvalidIr(Violation.ArgumentType, span)
                }
                continue
            }
            if compatible_operand(expected, actual) { continue }
            throw InvalidIr(Violation.ArgumentType, span)
        }
        if let present(source) = expected.region_parameter() {
            if let present(backing) = expected.call_backing(actual) {
                if let SliceBacking.Temporary(site) = backing {
                    let present(slot) = live.remove(site) else { throw InvalidIr(Violation.ArgumentType, span) }
                    if slot != argument { throw InvalidIr(Violation.ArgumentType, span) }
                }
                if result.region_parameter() == present(source) {
                    let present(resolved) = result.with_backing(backing) else { throw InvalidIr(Violation.ArgumentType, span) }
                    result = resolved
                }
                continue
            }
            if compatible_operand(expected, actual) { continue }
            throw InvalidIr(Violation.ArgumentType, span)
        }
        if (expected.is(DataType.BorrowedBytes) || (if let DataType.TrackedSlice(SliceElement.Byte, _) = expected { true } else { false })),
            !result.is_receiver_borrow(), result.region_backing().is_none(),
            let DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Temporary(site)) = actual {
            let present(slot) = live.remove(site) else { throw InvalidIr(Violation.ArgumentType, span) }
            if slot != argument { throw InvalidIr(Violation.ArgumentType, span) }
            continue
        }
        if !compatible_operand(expected, actual) {
            if std.env.var_os(std.ffi.os_str_from_text("METTLE_AUDIT")).is_present() {
                let (em, ei) = match expected { DataType.ProductPlace(p) | DataType.ReadProductPlace(p) | DataType.Product(p) => (p.module_index, p.index), _ => (999usize, 999usize) }
                let (am, ai) = match actual { DataType.ProductPlace(p) | DataType.ReadProductPlace(p) | DataType.Product(p) => (p.module_index, p.index), _ => (999usize, 999usize) }
                std.io.eprint(f"[AUDIT:arg-mismatch] idx={index} exp=({em},{ei}) act=({am},{ai}) argc={arguments.len()} params={callee.parameters.len()} exp_st={expected.stored_type().is_present()} act_st={actual.stored_type().is_present()}\n")
            }
            throw InvalidIr(Violation.ArgumentType, span)
        }
    }
    (result, callee.error)
}

fn verify_callable(read program: Program, contract: usize, span: Span): Unit throws InvalidIr {
    if contract >= program.callables.len() { throw InvalidIr(Violation.CallTarget, span) }
    let signature = read program.callables[contract]
    if let present(error) = signature.error { try verify_payload(program, error, span) }
    for parameter in signature.parameters.as_slice() {
        if is_owned(program, parameter) { throw InvalidIr(Violation.Ownership, span) }
        if let DataType.Optional(payload) = parameter { try verify_payload(program, payload, span) }
        if let DataType.ReadEnumPlace(_) | DataType.MutableBytes(_) | DataType.ExclusiveByteDescriptor(_, _) = parameter {
            throw InvalidIr(Violation.Parameter, span)
        }
        if let DataType.ProductPlace(id) = parameter, product(program, id).is_none() {
            throw InvalidIr(Violation.Product, span)
        }
    }
}

fn verify_indirect(read program: Program, read values: List<DataType>, target: usize,
    contract: usize, read arguments: List<usize>, span: Span): (DataType, CopyPayload?) throws InvalidIr {
    if target >= values.len() || contract >= program.callables.len() ||
        !values[target].is(DataType.Callable(contract)) { throw InvalidIr(Violation.CallTarget, span) }
    let signature = read program.callables[contract]
    try verify_callable(program, contract, span)
    if arguments.len() != signature.parameters.len() { throw InvalidIr(Violation.ArgumentCount, span) }
    for index in 0usize..arguments.len() {
        let argument = arguments[index]
        if argument >= values.len() || !signature.parameters[index].accepts(values[argument]) {
            throw InvalidIr(Violation.ArgumentType, span)
        }
    }
    let res = if let present(o) = signature.outcome { DataType.Outcome(o) } else { DataType.Scalar(signature.result) }
    (res, signature.error)
}

fn verify_assembly(read values: List<DataType>, read assembly: Assembly, span: Span): DataType throws InvalidIr {
    if assembly.outputs.is_empty() || (assembly.options.pure && !assembly.options.nomem) {
        throw InvalidIr(Violation.Operand, span)
    }
    var tied = List<bool>()
    for (scalar, register) in assembly.outputs.as_slice() {
        if !register.accepts(scalar) { throw InvalidIr(Violation.Operand, span) }
        tied.push(false)
    }
    var used_inputs = List<bool>()
    for (value, scalar, register, target) in assembly.inputs.as_slice() {
        if value >= values.len() || !values[value].is_scalar(scalar) || !register.accepts(scalar) {
            throw InvalidIr(Violation.Operand, span)
        }
        if let present(output) = target {
            if output >= assembly.outputs.len() || tied[output] { throw InvalidIr(Violation.Operand, span) }
            let (out_scalar, out_register) = assembly.outputs[output]
            if !scalar.is(out_scalar) || register.is_vector() != out_register.is_vector() {
                throw InvalidIr(Violation.Operand, span)
            }
            tied[output] = true
        }
        used_inputs.push(target.is_present())
    }
    var used_outputs = List<bool>()
    used_outputs.resize(assembly.outputs.len(), false)
    for piece in assembly.template.as_slice() {
        match piece {
            AssemblyPiece.Byte(byte) => { if byte == 0u8 { throw InvalidIr(Violation.Operand, span) } },
            AssemblyPiece.Operand(operand, modifier) => {
                let register = match operand {
                    AssemblyOperand.Input(index) => {
                        if index >= assembly.inputs.len() || assembly.inputs[index].3.is_present() {
                            throw InvalidIr(Violation.Operand, span)
                        }
                        used_inputs[index] = true
                        assembly.inputs[index].2
                    },
                    AssemblyOperand.Output(index) => {
                        if index >= assembly.outputs.len() { throw InvalidIr(Violation.Operand, span) }
                        used_outputs[index] = true
                        assembly.outputs[index].1
                    }
                }
                if !register.accepts_modifier(modifier) { throw InvalidIr(Violation.Operand, span) }
            }
        }
    }
    for used in used_inputs.as_slice() {
        if !used { throw InvalidIr(Violation.Operand, span) }
    }
    for used in used_outputs.as_slice() {
        if !used { throw InvalidIr(Violation.Operand, span) }
    }
    DataType.Scalar(Scalar.Unit)
}

fn cell_result_source(read function: Function): usize? {
    let DataType.ReadProductPlace(result) = function.result else { return none }
    let present(source) = function.result_source else { return none }
    if source >= function.parameters.len() { return none }
    let DataType.ReadOptionalCell(payload) = function.parameters[source] else { return none }
    if result.is(payload) { present(source) } else { none }
}

fn verify_ext_op(read values: List<DataType>, ext: ExtOp, span: Span): DataType throws InvalidIr {
    let k = ext.kind
    if k == 25u8 {
        if ext.a >= values.len() { throw InvalidIr(Violation.Operand, span) }
        return ext.decode_type()
    }
    if k == 0u8 {
        if ext.a >= values.len() || !values[ext.a].is_scalar(Scalar.Usize) { throw InvalidIr(Violation.Operand, span) }
        return ext.decode_type()
    }
    if k == 1u8 {
        if ext.a >= values.len() { throw InvalidIr(Violation.Operand, span) }
        return DataType.Scalar(Scalar.Usize)
    }
    if k == 2u8 {
        if ext.a >= values.len() { throw InvalidIr(Violation.Operand, span) }
        return DataType.Scalar(Scalar.Bool)
    }
    if k == 3u8 {
        if ext.a >= values.len() { throw InvalidIr(Violation.Operand, span) }
        return ext.decode_type()
    }
    if k == 4u8 {
        if ext.a >= values.len() || ext.b >= values.len() { throw InvalidIr(Violation.Operand, span) }
        let present(sc) = values[ext.b].scalar() else { throw InvalidIr(Violation.Operand, span) }
        if sc.integer_width() == 0u32 { throw InvalidIr(Violation.Operand, span) }
        return values[ext.a]
    }
    if k == 5u8 {
        if ext.a >= values.len() { throw InvalidIr(Violation.Operand, span) }
        return ext.decode_type()
    }
    if k == 6u8 {
        if ext.a >= values.len() || ext.b >= values.len() { throw InvalidIr(Violation.Operand, span) }
        return DataType.Scalar(Scalar.Unit)
    }
    if k == 7u8 {
        if ext.a >= values.len() || ext.b >= values.len() || ext.c >= values.len() ||
            !values[ext.c].is_scalar(Scalar.Usize) { throw InvalidIr(Violation.Operand, span) }
        return DataType.Scalar(Scalar.Unit)
    }
    if k == 8u8 {
        if ext.a >= values.len() || ext.b >= values.len() { throw InvalidIr(Violation.Operand, span) }
        let present(sc) = values[ext.b].scalar() else { throw InvalidIr(Violation.Operand, span) }
        if sc.integer_width() == 0u32 { throw InvalidIr(Violation.Operand, span) }
        return ext.decode_type()
    }
    if k >= 9u8 && k <= 11u8 {
        if ext.a >= values.len() || ext.b >= values.len() ||
            !values[ext.a].is(DataType.Scalar(ext.scalar)) || !values[ext.b].is(DataType.Scalar(ext.scalar)) {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.Optional(CopyPayload.Scalar(ext.scalar))
    }
    if k >= 12u8 && k <= 14u8 {
        if ext.a >= values.len() || ext.b >= values.len() ||
            !values[ext.a].is(DataType.Scalar(ext.scalar)) || !values[ext.b].is(DataType.Scalar(ext.scalar)) {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.Scalar(ext.scalar)
    }
    if k == 15u8 {
        if ext.a >= values.len() || !values[ext.a].is(DataType.Scalar(ext.scalar)) {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.Scalar(if ext.flags == 0u8 || ext.flags == 1u8 { Scalar.U32 } else { ext.scalar })
    }
    if k == 16u8 {
        if ext.a >= values.len() || ext.b >= values.len() ||
            !values[ext.a].is(DataType.Scalar(ext.scalar)) || !values[ext.b].is(DataType.Scalar(Scalar.U32)) {
            throw InvalidIr(Violation.Operand, span)
        }
        return DataType.Scalar(ext.scalar)
    }
    if k == 17u8 {
        if ext.a >= values.len() || ext.b >= values.len() { throw InvalidIr(Violation.Operand, span) }
        return DataType.Scalar(Scalar.Unit)
    }
    if k == 19u8 {
        if ext.a >= values.len() { throw InvalidIr(Violation.Operand, span) }
        return DataType.Scalar(Scalar.Unit)
    }
    if k == 20u8 {
        if ext.a >= values.len() { throw InvalidIr(Violation.Operand, span) }
        return DataType.RawOptionalCell(ProductId(ext.mod_idx, ext.type_idx))
    }
    if k == 21u8 {
        if ext.a >= values.len() || ext.b >= values.len() { throw InvalidIr(Violation.Operand, span) }
        return if ext.flags == 1u8 { DataType.RawOptionalCell(ProductId(ext.mod_idx, ext.type_idx)) }
            else { DataType.ReadProductPlace(ProductId(ext.mod_idx, ext.type_idx)) }
    }
    if k == 22u8 {
        if ext.a >= values.len() { throw InvalidIr(Violation.Operand, span) }
        return DataType.Scalar(ext.scalar)
    }
    if k == 23u8 {
        return DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
    }
    if k == 24u8 {
        if ext.a >= values.len() { throw InvalidIr(Violation.Operand, span) }
        return DataType.Scalar(Scalar.Unit)
    }
    throw InvalidIr(Violation.Operand, span)
}

fn verify_block(read program: Program, read layouts: List<List<LayoutFacts?>>, id: FunctionId,
    read function: Function, read block: Block, mut array_sites: Set<u32>): Unit throws InvalidIr {
    var values = List<DataType>()
    var live = Map<u32, usize>()
    for parameter in block.parameters.as_slice() {
        try verify_value_storage(program, layouts, parameter, block.span)
        if let DataType.Callable(id) = parameter { try verify_callable(program, id, block.span) }
        match parameter {
            DataType.Scalar(Scalar.Never) | DataType.RawBytePointer(_) | DataType.ReadOptionalCell(_) => {
                throw InvalidIr(Violation.Parameter, block.span)
            },
            DataType.Array(array) => {
                if array.hosted_layout().is_none() { throw InvalidIr(Violation.Parameter, block.span) }
            },
            DataType.Pointer(pointer) => try verify_thin_pointer(program, pointer, block.span),
            DataType.ReadAtomicPointer(scalar) => {
                if !scalar.has_scalar_storage() { throw InvalidIr(Violation.Parameter, block.span) }
            },
            DataType.ArrayPlace(array) | DataType.ReadArrayPlace(array) => {
                if array.hosted_layout().is_none() { throw InvalidIr(Violation.Parameter, block.span) }
            },
            DataType.Product(id) | DataType.ProductPlace(id) | DataType.ReadProductPlace(id) | DataType.BorrowedProducts(id) => {
                if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, block.span) }
            },
            DataType.ReadByteProduct(id) => {
                if !has_byte_tail(program, id) { throw InvalidIr(Violation.Product, block.span) }
            },
            DataType.RegionProduct(id, _) => {
                if region_product(program, id).is_none() { throw InvalidIr(Violation.Product, block.span) }
            },
            DataType.ExclusiveByteDescriptor(_, _) => { throw InvalidIr(Violation.Parameter, block.span) },
            DataType.TrackedSlice(SliceElement.Product(id), _) => {
                if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, block.span) }
            },
            DataType.TrackedSlice(SliceElement.Enumeration(id), _) => {
                if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, block.span) }
            },
            DataType.TrackedSlice(SliceElement.Optional(payload), _) => try verify_payload(program, payload, block.span, true),
            DataType.Enumeration(id) | DataType.ReadEnumPlace(id) => {
                if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, block.span) }
            },
            DataType.Outcome(outcome) => try verify_outcome(program, outcome, block.span),
            DataType.Optional(payload) => try verify_payload(program, payload, block.span, true),
            DataType.ScalarPlace(scalar) | DataType.ReadScalarPlace(scalar) => {
                if !scalar.has_scalar_storage() { throw InvalidIr(Violation.Parameter, block.span) }
            },
            _ => {}
        }
        if let present(site) = parameter.temporary_site(), live.insert(site, values.len()).is_present() {
            throw InvalidIr(Violation.Parameter, block.span)
        }
        values.push(parameter)
    }
    for instruction in block.instructions.as_slice() {
        let span = instruction.span
        let result = match read instruction.operation {
            Operation.Integer(scalar, bits) => {
                if scalar.is(Scalar.Char) {
                    if !valid_character(bits) { throw InvalidIr(Violation.Operand, span) }
                } else if scalar.integer_width() == 0u32 || bits > scalar.integer_mask() {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Scalar(scalar)
            },
            Operation.Float(scalar, bits) => {
                if !scalar.is_float() || (scalar.is(Scalar.F32) && bits > 0xffffffffu64) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Scalar(scalar)
            },
            Operation.Negate(scalar, operand) => {
                if !scalar.is_float() || operand >= values.len() || !values[operand].is_scalar(scalar) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Scalar(scalar)
            },
            Operation.TypeIdentity(identity) => {
                let valid = match identity {
                    TypeIdentity.Named(Pointee.Product(id)) => nominal_product(program, id).is_present(),
                    TypeIdentity.Slice(Pointee.Product(id)) => nominal_product(program, id).is_present() && !has_byte_tail(program, id),
                    TypeIdentity.Named(Pointee.Enumeration(id)) | TypeIdentity.Slice(Pointee.Enumeration(id)) =>
                        enumeration(program, id).is_present(),
                    _ => true
                }
                if !valid { throw InvalidIr(Violation.Operand, span) }
                DataType.Scalar(Scalar.U64)
            },
            Operation.Boolean(_) => DataType.Scalar(Scalar.Bool),
            Operation.EnumVariant(id, bits) => {
                let present(item) = enumeration(program, id) else { throw InvalidIr(Violation.Enumeration, span) }
                if item.variants.is_empty() {
                    if !item.tags.contains(bits) { throw InvalidIr(Violation.Operand, span) }
                } else {
                    if bits >= (item.variants.len() as u128) || !item.variants[bits as usize].types.is_empty() {
                        throw InvalidIr(Violation.Operand, span)
                    }
                }
                DataType.Enumeration(id)
            },
            Operation.ConstructVariant(id, variant, arguments) => {
                let present(item) = enumeration(program, id) else { throw InvalidIr(Violation.Enumeration, span) }
                if variant >= item.variants.len() { throw InvalidIr(Violation.Enumeration, span) }
                let fields = read item.variants[variant].types
                if arguments.len() != fields.len() { throw InvalidIr(Violation.ArgumentCount, span) }
                for index in 0usize..fields.len() {
                    let argument = arguments[index]
                    if argument >= values.len() || !compatible_operand(fields[index], values[argument]) {
                        throw InvalidIr(Violation.Operand, span)
                    }
                }
                DataType.Enumeration(id)
            },
            Operation.EnumTest(id, bits, operand) => {
                let present(item) = enumeration(program, id) else { throw InvalidIr(Violation.Enumeration, span) }
                let tag_ok = if item.variants.is_empty() { item.tags.contains(bits) }
                    else { item.tags.contains(bits) || bits < (item.variants.len() as u128) }
                if operand >= values.len() || !compatible_operand(DataType.Enumeration(id), values[operand]) || !tag_ok {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Scalar(Scalar.Bool)
            },
            Operation.StaticView(bytes, text) => {
                if text && invalid_utf8(bytes.as_slice()).is_present() { throw InvalidIr(Violation.Operand, span) }
                if text { DataType.StaticText } else { DataType.StaticBytes }
            },
            Operation.StaticArrayIndex(array, index, offset) => {
                if array >= program.static_arrays.len() || index >= values.len() || !values[index].is_scalar(offset) ||
                    !(offset.is(Scalar.I32) || offset.is(Scalar.Usize)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Scalar(program.static_arrays[array].element)
            },
            Operation.StaticArrayView(array) => {
                if array >= program.static_arrays.len() || !program.static_arrays[array].static_storage {
                    throw InvalidIr(Violation.Operand, span)
                }
                let el = program.static_arrays[array].element
                if el.is(Scalar.U8) { DataType.StaticBytes }
                else { DataType.TrackedSlice(SliceElement.Scalar(el), SliceBacking.Static) }
            },
            Operation.SliceLength(operand) => {
                if operand >= values.len() || values[operand].temporary_site().is_present() {
                    throw InvalidIr(Violation.Operand, span)
                }
                let ok = values[operand].slice_element().is_present() || values[operand].is_text() ||
                    match values[operand] {
                        DataType.ByteSlicePointer(_) | DataType.ReadByteProduct(_) | DataType.Array(_) | DataType.ArrayPlace(_) | DataType.ReadArrayPlace(_) => true,
                        DataType.ProductPlace(id) | DataType.ReadProductPlace(id) => has_byte_tail(program, id),
                        DataType.Pointer(pt) => if let mettle_types.Pointee.Product(id) = pt.pointee { has_byte_tail(program, id) } else { false },
                        _ => false
                    }
                if !ok { throw InvalidIr(Violation.Operand, span) }
                DataType.Scalar(Scalar.Usize)
            },
            Operation.TextBytes(operand) => {
                if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
                if let present(backing) = values[operand].text_backing() {
                    backing.view(SliceElement.Byte)
                } else if let DataType.ReadByteProduct(_) | DataType.BorrowedBytes | DataType.StaticBytes = values[operand] {
                    DataType.BorrowedBytes
                } else {
                    throw InvalidIr(Violation.Operand, span)
                }
            },
            Operation.ByteParts(id, operand) => {
                let present(item) = product(program, id) else { throw InvalidIr(Violation.Product, span) }
                let pointer = DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, mettle_types.Pointee.Scalar(Scalar.U8)))
                if !item.copyable || operand >= values.len() || !values[operand].is(DataType.RawBytePointer(none)) ||
                    item.fields.len() != 2usize || !item.fields[0usize].is(pointer) || !item.fields[1usize].is_scalar(Scalar.Usize) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Product(id)
            },
            Operation.SliceIndex(base, index, scalar, element, writable) => {
                if base >= values.len() || values[base].temporary_site().is_present() ||
                    index >= values.len() || !values[index].is_scalar(scalar) ||
                    !(scalar.is(Scalar.I32) || scalar.is(Scalar.Usize)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                let expected = if let present(el) = values[base].slice_element() { el }
                    else {
                        match values[base] {
                            DataType.ByteSlicePointer(_) | DataType.ReadByteProduct(_) => DataType.Scalar(Scalar.U8),
                            DataType.ProductPlace(id) | DataType.ReadProductPlace(id) => {
                                if !has_byte_tail(program, id) { throw InvalidIr(Violation.Operand, span) }
                                DataType.Scalar(Scalar.U8)
                            },
                            DataType.Pointer(pt) => {
                                if let mettle_types.Pointee.Product(id) = pt.pointee, has_byte_tail(program, id) { DataType.Scalar(Scalar.U8) }
                                else { throw InvalidIr(Violation.Operand, span) }
                            },
                            DataType.Array(arr) => DataType.Scalar(arr.element),
                            DataType.ArrayPlace(arr) => DataType.Scalar(arr.element),
                            DataType.ReadArrayPlace(arr) => DataType.Scalar(arr.element),
                            _ => { throw InvalidIr(Violation.Operand, span) }
                        }
                    }
                if !expected.is(element) { throw InvalidIr(Violation.Operand, span) }
                if is_owned(program, expected) { throw InvalidIr(Violation.Ownership, span) }
                if writable {
                    match values[base] {
                        DataType.MutableBytes(_) | DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut) => DataType.ScalarPlace(Scalar.U8),
                        DataType.ArrayPlace(arr) => DataType.ScalarPlace(arr.element),
                        _ => { throw InvalidIr(Violation.Operand, span) }
                    }
                } else { expected }
            },
            Operation.SliceRange(base, lower, upper, inclusive, element) => {
                if base >= values.len() || lower >= values.len() || !values[lower].is_scalar(Scalar.Usize) ||
                    (inclusive && upper.is_none()) {
                    throw InvalidIr(Violation.Operand, span)
                }
                if let present(bound) = upper, bound >= values.len() || !values[bound].is_scalar(Scalar.Usize) {
                    throw InvalidIr(Violation.Operand, span)
                }
                var arr_result: DataType? = none
                let expected = if let present(el) = values[base].slice_element() { el }
                    else if values[base].is_text() { DataType.Scalar(Scalar.U8) }
                    else {
                        match values[base] {
                            DataType.ByteSlicePointer(_) | DataType.ReadByteProduct(_) => DataType.Scalar(Scalar.U8),
                            DataType.ProductPlace(id) | DataType.ReadProductPlace(id) => {
                                if !has_byte_tail(program, id) { throw InvalidIr(Violation.Operand, span) }
                                arr_result = present(DataType.BorrowedBytes)
                                DataType.Scalar(Scalar.U8)
                            },
                            DataType.Pointer(pt) => {
                                if let mettle_types.Pointee.Product(id) = pt.pointee, has_byte_tail(program, id) {
                                    arr_result = present(DataType.BorrowedBytes)
                                    DataType.Scalar(Scalar.U8)
                                } else { throw InvalidIr(Violation.Operand, span) }
                            },
                            DataType.Array(arr) => {
                                arr_result = present(if arr.element.is(Scalar.U8) { DataType.BorrowedBytes } else { DataType.TrackedSlice(SliceElement.Scalar(arr.element), SliceBacking.Anonymous) })
                                DataType.Scalar(arr.element)
                            },
                            DataType.ArrayPlace(arr) => {
                                arr_result = present(if arr.element.is(Scalar.U8) { DataType.BorrowedBytes } else { DataType.TrackedSlice(SliceElement.Scalar(arr.element), SliceBacking.Anonymous) })
                                DataType.Scalar(arr.element)
                            },
                            DataType.ReadArrayPlace(arr) => {
                                arr_result = present(if arr.element.is(Scalar.U8) { DataType.BorrowedBytes } else { DataType.TrackedSlice(SliceElement.Scalar(arr.element), SliceBacking.Anonymous) })
                                DataType.Scalar(arr.element)
                            },
                            _ => { throw InvalidIr(Violation.Operand, span) }
                        }
                    }
                if !expected.is(element) { throw InvalidIr(Violation.Operand, span) }
                if let present(site) = values[base].temporary_site() {
                    if !element.is_scalar(Scalar.U8) { throw InvalidIr(Violation.Operand, span) }
                    let present(slot) = live.remove(site) else { throw InvalidIr(Violation.Operand, span) }
                    if slot != base { throw InvalidIr(Violation.Operand, span) }
                }
                let bv = values[base]
                arr_result.or(bv)
            },
            Operation.StackSlice(site, element, operands) => {
                if is_owned(program, DataType.Product(element)) { throw InvalidIr(Violation.Ownership, span) }
                let slot_site = site
                if !array_sites.insert(slot_site) || operands.is_empty() || product(program, element).is_none() {
                    throw InvalidIr(Violation.Product, span)
                }
                let present(layout) = layouts[element.module_index][element.index] else { throw InvalidIr(Violation.Product, span) }
                if layout.address_only || !layout.object.array_fits(operands.len()) { throw InvalidIr(Violation.Product, span) }
                for operand in operands.as_slice() {
                    if operand >= values.len() || !values[operand].is(DataType.Product(element)) {
                        throw InvalidIr(Violation.ArgumentType, span)
                    }
                }
                DataType.TrackedSlice(SliceElement.Product(element), SliceBacking.Temporary(site))
            },
            Operation.SliceLiteral(element, operands) => {
                let expected = element.value_type()
                for operand in operands.as_slice() {
                    if operand >= values.len() || !compatible_operand(expected, values[operand]) {
                        throw InvalidIr(Violation.Operand, span)
                    }
                }
                SliceBacking.Anonymous.view(element)
            },
            Operation.Unit => DataType.Scalar(Scalar.Unit),
            Operation.BlackBox(ty, operand) => {
                if operand >= values.len() || !values[operand].is(ty) {
                    throw InvalidIr(Violation.Operand, span)
                }
                if let DataType.Scalar(Scalar.Never) | DataType.RawBytePointer(_) | DataType.ReadOptionalCell(_) | DataType.RawOptionalCell(_) = ty {
                    throw InvalidIr(Violation.Operand, span)
                }
                if let present(site) = ty.temporary_site(), live.remove(site) != present(operand) {
                    throw InvalidIr(Violation.Operand, span)
                }
                ty
            },
            Operation.Parameter(index) => {
                if index >= function.parameters.len() { throw InvalidIr(Violation.Parameter, span) }
                let parameter = function.parameters[index]
                if is_owned(program, parameter) { throw InvalidIr(Violation.Ownership, span) }
                parameter
            },
            Operation.InitOwned(root, value) => {
                let ty = try owned_root(function, root, span)
                if value >= values.len() || !compatible_operand(ty, values[value]) {
                    throw InvalidIr(Violation.Ownership, span)
                }
                DataType.Scalar(Scalar.Unit)
            },
            Operation.MoveOwned(root) => try owned_root(function, root, span),
            Operation.BorrowOwned(root, writable) => {
                let ty = try owned_root(function, root, span)
                let place = if writable {
                    if let present(p) = ty.as_place() { present(p) }
                    else if let DataType.RegionProduct(id, _) = ty { present(DataType.ProductPlace(id)) }
                    else if let DataType.MutableBytes(_) | DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut) | DataType.Pointer(_) | DataType.Optional(_) | DataType.Outcome(_) = ty { present(ty) }
                    else { none }
                } else {
                    if let present(p) = ty.as_read_place() { present(p) }
                    else if let DataType.RegionProduct(id, _) = ty { present(DataType.ReadProductPlace(id)) }
                    else if ty.is_text() || ty.is_byte_view() || ty.slice().is_present() || ty.is_receiver_borrow() || (if let DataType.Optional(_) | DataType.Outcome(_) | DataType.Pointer(_) | DataType.ByteSlicePointer(_) | DataType.MutableBytes(_) = ty { true } else { false }) { present(ty) }
                    else { none }
                }
                let present(result) = place else { throw InvalidIr(Violation.Ownership, span) }
                result
            },
            Operation.DropOwned(root) => {
                let _ = try owned_root(function, root, span)
                DataType.Scalar(Scalar.Unit)
            },
            Operation.SplitOwned(id, source, fields) => {
                let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if item.copyable || item.byte_tail || item.region_field.is_present() || item.destructor.is_present() {
                    throw InvalidIr(Violation.Ownership, span)
                }
                if !(try owned_root(function, source, span)).is(DataType.Product(id)) {
                    throw InvalidIr(Violation.Ownership, span)
                }
                if fields.len() != item.fields.len() { throw InvalidIr(Violation.ArgumentCount, span) }
                var used = Set<usize>()
                let _ = used.insert(source)
                for index in 0usize..fields.len() {
                    let field = item.fields[index]
                    if is_owned(program, field) {
                        let present(destination) = fields[index] else { throw InvalidIr(Violation.Ownership, span) }
                        let seen_root = destination
                        if !used.insert(seen_root) { throw InvalidIr(Violation.Ownership, span) }
                        if !(try owned_root(function, destination, span)).is(field) {
                            throw InvalidIr(Violation.Ownership, span)
                        }
                    } else if fields[index].is_present() { throw InvalidIr(Violation.Ownership, span) }
                }
                DataType.Scalar(Scalar.Unit)
            },
            Operation.StoreOptionalField(id, member, place, operand) => {
                let present(item) = product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if place >= values.len() || member >= item.fields.len() || !values[place].is(DataType.ProductPlace(id)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                let DataType.Optional(payload) = item.fields[member] else { throw InvalidIr(Violation.Operand, span) }
                if let present(value) = operand {
                    if value >= values.len() || !values[value].is(payload.value_type()) {
                        throw InvalidIr(Violation.Operand, span)
                    }
                }
                DataType.Scalar(Scalar.Unit)
            },
            Operation.BorrowOptionalField(id, member, place) => {
                let present(item) = product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if place >= values.len() || member >= item.fields.len() || !values[place].is(DataType.ProductPlace(id)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                let DataType.Optional(CopyPayload.Product(target)) = item.fields[member] else {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.ProductPlace(target)
            },
            Operation.DropOptionalField(id, member, place) => {
                let present(item) = product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if place >= values.len() || member >= item.fields.len() || !values[place].is(DataType.ProductPlace(id)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                let DataType.Optional(_) = item.fields[member] else { throw InvalidIr(Violation.Operand, span) }
                DataType.Scalar(Scalar.Unit)
            },
            Operation.LocalStorage(value, initial) => {
                let present(place) = value.as_place() else { throw InvalidIr(Violation.Operand, span) }
                if initial >= values.len() || !compatible_operand(value, values[initial]) {
                    throw InvalidIr(Violation.Operand, span)
                }
                place
            },
            Operation.ConstructArray(array, operands) => {
                if array.hosted_layout().is_none() || operands.len() != array.count {
                    throw InvalidIr(Violation.Operand, span)
                }
                for operand in operands.as_slice() {
                    if operand >= values.len() || !values[operand].is_scalar(array.element) {
                        throw InvalidIr(Violation.Operand, span)
                    }
                }
                DataType.Array(array)
            },
            Operation.IntegerBigEndianBytes(scalar, operand) => {
                let width = scalar.integer_width()
                if width == 0u32 || operand >= values.len() || !values[operand].is_scalar(scalar) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Array(ScalarArray(Scalar.U8, (width / 8u32) as usize))
            },
            Operation.RepeatArray(array, operand) => {
                if array.hosted_layout().is_none() || operand >= values.len() || !values[operand].is_scalar(array.element) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Array(array)
            },
            Operation.ByteArrayView(site, count, operand, writable, descriptor) => {
                if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let present(DataType.Array(array)) = values[operand].stored_type() else {
                    throw InvalidIr(Violation.Operand, span)
                }
                if !array.element.is(Scalar.U8) || array.count != count { throw InvalidIr(Violation.Operand, span) }
                if writable && !values[operand].is(DataType.ArrayPlace(array)) { throw InvalidIr(Violation.Operand, span) }
                try scoped_byte_view(program, descriptor, site, writable, span)
            },
            Operation.ByteSliceReborrow(site, operand, writable, descriptor) => {
                if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
                match values[operand] {
                    DataType.MutableBytes(_) | DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut) | DataType.ExclusiveByteDescriptor(_, _) => {},
                    _ => { throw InvalidIr(Violation.Operand, span) }
                }
                try scoped_byte_view(program, descriptor, site, writable, span)
            },
            Operation.IndexArray(array, base, index, offset) => {
                if array.hosted_layout().is_none() || base >= values.len() || index >= values.len() || !values[index].is_scalar(offset) ||
                    !(offset.is(Scalar.I32) || offset.is(Scalar.Usize)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                match values[base] {
                    DataType.ArrayPlace(found) => {
                        if !array.is(found) { throw InvalidIr(Violation.Operand, span) }
                        DataType.ScalarPlace(array.element)
                    },
                    DataType.ReadArrayPlace(found) => {
                        if !array.is(found) { throw InvalidIr(Violation.Operand, span) }
                        DataType.ReadScalarPlace(array.element)
                    },
                    _ => { throw InvalidIr(Violation.Operand, span) }
                }
            },
            Operation.StaticAddress(id) => {
                if id.index >= program.statics.len() { throw InvalidIr(Violation.Operand, span) }
                match program.statics[id.index].initializer {
                    mettle_types.StaticInitializer.Scalar(scalar, _) => DataType.ReadScalarPlace(scalar),
                    mettle_types.StaticInitializer.AtomicNull(scalar) => DataType.ReadAtomicPointer(scalar),
                    mettle_types.StaticInitializer.EmptyOptionalCell(payload) => DataType.ReadOptionalCell(payload)
                }
            },
            Operation.ProjectOptionalCell(place) => {
                if place >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let DataType.ReadOptionalCell(payload) = values[place] else { throw InvalidIr(Violation.Operand, span) }
                DataType.RawOptionalCell(payload)
            },
            Operation.ReplaceOptionalCell(payload, pointer, source) => {
                if pointer >= values.len() || !values[pointer].is(DataType.RawOptionalCell(payload)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                let optional = DataType.Optional(CopyPayload.Product(payload))
                if !(try owned_root(function, source, span)).is(optional) { throw InvalidIr(Violation.Ownership, span) }
                DataType.Scalar(Scalar.Unit)
            },
            Operation.AtomicOrder(_) => DataType.AtomicOrdering,
            Operation.AtomicLoad(address, order) => {
                if address >= values.len() || order >= values.len() || !values[order].is(DataType.AtomicOrdering) {
                    throw InvalidIr(Violation.Operand, span)
                }
                let DataType.ReadAtomicPointer(pointee) = values[address] else {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, Pointee.Scalar(pointee)))
            },
            Operation.AtomicCompareExchange(address, expected, desired, success_order, failure_order) => {
                if address >= values.len() || expected >= values.len() || desired >= values.len() ||
                    success_order >= values.len() || failure_order >= values.len() {
                    throw InvalidIr(Violation.Operand, span)
                }
                let DataType.ReadAtomicPointer(pointee) = values[address] else {
                    throw InvalidIr(Violation.Operand, span)
                }
                let pointer = mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, Pointee.Scalar(pointee))
                let ty = DataType.Pointer(pointer)
                if !values[expected].is(ty) || !values[desired].is(ty) ||
                    !values[success_order].is(DataType.AtomicOrdering) || !values[failure_order].is(DataType.AtomicOrdering) {
                    throw InvalidIr(Violation.Operand, span)
                }
                let payload = EffectPayload.Pointer(pointer)
                DataType.Outcome(OutcomeType(payload, payload))
            },
            Operation.LoadStorage(place) => {
                let value = try verify_place(values, place, span)
                if is_owned(program, value) { throw InvalidIr(Violation.Ownership, span) }
                value
            },
            Operation.StoreStorage(place, operand) => {
                let stored = try verify_place(values, place, span)
                if is_owned(program, stored) { throw InvalidIr(Violation.Ownership, span) }
                if values[place].is_read_place() || operand >= values.len() || !compatible_operand(stored, values[operand]) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Scalar(Scalar.Unit)
            },
            Operation.ProjectByteTail(id, operand) => {
                if !has_byte_tail(program, id) || operand >= values.len() {
                    throw InvalidIr(Violation.Operand, span)
                }
                let ok = values[operand].is(DataType.ReadByteProduct(id)) || values[operand].is_byte_view() || values[operand].is_text() ||
                    match values[operand] {
                        DataType.Product(p) | DataType.ProductPlace(p) | DataType.ReadProductPlace(p) => p.is(id),
                        DataType.MutableBytes(_) | DataType.ByteSlicePointer(_) => true,
                        _ => false
                    }
                if !ok { throw InvalidIr(Violation.Operand, span) }
                DataType.BorrowedBytes
            },
            Operation.ByteFromRef(operand) => {
                if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let ok = values[operand].is_byte_view() || values[operand].is_text() ||
                    (if let DataType.MutableBytes(_) | DataType.ByteSlicePointer(_) | DataType.ReadByteProduct(_) = values[operand] { true } else { false })
                if !ok { throw InvalidIr(Violation.Operand, span) }
                DataType.RawBytePointer(none)
            },
            Operation.ByteSliceToRaw(access, operand) => {
                if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let allowed = match values[operand] {
                    DataType.MutableBytes(_) | DataType.ByteSlicePointer(mettle_types.PointerAccess.Mut) => true,
                    other => access as u32 == mettle_types.PointerAccess.Read as u32 && (other.is_byte_view() || other.is_text() || other.slice().is_present() || (if let DataType.ByteSlicePointer(_) | DataType.ReadByteProduct(_) | DataType.RawBytePointer(_) = other { true } else { false }))
                }
                if !allowed { throw InvalidIr(Violation.Operand, span) }
                DataType.ByteSlicePointer(access)
            },
            Operation.RawToByteSlice(operand) => {
                if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let ok = match values[operand] {
                    DataType.ByteSlicePointer(_) | DataType.RawBytePointer(_) => true,
                    DataType.Product(id) => {
                        if let present(item) = nominal_product(program, id) {
                            item.copyable && item.fields.len() == 2usize &&
                                (if let DataType.Pointer(_) = item.fields[0usize] { true } else { false }) &&
                                item.fields[1usize].is_scalar(Scalar.Usize)
                        } else { false }
                    },
                    _ => false
                }
                if !ok { throw InvalidIr(Violation.Operand, span) }
                DataType.BorrowedBytes
            },
            Operation.ByteTransmute(id, operand) => {
                if !has_byte_tail(program, id) || operand >= values.len() ||
                    !values[operand].is(DataType.RawBytePointer(none)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.RawBytePointer(present(id))
            },
            Operation.ByteReborrow(id, operand) => {
                if !has_byte_tail(program, id) || operand >= values.len() ||
                    !values[operand].is(DataType.RawBytePointer(present(id))) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.ReadByteProduct(id)
            },
            Operation.ProjectStorage(id, member, operand) => {
                let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if operand >= values.len() || member >= item.fields.len() { throw InvalidIr(Violation.Operand, span) }
                let base = values[operand]
                let is_read = if let present(stored) = base.stored_type() {
                    if !stored.is(DataType.Product(id)) { throw InvalidIr(Violation.Operand, span) }
                    base.is_read_place()
                } else if let DataType.Pointer(pt) = base, let mettle_types.Pointee.Product(p) = pt.pointee, p.is(id) {
                    if let mettle_types.PointerAccess.Read = pt.access { true } else { false }
                } else { throw InvalidIr(Violation.Operand, span) }
                let member_type = item.fields[member]
                let result = if is_read {
                    if let present(place) = member_type.as_read_place() { present(place) }
                    else if let DataType.RegionProduct(p, _) = member_type { present(DataType.ReadProductPlace(p)) }
                    else if let DataType.Optional(CopyPayload.Product(p)) = member_type { present(DataType.RawOptionalCell(p)) }
                    else { none }
                } else {
                    if let present(place) = member_type.as_place() { present(place) }
                    else if let DataType.RegionProduct(p, _) = member_type { present(DataType.ProductPlace(p)) }
                    else if let DataType.Optional(CopyPayload.Product(p)) = member_type { present(DataType.RawOptionalCell(p)) }
                    else { none }
                }
                let present(place) = result else { throw InvalidIr(Violation.Operand, span) }
                place
            },
            Operation.LoadField(id, member, operand) => {
                let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if operand >= values.len() || member >= item.fields.len() { throw InvalidIr(Violation.Operand, span) }
                let base_ok = if let present(stored) = values[operand].stored_type() { stored.is(DataType.Product(id)) }
                    else if let DataType.Pointer(pt) = values[operand], let mettle_types.Pointee.Product(p) = pt.pointee { p.is(id) }
                    else { false }
                if !base_ok { throw InvalidIr(Violation.Operand, span) }
                let field = item.fields[member]
                if is_owned(program, field) {
                    if let DataType.Optional(CopyPayload.Product(p)) = field { DataType.RawOptionalCell(p) }
                    else if let present(place) = field.as_place() { place }
                    else { field }
                } else { field }
            },
            Operation.Arithmetic(_, scalar, left, right) => {
                if scalar.is_float() {
                    if left >= values.len() || right >= values.len() ||
                        !values[left].is_scalar(scalar) || !values[right].is_scalar(scalar) {
                        throw InvalidIr(Violation.Operand, span)
                    }
                    DataType.Scalar(scalar)
                } else {
                    try verify_integer_operands(values, scalar, scalar, left, right, span)
                }
            },
            Operation.WrappingSub(scalar, left, right) | Operation.WrappingAdd(scalar, left, right) | Operation.WrappingMul(scalar, left, right) =>
                try verify_integer_operands(values, scalar, scalar, left, right, span),
            Operation.RotateRight(scalar, left, right) =>
                try verify_integer_operands(values, scalar, Scalar.U32, left, right, span),
            Operation.TrailingZeros(scalar, operand) => {
                if operand >= values.len() || scalar.integer_width() == 0u32 || !values[operand].is_scalar(scalar) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Scalar(Scalar.U32)
            },
            Operation.Bitwise(_, scalar, left, right) => {
                if scalar.is(Scalar.Bool) {
                    if left >= values.len() || right >= values.len() ||
                        !values[left].is_scalar(Scalar.Bool) || !values[right].is_scalar(Scalar.Bool) {
                        throw InvalidIr(Violation.Operand, span)
                    }
                    DataType.Scalar(Scalar.Bool)
                } else {
                    try verify_integer_operands(values, scalar, scalar, left, right, span)
                }
            },
            Operation.Shift(_, scalar, count, left, right) =>
                try verify_integer_operands(values, scalar, count, left, right, span),
            Operation.Cast(source, target, operand) => {
                let enum_id: EnumId? = if operand < values.len() {
                    match values[operand] {
                        DataType.Enumeration(id) | DataType.ReadEnumPlace(id) => present(id),
                        _ => none
                    }
                } else { none }
                let valid_src = operand < values.len() && (values[operand].is(DataType.Scalar(source)) ||
                    (if let present(id) = enum_id, let present(item) = enumeration(program, id) {
                        if item.variants.is_empty() {
                            item.representation.tag().is_present() && item.representation.tag().or_panic().is(source)
                        } else {
                            source.integer_width() == 32u32
                        }
                    } else { false }))
                if !valid_src || !source.casts_to(target) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Scalar(target)
            },
            Operation.PointerAdd(scalar, base, offset) => {
                if offset >= values.len() || !values[offset].is_scalar(Scalar.Usize) || base >= values.len() {
                    throw InvalidIr(Violation.Operand, span)
                }
                let DataType.Pointer(pointer) = values[base] else { throw InvalidIr(Violation.Operand, span) }
                if !scalar.has_scalar_storage() || !pointer.is_scalar_pointee(scalar) { throw InvalidIr(Violation.Operand, span) }
                values[base]
            },
            Operation.NullPointer(pointer) => {
                try verify_thin_pointer(program, pointer, span)
                DataType.Pointer(pointer)
            },
            Operation.PointerEqual(_, left, right) => {
                if left >= values.len() || right >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let DataType.Pointer(_) = values[left] else { throw InvalidIr(Violation.Operand, span) }
                let DataType.Pointer(_) = values[right] else { throw InvalidIr(Violation.Operand, span) }
                DataType.Scalar(Scalar.Bool)
            },
            Operation.PointerCast(target, operand) => {
                if operand >= values.len() || !target.has_scalar_storage() { throw InvalidIr(Violation.Operand, span) }
                let access = match values[operand] {
                    DataType.Pointer(pointer) => pointer.access,
                    DataType.ByteSlicePointer(access) => access,
                    DataType.RawBytePointer(_) => mettle_types.PointerAccess.Read,
                    _ => { throw InvalidIr(Violation.Operand, span) }
                }
                DataType.Pointer(mettle_types.ThinPointer(access, mettle_types.Pointee.Scalar(target)))
            },
            Operation.PointerReadUnaligned(scalar, operand) => {
                if operand >= values.len() { throw InvalidIr(Violation.Operand, span) }
                let DataType.Pointer(pointer) = values[operand] else { throw InvalidIr(Violation.Operand, span) }
                if !scalar.has_scalar_storage() || !pointer.is_scalar_pointee(scalar) { throw InvalidIr(Violation.Operand, span) }
                DataType.Scalar(scalar)
            },
            Operation.Ext(ext) => try verify_ext_op(values, ext, span),
            Operation.Compare(_, scalar, left, right) => {
                if left >= values.len() || right >= values.len() ||
                    !values[left].is(DataType.Scalar(scalar)) || !values[right].is(DataType.Scalar(scalar)) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Scalar(Scalar.Bool)
            },
            Operation.FunctionAddress(target, contract) => {
                let present(callee) = lookup(program, target) else { throw InvalidIr(Violation.CallTarget, span) }
                if contract >= program.callables.len() || callee.c_symbol.is_present() ||
                    callee.track_caller || is_destructor(program, target, callee) {
                    throw InvalidIr(Violation.CallTarget, span)
                }
                try verify_callable(program, contract, span)
                let signature = read program.callables[contract]
                if callee.unsafe_call && !signature.unsafe_call {
                    if std.env.var_os(std.ffi.os_str_from_text("METTLE_AUDIT")).is_present() { std.io.eprint(f"[AUDIT:fnaddr] unsafe target=({target.module_index},{target.index}) c={contract}\n") }
                    throw InvalidIr(Violation.CallTarget, span)
                }
                let effect_matches = match (callee.error, signature.error) {
                    (none, none) => true,
                    (present(actual), present(error)) => actual.is(error.value_type()),
                    _ => false
                }
                let result_matches = if let present(o) = signature.outcome { callee.result.is(DataType.Outcome(o)) }
                    else { callee.result.is_scalar(signature.result) }
                if !effect_matches || !result_matches || callee.parameters.len() != signature.parameters.len() {
                    if std.env.var_os(std.ffi.os_str_from_text("METTLE_AUDIT")).is_present() {
                        std.io.eprint(f"[AUDIT:fnaddr] sig eff={effect_matches} res={result_matches} plen={callee.parameters.len()}/{signature.parameters.len()} c={contract}\n")
                    }
                    throw InvalidIr(Violation.CallTarget, span)
                }
                for index in 0usize..signature.parameters.len() {
                    if !callee.parameters[index].is(signature.parameters[index]) {
                        if std.env.var_os(std.ffi.os_str_from_text("METTLE_AUDIT")).is_present() {
                            std.io.eprint(f"[AUDIT:fnaddr] param idx={index} c={contract}\n")
                        }
                        throw InvalidIr(Violation.CallTarget, span)
                    }
                }
                DataType.Callable(contract)
            },
            Operation.IndirectCall(target, contract, arguments, capturing) => {
                let (result, effect) = try verify_indirect(program, values, target, contract, arguments, span)
                if capturing, let present(error) = effect {
                    let present(ok_p) = result.effect_payload() else { throw InvalidIr(Violation.Effect, span) }
                    DataType.Outcome(OutcomeType(ok_p, error.as_effect()))
                } else {
                    if capturing || effect.is_present() { throw InvalidIr(Violation.Effect, span) }
                    result
                }
            },
            Operation.Call(target, arguments) => {
                let (result, error) = try verify_call(program, values, mut live, target, arguments, span)
                if error.is_present() || result.is_scalar(Scalar.Never) { throw InvalidIr(Violation.CallTarget, span) }
                result
            },
            Operation.CallVariadic(target, arguments, variadic) => {
                if variadic.is_empty() { throw InvalidIr(Violation.ArgumentCount, span) }
                let (result, error) = try verify_call(program, values, mut live, target, arguments, span, variadic: variadic)
                if error.is_present() || result.is_scalar(Scalar.Never) { throw InvalidIr(Violation.CallTarget, span) }
                result
            },
            Operation.RawWitnessCall(target, field, arguments) => {
                if !is_destructor(program, id, function) { throw InvalidIr(Violation.Ownership, span) }
                let DataType.ProductPlace(owner) = function.parameters[0usize] else { throw InvalidIr(Violation.Ownership, span) }
                let item = product(program, owner).or_panic()
                if field >= item.fields.len() { throw InvalidIr(Violation.Operand, span) }
                let (result, _) = try verify_call(program, values, mut live, target, arguments, span,
                    List<ArrayArgument>(), present(item.fields[field]))
                result
            },
            Operation.CallWithArrays(target, arguments, arrays) => {
                if arrays.is_empty() { throw InvalidIr(Violation.ArgumentCount, span) }
                let (result, error) = try verify_call(program, values, mut live, target, arguments, span, arrays)
                if error.is_present() || result.is_scalar(Scalar.Never) {
                    throw InvalidIr(Violation.CallTarget, span)
                }
                for array in arrays.as_slice() {
                    let id = array.element
                    if id.module_index >= layouts.len() || id.index >= layouts[id.module_index].len() {
                        throw InvalidIr(Violation.Product, span)
                    }
                    let present(layout) = layouts[id.module_index][id.index] else { throw InvalidIr(Violation.Product, span) }
                    if layout.address_only || !layout.object.array_fits(array.values.len()) { throw InvalidIr(Violation.Product, span) }
                }
                result
            },
            Operation.CaptureCall(target, arguments) => {
                let (result, effect) = try verify_call(program, values, mut live, target, arguments, span)
                let present(error) = effect else { throw InvalidIr(Violation.Effect, span) }
                let ok = if let present(p) = result.effect_payload() { p }
                    else if result.is_scalar(Scalar.Never) { EffectPayload.Scalar(Scalar.Unit) }
                    else if result.is_text() || result.is_byte_view() || result.slice().is_present() ||
                        (if let DataType.MutableBytes(_) | DataType.ByteSlicePointer(_) | DataType.ReadByteProduct(_) = result { true } else { false }) {
                        EffectPayload.Text
                    } else if result.stored_type().is_present() {
                        EffectPayload.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
                    } else { throw InvalidIr(Violation.Effect, span) }
                let present(err) = error.effect_payload() else { throw InvalidIr(Violation.Effect, span) }
                let outcome = OutcomeType(ok, err)
                try verify_outcome(program, outcome, span)
                DataType.Outcome(outcome)
            },
            Operation.ConstructOutcome(outcome, failed, value) => {
                try verify_outcome(program, outcome, span)
                let payload = if failed { outcome.err } else { outcome.ok }
                if value >= values.len() || !compatible_operand(payload.value_type(), values[value]) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Outcome(outcome)
            },
            Operation.ConstructOptional(payload, value) => {
                try verify_payload(program, payload, span, true)
                if let present(slot) = value, (slot >= values.len() || !compatible_operand(payload.value_type(), values[slot])) {
                    throw InvalidIr(Violation.Operand, span)
                }
                DataType.Optional(payload)
            },
            Operation.InlineAssembly(assembly) => try verify_assembly(values, assembly, span),
            Operation.AssemblyOutput(source, output) => {
                let start = block.parameters.len()
                if source < start || source >= values.len() { throw InvalidIr(Violation.Operand, span) }
                match read block.instructions[source - start].operation {
                    Operation.InlineAssembly(assembly) => {
                        if output >= assembly.outputs.len() { throw InvalidIr(Violation.Operand, span) }
                        DataType.Scalar(assembly.outputs[output].0)
                    },
                    _ => { throw InvalidIr(Violation.Operand, span) }
                }
            },
            Operation.CallerLocation(id) => {
                let present(item) = product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if !item.copyable || item.fields.len() != 3usize || !item.fields[0usize].is(DataType.StaticBytes) ||
                    !item.fields[1usize].is(DataType.Scalar(Scalar.U64)) || !item.fields[2usize].is(DataType.Scalar(Scalar.U64)) {
                    throw InvalidIr(Violation.Product, span)
                }
                DataType.Product(id)
            },
            Operation.ConstructStorage(id, arguments) => {
                let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if item.byte_tail || item.region_field.is_present() || item.destructor.is_present() {
                    throw InvalidIr(Violation.Product, span)
                }
                let present(layout) = layouts[id.module_index][id.index] else { throw InvalidIr(Violation.Product, span) }
                if !layout.address_only { throw InvalidIr(Violation.Product, span) }
                if arguments.len() != item.fields.len() { throw InvalidIr(Violation.ArgumentCount, span) }
                for index in 0usize..arguments.len() {
                    let field = item.fields[index]
                    match field {
                        DataType.Scalar(scalar) => {
                            if !scalar.has_scalar_storage() { throw InvalidIr(Violation.Product, span) }
                        },
                        DataType.Array(_) => {},
                        _ => { throw InvalidIr(Violation.Product, span) }
                    }
                    let argument = arguments[index]
                    if argument >= values.len() || !values[argument].is(field) {
                        throw InvalidIr(Violation.ArgumentType, span)
                    }
                }
                DataType.ProductPlace(id)
            },
            Operation.InitializeResultField(id, member, operand) => {
                let field = try result_field(program, function, id, member, span)
                if operand >= values.len() || !values[operand].is(field) {
                    throw InvalidIr(Violation.ArgumentType, span)
                }
                DataType.Scalar(Scalar.Unit)
            },
            Operation.ReadResultField(id, member) => {
                let field = try result_field(program, function, id, member, span)
                if let DataType.Array(array) = field { DataType.ReadArrayPlace(array) }
                else { field }
            },
            Operation.FinishResult => {
                let present(result) = function.constructed_result() else { throw InvalidIr(Violation.Return, span) }
                let returned = match read block.terminator {
                    Terminator.Return(slot) => slot,
                    _ => { throw InvalidIr(Violation.Return, span) }
                }
                if returned != values.len() || values.len() + 1usize != block.parameters.len() + block.instructions.len() {
                    throw InvalidIr(Violation.Return, span)
                }
                DataType.ProductPlace(result)
            },
            Operation.Construct(id, arguments) => {
                let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if item.byte_tail { throw InvalidIr(Violation.Product, span) }
                if arguments.len() != item.fields.len() { throw InvalidIr(Violation.ArgumentCount, span) }
                var ty = DataType.Product(id)
                for index in 0usize..arguments.len() {
                    let argument = arguments[index]
                    if argument >= values.len() { throw InvalidIr(Violation.ArgumentType, span) }
                    let actual = values[argument]
                    if item.region_field == present(index) {
                        if let present(backing) = item.fields[index].call_backing(actual) {
                            if let SliceBacking.Temporary(_) = backing { throw InvalidIr(Violation.ArgumentType, span) }
                            ty = DataType.RegionProduct(id, backing)
                        } else if !compatible_operand(item.fields[index], actual) {
                            throw InvalidIr(Violation.ArgumentType, span)
                        }
                    } else if !compatible_operand(item.fields[index], actual) {
                        throw InvalidIr(Violation.ArgumentType, span)
                    }
                }
                ty
            },
            Operation.Project(id, member, operand) => {
                let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, span) }
                if member >= item.fields.len() || operand >= values.len() || item.byte_tail {
                    throw InvalidIr(Violation.Operand, span)
                }
                if let DataType.Array(_) = item.fields[member] { throw InvalidIr(Violation.Operand, span) }
                if item.region_field.is_present() {
                    if let DataType.RegionProduct(actual, backing) = values[operand] {
                        if !actual.is(id) { throw InvalidIr(Violation.Operand, span) }
                        if let SliceBacking.Temporary(_) = backing { throw InvalidIr(Violation.Operand, span) }
                        if item.region_field == present(member) {
                            let present((element, _)) = item.fields[member].slice() else { throw InvalidIr(Violation.Product, span) }
                            backing.view(element)
                        } else { item.fields[member] }
                    } else if compatible_operand(DataType.Product(id), values[operand]) {
                        item.fields[member]
                    } else { throw InvalidIr(Violation.Operand, span) }
                } else {
                    if is_owned(program, item.fields[member]) { throw InvalidIr(Violation.Ownership, span) }
                    if !compatible_operand(DataType.Product(id), values[operand]) { throw InvalidIr(Violation.Operand, span) }
                    item.fields[member]
                }
            }
        }
        try verify_value_storage(program, layouts, result, span)
        if let present(site) = result.temporary_site(), live.insert(site, values.len()).is_present() {
            throw InvalidIr(Violation.Operand, span)
        }
        values.push(result)
    }
    match read block.terminator {
        Terminator.Return(value) => {
            if function.result.is_scalar(Scalar.Never) || value >= values.len() {
                throw InvalidIr(Violation.Return, block.span)
            }
            let actual = values[value]
            if let DataType.TrackedSlice(el, SliceBacking.Parameter(_)) = function.result,
                let DataType.TrackedSlice(al, SliceBacking.Anonymous) = actual, el.is(al) {
            } else if let DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Parameter(_)) = function.result,
                actual.is(DataType.BorrowedBytes) || actual.is(DataType.StaticBytes) {
            } else if let DataType.TrackedSlice(SliceElement.Product(ep), SliceBacking.Parameter(_)) = function.result,
                let DataType.BorrowedProducts(ap) = actual, ep.is(ap) {
            } else if let DataType.ProductPlace(ep) = function.result, let DataType.Product(ap) = actual, ep.is(ap) {
            } else if function.unsafe_call && function.result.is_text() && actual.is(DataType.BorrowedBytes) {
            } else if !compatible_operand(function.result, actual) { throw InvalidIr(Violation.Return, block.span) }
            let slice_result = function.result.is(DataType.BorrowedBytes) || function.result.slice().is_present()
            if let DataType.ProductPlace(_) = function.result {
                if value < block.parameters.len() { throw InvalidIr(Violation.Return, block.span) }
                var place = value
                loop {
                    if place < block.parameters.len() { throw InvalidIr(Violation.Return, block.span) }
                    match read block.instructions[place - block.parameters.len()].operation {
                        Operation.Parameter(index) => {
                            if function.result_source != present(index) { throw InvalidIr(Violation.Return, block.span) }
                            break
                        },
                        Operation.ConstructStorage(id, _) => {
                            let present(result) = function.constructed_result() else { throw InvalidIr(Violation.Return, block.span) }
                            if !id.is(result) { throw InvalidIr(Violation.Return, block.span) }
                            break
                        },
                        Operation.ProjectStorage(_, _, base) | Operation.BorrowOptionalField(_, _, base) | Operation.BlackBox(_, base) => {
                            place = base
                        },
                        Operation.FinishResult | Operation.Call(_, _) | Operation.Ext(_) | Operation.Construct(_, _) | Operation.MoveOwned(_) => { break },
                        _ => { throw InvalidIr(Violation.Return, block.span) }
                    }
                }
            } else if (function.result.is_receiver_borrow() || slice_result) && cell_result_source(function).is_none() {
                let source = function.result_source
                let byte_receiver = if let DataType.ReadByteProduct(_) = function.result { source.is_none() } else { slice_result || function.result.is_text() }
                var place = value
                loop {
                    if place < block.parameters.len() { break }
                    match read block.instructions[place - block.parameters.len()].operation {
                        Operation.Parameter(index) => {
                            if index != source.or(0usize) { throw InvalidIr(Violation.Return, block.span) }
                            break
                        },
                        Operation.BorrowOwned(root, _) => {
                            if root >= function.owned.len() { throw InvalidIr(Violation.Return, block.span) }
                            let root_ty = function.owned[root].value_type
                            let has_region = match root_ty {
                                DataType.RegionProduct(_, _) => true,
                                DataType.Product(id) => product_holds_region_borrow(program, id),
                                _ => root_ty.is_byte_view() || root_ty.is_text() || root_ty.slice().is_present() || root_ty.is_receiver_borrow()
                            }
                            if function.owned[root].parameter != present(source.or(0usize)) && !has_region {
                                throw InvalidIr(Violation.Return, block.span)
                            }
                            break
                        },
                        Operation.StaticView(_, _) | Operation.StaticArrayView(_) | Operation.StaticAddress(_) => { break },
                        Operation.BlackBox(_, base) => { place = base },
                        Operation.ProjectStorage(_, _, base) | Operation.IndexArray(_, base, _, _) => {
                            place = base
                        },
                        Operation.ByteReborrow(_, base) | Operation.ByteTransmute(_, base) | Operation.ByteFromRef(base) | Operation.TextBytes(base) | Operation.RawToByteSlice(base) | Operation.ByteSliceToRaw(_, base) => {
                            if function.result_source.is_none() && !byte_receiver { throw InvalidIr(Violation.Return, block.span) }
                            place = base
                        },
                        Operation.SliceRange(base, _, _, _, _) | Operation.SliceIndex(base, _, _, _, true) | Operation.ByteSliceReborrow(_, base, _, _) | Operation.BorrowOptionalField(_, _, base) | Operation.ByteArrayView(_, _, base, _, _) => {
                            if !byte_receiver && source.is_none() { throw InvalidIr(Violation.Return, block.span) }
                            place = base
                        },
                        Operation.Call(target, arguments) => {
                            let present(callee) = lookup(program, target) else { throw InvalidIr(Violation.Return, block.span) }
                            let index = if let present(index) = callee.result_source { index }
                                else if callee.result.is(DataType.BorrowedBytes) || callee.result.is_receiver_borrow() || callee.result.slice().is_present() || callee.result.is_text() || callee.result.stored_type().is_present() || (if let DataType.MutableBytes(_) | DataType.ByteSlicePointer(_) = callee.result { true } else { false }) { 0usize }
                                else { throw InvalidIr(Violation.Return, block.span) }
                            if arguments.is_empty() { break }
                            if index >= arguments.len() { throw InvalidIr(Violation.Return, block.span) }
                            place = arguments[index]
                        },
                        Operation.Construct(_, args) => {
                            if args.is_empty() { throw InvalidIr(Violation.Return, block.span) }
                            place = args[0usize]
                        },
                        Operation.ProjectByteTail(_, base) => {
                            place = base
                        },
                        Operation.Project(_, member, base) => {
                            if base >= block.parameters.len() {
                                match read block.instructions[base - block.parameters.len()].operation {
                                    Operation.Construct(_, args) => {
                                        if member < args.len() { place = args[member] } else { place = base }
                                    },
                                    _ => { place = base }
                                }
                            } else {
                                place = base
                            }
                        },
                        Operation.LoadField(_, _, base) => {
                            place = base
                        },
                        Operation.LoadStorage(base) => {
                            if values[base].stored_type().is_none() { throw InvalidIr(Violation.Return, block.span) }
                            place = base
                        },
                        Operation.Ext(ext) => {
                            if ext.kind != 8u8 && ext.kind != 3u8 && ext.kind != 4u8 && ext.kind != 20u8 && ext.kind != 21u8 && ext.kind != 25u8 { throw InvalidIr(Violation.Return, block.span) }
                            break
                        },
                        _ => { throw InvalidIr(Violation.Return, block.span) }
                    }
                }
            }
        },
        Terminator.Raise(value) => {
            let present(error) = function.error else { throw InvalidIr(Violation.Effect, block.span) }
            if value >= values.len() || !compatible_operand(error, values[value]) { throw InvalidIr(Violation.Effect, block.span) }
        },
        Terminator.Abort => {},
        Terminator.CallNever(target, arguments, variadic, span) => {
            let (result, error) = try verify_call(program, values, mut live, target, arguments, span, variadic: variadic)
            if error.is_present() || !result.is_scalar(Scalar.Never) { throw InvalidIr(Violation.CallTarget, span) }
        },
        Terminator.Invoke(target, arguments, succeeded, failed, span) => {
            let (result, effect) = match target {
                InvokeTarget.Direct(id) | InvokeTarget.DirectOwned(id, _, _) =>
                    try verify_call(program, values, mut live, id, arguments, span),
                InvokeTarget.Indirect(operand, contract) => {
                    let (result, error) = try verify_indirect(program, values, operand, contract, arguments, span)
                    (result, if let present(error) = error { present(error.value_type()) } else { none })
                }
            }
            let present(error) = effect else { throw InvalidIr(Violation.Effect, span) }
            let present(outer) = function.error else { throw InvalidIr(Violation.Effect, span) }
            if !error.is(outer) || result.is_scalar(Scalar.Never) == succeeded.is_present() {
                throw InvalidIr(Violation.Effect, span)
            }
            let (success_root, failure_root) = if let InvokeTarget.DirectOwned(_, ok, err) = target {
                (ok, err)
            } else { (none, none) }
            let ok = try result_edge_payload(program, function, success_root, result, span)
            let err = try result_edge_payload(program, function, failure_root, error, span)
            if let present(edge) = succeeded.as_view() {
                if edge.block == failed.block { throw InvalidIr(Violation.BranchTarget, span) }
                try verify_edge(function, values, live, edge, span, ok)
            }
            try verify_edge(function, values, live, failed, span, err)
        },
        Terminator.SwitchOutcome(outcome, value, succeeded, failed) => {
            if is_owned(program, DataType.Outcome(outcome)) { throw InvalidIr(Violation.Ownership, block.span) }
            if value >= values.len() || !values[value].is(DataType.Outcome(outcome)) {
                throw InvalidIr(Violation.Operand, block.span)
            }
            if succeeded.block == failed.block { throw InvalidIr(Violation.BranchTarget, block.span) }
            try verify_edge(function, values, live, succeeded, block.span, present(outcome.ok.value_type()))
            try verify_edge(function, values, live, failed, block.span, present(outcome.err.value_type()))
        },
        Terminator.SwitchOwnedOutcome(outcome, source, success_root, failure_root, succeeded, failed) => {
            let ty = DataType.Outcome(outcome)
            try verify_outcome(program, outcome, block.span)
            if !(try owned_root(function, source, block.span)).is(ty) {
                throw InvalidIr(Violation.Ownership, block.span)
            }
            if succeeded.block == failed.block { throw InvalidIr(Violation.BranchTarget, block.span) }
            let ok = try result_edge_payload(program, function, success_root, outcome.ok.value_type(), block.span)
            let err = try result_edge_payload(program, function, failure_root, outcome.err.value_type(), block.span)
            try verify_edge(function, values, live, succeeded, block.span, ok)
            try verify_edge(function, values, live, failed, block.span, err)
        },
        Terminator.SwitchOptional(payload, value, yes, no) => {
            try verify_payload(program, payload, block.span, true)
            if value >= values.len() || !compatible_operand(DataType.Optional(payload), values[value]) {
                throw InvalidIr(Violation.Operand, block.span)
            }
            if yes.block == no.block { throw InvalidIr(Violation.BranchTarget, block.span) }
            try verify_edge(function, values, live, yes, block.span, present(payload.value_type()))
            try verify_edge(function, values, live, no, block.span)
        },
        Terminator.SwitchOwnedOptional(payload, source, destination, yes, no) => {
            let ty = DataType.Optional(payload)
            try verify_payload(program, payload, block.span, true)
            if !(try owned_root(function, source, block.span)).is(ty) ||
                !compatible_operand(payload.value_type(), try owned_root(function, destination, block.span)) {
                throw InvalidIr(Violation.Ownership, block.span)
            }
            if yes.block == no.block { throw InvalidIr(Violation.BranchTarget, block.span) }
            try verify_edge(function, values, live, yes, block.span)
            try verify_edge(function, values, live, no, block.span)
        },
        Terminator.BranchVariant(id, variant, value, yes, no) => {
            if is_owned(program, DataType.Enumeration(id)) { throw InvalidIr(Violation.Ownership, block.span) }
            let present(item) = enumeration(program, id) else { throw InvalidIr(Violation.Enumeration, block.span) }
            if variant >= item.variants.len() || value >= values.len() || !compatible_operand(DataType.Enumeration(id), values[value]) {
                throw InvalidIr(Violation.Operand, block.span)
            }
            if yes.block == no.block { throw InvalidIr(Violation.BranchTarget, block.span) }
            try verify_edge_fields(function, values, live, yes, block.span, item.variants[variant].types.as_slice())
            try verify_edge(function, values, live, no, block.span)
        },
        Terminator.BranchOwnedVariant(id, variant, source, fields, yes, no) => {
            if !is_owned(program, DataType.Enumeration(id)) { throw InvalidIr(Violation.Ownership, block.span) }
            let present(item) = enumeration(program, id) else { throw InvalidIr(Violation.Enumeration, block.span) }
            if variant >= item.variants.len() || fields.len() != item.variants[variant].types.len() {
                throw InvalidIr(Violation.Operand, block.span)
            }
            if !(try owned_root(function, source, block.span)).is(DataType.Enumeration(id)) {
                throw InvalidIr(Violation.Ownership, block.span)
            }
            if yes.block == no.block { throw InvalidIr(Violation.BranchTarget, block.span) }
            var used = Set<usize>()
            let _ = used.insert(source)
            var copy_fields = List<DataType>()
            for index in 0usize..fields.len() {
                let field = item.variants[variant].types[index]
                if is_owned(program, field) {
                    let present(destination) = fields[index] else { throw InvalidIr(Violation.Ownership, block.span) }
                    let seen = destination
                    if !used.insert(seen) { throw InvalidIr(Violation.Ownership, block.span) }
                    if !(try owned_root(function, destination, block.span)).is(field) {
                        throw InvalidIr(Violation.Ownership, block.span)
                    }
                } else {
                    if fields[index].is_present() { throw InvalidIr(Violation.Ownership, block.span) }
                    copy_fields.push(field)
                }
            }
            try verify_edge_fields(function, values, live, yes, block.span, copy_fields.as_slice())
            try verify_edge(function, values, live, no, block.span)
        },
        Terminator.BranchReadVariant(id, variant, value, yes, no) => {
            let present(item) = enumeration(program, id) else { throw InvalidIr(Violation.Enumeration, block.span) }
            if variant >= item.variants.len() || value >= values.len() || !compatible_operand(DataType.ReadEnumPlace(id), values[value]) {
                throw InvalidIr(Violation.Operand, block.span)
            }
            if yes.block == no.block { throw InvalidIr(Violation.BranchTarget, block.span) }
            var fields = List<DataType>()
            for field in item.variants[variant].types.as_slice() { fields.push(read_variant_field(program, field)) }
            try verify_edge_fields(function, values, live, yes, block.span, fields.as_slice(), true)
            try verify_edge(function, values, live, no, block.span)
        },
        Terminator.BranchOptionalCell(payload, pointer, yes, no) => {
            if pointer >= values.len() || !values[pointer].is(DataType.RawOptionalCell(payload)) {
                throw InvalidIr(Violation.Operand, block.span)
            }
            if yes.block == no.block { throw InvalidIr(Violation.BranchTarget, block.span) }
            try verify_edge_fields(function, values, live, yes, block.span, [DataType.ReadProductPlace(payload)], true)
            try verify_edge(function, values, live, no, block.span)
        },
        Terminator.Jump(edge) => { try verify_edge(function, values, live, edge, block.span) },
        Terminator.Branch(value, yes, no) => {
            if value >= values.len() || !values[value].is(DataType.Scalar(Scalar.Bool)) {
                throw InvalidIr(Violation.BranchCondition, block.span)
            }
            if yes.block == no.block { throw InvalidIr(Violation.BranchTarget, block.span) }
            try verify_edge(function, values, live, yes, block.span)
            try verify_edge(function, values, live, no, block.span)
        }
    }
}

fn initialized(read state: List<u8>, root: usize, span: Span): Unit throws InvalidIr {
    if state[root] != 1u8 { throw InvalidIr(Violation.Ownership, span) }
}

fn verify_vacant_root(read state: List<u8>, root: usize, span: Span): Unit throws InvalidIr {
    if state[root] != 0u8 { throw InvalidIr(Violation.Ownership, span) }
}

copy type OwnedAlias { root: usize; generation: usize; source: usize; field: usize }

fn verify_owned_alias(read aliases: List<OwnedAlias?>, read state: List<u8>,
    read generations: List<usize>, operand: usize, span: Span): Unit throws InvalidIr {
    if let present(loan) = aliases[operand], loan.root < state.len() {
        try initialized(state, loan.root, span)
        if generations[loan.root] != loan.generation { throw InvalidIr(Violation.Ownership, span) }
    }
}

fn require_no_values(read live: Set<usize>, span: Span): Unit throws InvalidIr {
    if !live.is_empty() {
        if std.env.var_os(std.ffi.os_str_from_text("METTLE_AUDIT")).is_present() {
            std.io.eprint(f"[AUDIT:own] live-vals count={live.len()} byte={span.begin}\n")
        }
        throw InvalidIr(Violation.Ownership, span)
    }
}

fn product_holds_region_borrow(read program: Program, id: ProductId): bool {
    let present(item) = nominal_product(program, id) else { return false }
    if item.region_field.is_present() { return true }
    for field in item.fields.as_slice() {
        let is_borrow = match field {
            DataType.ReadByteProduct(_) | DataType.ReadProductPlace(_) | DataType.ReadScalarPlace(_) | DataType.ReadEnumPlace(_) | DataType.ReadArrayPlace(_) | DataType.BorrowedBytes | DataType.BorrowedText | DataType.BorrowedProducts(_) | DataType.NamedText(_) | DataType.TrackedSlice(_, _) | DataType.RegionProduct(_, _) | DataType.Pointer(_) | DataType.ByteSlicePointer(_) | DataType.RawBytePointer(_) | DataType.MutableBytes(_) | DataType.Optional(CopyPayload.ReadProduct(_)) => true,
            _ => false
        }
        if is_borrow { return true }
    }
    false
}

fn is_borrowed_view(ty: DataType): bool {
    match ty {
        DataType.StaticBytes | DataType.StaticText => false,
        DataType.Optional(CopyPayload.ReadProduct(_)) | DataType.Optional(CopyPayload.Text) => true,
        DataType.Optional(_) => false,
        DataType.RawOptionalCell(_) | DataType.ReadOptionalCell(_) | DataType.ByteSlicePointer(_) | DataType.RegionProduct(_, _) | DataType.Pointer(_) | DataType.MutableBytes(_) | DataType.ExclusiveByteDescriptor(_, _) => true,
        _ => ty.is_read_place() || ty.stored_type().is_present() || ty.is_receiver_borrow() || ty.is_byte_view() || ty.is_text() || ty.slice().is_present()
    }
}

fn owned_edge(read function: Function, read edge: Edge, read aliases: List<OwnedAlias?>, read state: List<u8>,
    read generations: List<usize>, mut live_values: Set<usize>, span: Span, prefix: usize = 0usize, read fields: List<(usize, OwnedAlias)> = List<(usize, OwnedAlias)>()): (usize, List<(usize, OwnedAlias)>) throws InvalidIr {
    let parameters = read function.blocks[edge.block].parameters
    var incoming = List<(usize, OwnedAlias)>()
    for (parameter, loan) in fields.as_slice() { incoming.push((parameter, loan)) }
    for index in 0usize..edge.arguments.len() {
        let argument = edge.arguments[index]
        let _ = live_values.remove(argument)
        if let present(loan) = aliases[argument] {
            let pty = parameters[prefix + index]
            if is_borrowed_view(pty) {
                try verify_owned_alias(aliases, state, generations, argument, span)
                incoming.push((prefix + index, OwnedAlias(loan.root, 0usize, loan.source, loan.field)))
            }
        }
    }
    (edge.block, take incoming)
}

fn consume_owned_arguments(mut values: Set<usize>, mut consumed: Set<usize>, read arguments: List<usize>,
    span: Span): Unit throws InvalidIr {
    for index in 0usize..arguments.len() {
        let operand = arguments[index]
        if consumed.contains(operand) { throw InvalidIr(Violation.Ownership, span) }
        if values.remove(operand) { let _ = consumed.insert(operand) }
    }
}

fn verify_owned_flow(read program: Program, read function: Function): Unit throws InvalidIr {
    var entry = List<u8>()
    entry.resize(function.owned.len(), 0u8)
    var owned_parameters = Set<usize>()
    var next_parameter = 0usize
    var seen_local = false
    for root in 0usize..function.owned.len() {
        let descriptor = function.owned[root]
        if let DataType.Outcome(outcome) = descriptor.value_type { try verify_outcome(program, outcome, function.span) }
        if let present(parameter) = descriptor.parameter {
            if seen_local || parameter < next_parameter || parameter >= function.parameters.len() || !owned_parameters.insert(parameter) ||
                !function.parameters[parameter].is(descriptor.value_type) {
                throw InvalidIr(Violation.Ownership, function.span)
            }
            entry[root] = 1u8
            next_parameter = parameter + 1usize
        } else { seen_local = true }
    }
    for parameter in 0usize..function.parameters.len() {
        if is_owned(program, function.parameters[parameter]) && !owned_parameters.contains(parameter) {
            throw InvalidIr(Violation.Ownership, function.span)
        }
    }
    var alias_inputs = Map<usize, List<(usize, OwnedAlias)>>()
    var input = List<List<u8>?>()
    for index in 0usize..function.blocks.len() { input.push(none) }
    input[0usize] = present(take entry)
    var pending = alloc.vec.from_array([0usize])
    var queued = Set<usize>()
    let _ = queued.insert(0usize)
    while let present(index) = pending.pop() {
        let _ = queued.remove(index)
        let block = read function.blocks[index]
        var state = input[index].as_view().or_panic().as_slice().to_vec()
        var values = Set<usize>()
        var consumed = Set<usize>()
        var generations = List<usize>()
        generations.resize(function.owned.len(), 0usize)
        var aliases = List<OwnedAlias?>()
        for _ in 0usize..block.parameters.len() { aliases.push(none) }
        if let present(incoming) = alias_inputs.get(index) {
            for (parameter, loan) in incoming.as_slice() { aliases[parameter] = present(loan) }
        }
        for instruction in block.instructions.as_slice() {
            let span = instruction.span
            let slot = aliases.len()
            var origin: OwnedAlias? = none
            var owned = false
            match read instruction.operation {
                Operation.InitOwned(root, value) => {
                    try verify_vacant_root(state, root, span)
                    if consumed.contains(value) { throw InvalidIr(Violation.Ownership, span) }
                    if values.remove(value) { let _ = consumed.insert(value) }
                    state[root] = 1u8
                },
                Operation.MoveOwned(root) => {
                    try initialized(state, root, span)
                    state[root] = 0u8
                    generations[root] = slot
                    owned = is_owned(program, function.owned[root].value_type)
                },
                Operation.BorrowOwned(root, _) => {
                    try initialized(state, root, span)
                    origin = present(OwnedAlias(root, generations[root], function.blocks.len(), 0usize))
                },
                Operation.DropOwned(root) => {
                    if state[root] != 0u8 { try require_no_values(values, span) }
                    state[root] = 0u8
                    generations[root] = slot
                },
                Operation.SplitOwned(_, source, fields) => {
                    try require_no_values(values, span)
                    try initialized(state, source, span)
                    state[source] = 0u8
                    generations[source] = slot
                    for destination in fields.as_slice() {
                        if let present(root) = destination {
                            try verify_vacant_root(state, root, span)
                            state[root] = 1u8
                        }
                    }
                },
                Operation.BlackBox(ty, operand) => {
                    if consumed.contains(operand) { throw InvalidIr(Violation.Ownership, span) }
                    try verify_owned_alias(aliases, state, generations, operand, span)
                    origin = aliases[operand]
                    owned = values.remove(operand)
                    if owned != is_owned(program, ty) { throw InvalidIr(Violation.Ownership, span) }
                    if owned { let _ = consumed.insert(operand) }
                },
                Operation.ReplaceOptionalCell(_, _, root) => {
                    try require_no_values(values, span)
                    try initialized(state, root, span)
                    state[root] = 0u8
                    generations[root] = slot
                },
                Operation.Construct(id, arguments) => {
                    try consume_owned_arguments(mut values, mut consumed, arguments, span)
                    owned = is_owned(program, DataType.Product(id))
                },
                Operation.ConstructVariant(id, _, arguments) => {
                    try consume_owned_arguments(mut values, mut consumed, arguments, span)
                    owned = is_owned(program, DataType.Enumeration(id))
                },
                Operation.ConstructOutcome(outcome, _, operand) => {
                    if consumed.contains(operand) { throw InvalidIr(Violation.Ownership, span) }
                    if values.remove(operand) { let _ = consumed.insert(operand) }
                    owned = is_owned(program, DataType.Outcome(outcome))
                },
                Operation.ConstructOptional(payload, operand) => {
                    if let present(slot) = operand {
                        if consumed.contains(slot) { throw InvalidIr(Violation.Ownership, span) }
                        if values.remove(slot) { let _ = consumed.insert(slot) }
                    }
                    owned = is_owned(program, DataType.Optional(payload))
                },
                Operation.Call(id, arguments) | Operation.CallVariadic(id, arguments, _) | Operation.RawWitnessCall(id, _, arguments) | Operation.CaptureCall(id, arguments) => {
                    for index in 0usize..arguments.len() {
                        let operand = arguments[index]
                        if consumed.contains(operand) { throw InvalidIr(Violation.Ownership, span) }
                        if values.remove(operand) { let _ = consumed.insert(operand) }
                        try verify_owned_alias(aliases, state, generations, arguments[index], span)
                    }
                    let callee = lookup(program, id).or_panic()
                    owned = is_owned(program, callee.result)
                    if let present(error) = callee.error { owned = owned || is_owned(program, error) }
                    if is_borrowed_view(callee.result) && (callee.result_source.is_present() || callee.result.is_receiver_borrow() || callee.result.is(DataType.BorrowedBytes)) {
                        let result_source = callee.result_source
                        let source = result_source.or(0usize)
                        if source < arguments.len() { origin = aliases[arguments[source]] }
                    }
                },
                Operation.CallWithArrays(_, arguments, _) => {
                    for operand in arguments.as_slice() {
                        if aliases[operand].is_present() { throw InvalidIr(Violation.Ownership, span) }
                    }
                    try require_no_values(values, span)
                },
                Operation.IndirectCall(_, _, arguments, _) => {
                    for index in 0usize..arguments.len() {
                        let operand = arguments[index]
                        try verify_owned_alias(aliases, state, generations, operand, span)
                    }
                    try require_no_values(values, span)
                },
                Operation.StoreOptionalField(_, _, place, operand) => {
                    try verify_owned_alias(aliases, state, generations, place, span)
                    if let present(value) = operand {
                        if consumed.contains(value) { throw InvalidIr(Violation.Ownership, span) }
                        if values.remove(value) { let _ = consumed.insert(value) }
                    }
                },
                Operation.DropOptionalField(_, _, place) => {
                    try verify_owned_alias(aliases, state, generations, place, span)
                },
                Operation.BorrowOptionalField(_, _, base) | Operation.ProjectStorage(_, _, base) | Operation.ByteArrayView(_, _, base, _, _) | Operation.ByteSliceReborrow(_, base, _, _) | Operation.SliceRange(base, _, _, _, _) | Operation.SliceIndex(base, _, _, _, true) | Operation.TextBytes(base) | Operation.ProjectByteTail(_, base) | Operation.ByteReborrow(_, base) | Operation.ByteTransmute(_, base) | Operation.ByteFromRef(base) | Operation.RawToByteSlice(base) => {
                    try verify_owned_alias(aliases, state, generations, base, span)
                    origin = aliases[base]
                },
                Operation.LoadStorage(base) | Operation.StoreStorage(base, _) | Operation.LoadField(_, _, base) => {
                    try verify_owned_alias(aliases, state, generations, base, span)
                },
                Operation.ByteSliceToRaw(_, base) => {
                    try verify_owned_alias(aliases, state, generations, base, span)
                },
                Operation.InitializeResultField(_, _, operand) => {
                    if consumed.contains(operand) { throw InvalidIr(Violation.Ownership, span) }
                    if values.remove(operand) { let _ = consumed.insert(operand) }
                    try require_no_values(values, span)
                },
                Operation.Ext(ext) => {
                    let ek = ext.kind
                    let ea = ext.a
                    let ea_ins = ea
                    let ea_check = ea
                    let ea_alias = ea
                    let eb = ext.b
                    let eb_ins = eb
                    let edt = ext.decode_type()
                    if (ek == 6u8 || ek == 17u8) && values.remove(eb) { let _ = consumed.insert(eb_ins) }
                    if ek == 24u8 && values.remove(ea) { let _ = consumed.insert(ea_ins) }
                    if ek == 3u8 || ek == 20u8 || ek == 21u8 || ek == 25u8 {
                        try verify_owned_alias(aliases, state, generations, ea_check, span)
                        origin = aliases[ea_alias]
                    } else if ek == 4u8 || ek == 5u8 || ek == 6u8 || ek == 17u8 {
                        try verify_owned_alias(aliases, state, generations, ea_check, span)
                    }
                    if ek == 19u8 { try require_no_values(values, span) }
                    if ek == 5u8 {
                        owned = is_owned(program, edt)
                    }
                },
                Operation.LocalStorage(_, initial) => {
                    if consumed.contains(initial) { throw InvalidIr(Violation.Ownership, span) }
                    try verify_owned_alias(aliases, state, generations, initial, span)
                },
                Operation.Parameter(_) | Operation.Integer(_, _) | Operation.Float(_, _) | Operation.Boolean(_) | Operation.Unit | Operation.NullPointer(_) | Operation.EnumVariant(_, _) | Operation.EnumTest(_, _, _) | Operation.Arithmetic(_, _, _, _) | Operation.WrappingSub(_, _, _) | Operation.WrappingAdd(_, _, _) | Operation.WrappingMul(_, _, _) | Operation.RotateRight(_, _, _) | Operation.TrailingZeros(_, _) | Operation.Bitwise(_, _, _, _) | Operation.Shift(_, _, _, _, _) | Operation.Compare(_, _, _, _) | Operation.Cast(_, _, _) | Operation.Negate(_, _) | Operation.PointerAdd(_, _, _) | Operation.PointerCast(_, _) | Operation.PointerEqual(_, _, _) | Operation.PointerReadUnaligned(_, _) | Operation.StaticView(_, _) | Operation.SliceLength(_) | Operation.SliceIndex(_, _, _, _, false) | Operation.SliceLiteral(_, _) | Operation.Project(_, _, _) | Operation.FunctionAddress(_, _) | Operation.StaticAddress(_) | Operation.StaticArrayView(_) | Operation.StaticArrayIndex(_, _, _) | Operation.TypeIdentity(_) | Operation.AtomicOrder(_) | Operation.ConstructArray(_, _) | Operation.RepeatArray(_, _) | Operation.IntegerBigEndianBytes(_, _) | Operation.StackSlice(_, _, _) | Operation.CallerLocation(_) | Operation.ByteParts(_, _) | Operation.ProjectOptionalCell(_) | Operation.ReadResultField(_, _) | Operation.FinishResult | Operation.AtomicLoad(_, _) | Operation.AtomicCompareExchange(_, _, _, _, _) => {},
                _ => try require_no_values(values, span)
            }
            if owned { let _ = values.insert(slot) }
            aliases.push(origin)
        }
        var successors = List<(usize, List<(usize, OwnedAlias)>)>()
        var root_targets: (usize, usize?, usize?)? = none
        var owned_variant_targets: (usize, usize, List<usize?>)? = none
        let span = block.span
        let exiting = match read block.terminator {
            Terminator.Return(value) => {
                let local_escape = if is_borrowed_view(function.result), let present(loan) = aliases[value] {
                    if loan.root < state.len() && function.owned[loan.root].parameter.is_none() {
                        let root_ty = function.owned[loan.root].value_type
                        let holds_region = match root_ty {
                            DataType.RegionProduct(_, _) => true,
                            DataType.Product(id) => product_holds_region_borrow(program, id),
                            _ => root_ty.is_byte_view() || root_ty.is_text() || root_ty.slice().is_present() || root_ty.is_receiver_borrow()
                        }
                        !holds_region
                    } else { false }
                } else { false }
                if consumed.contains(value) || local_escape {
                    if std.env.var_os(std.ffi.os_str_from_text("METTLE_AUDIT")).is_present() {
                        std.io.eprint(f"[AUDIT:own] ret-bad val={value} cons={consumed.contains(value)} alias={aliases[value].is_present()} blk={index}\n")
                    }
                    throw InvalidIr(Violation.Ownership, span)
                }
                let _ = values.remove(value)
                true
            },
            Terminator.Raise(value) => {
                let err_borrowed = if let present(err_ty) = function.error { is_borrowed_view(err_ty) } else { false }
                let local_escape = if err_borrowed, let present(loan) = aliases[value] {
                    if loan.root < state.len() && function.owned[loan.root].parameter.is_none() {
                        let root_ty = function.owned[loan.root].value_type
                        let holds_region = match root_ty {
                            DataType.RegionProduct(_, _) => true,
                            DataType.Product(id) => product_holds_region_borrow(program, id),
                            _ => root_ty.is_byte_view() || root_ty.is_text() || root_ty.slice().is_present() || root_ty.is_receiver_borrow()
                        }
                        !holds_region
                    } else { false }
                } else { false }
                if consumed.contains(value) || local_escape {
                    if std.env.var_os(std.ffi.os_str_from_text("METTLE_AUDIT")).is_present() {
                        std.io.eprint(f"[AUDIT:own] ret-bad val={value} cons={consumed.contains(value)} alias={aliases[value].is_present()} blk={index}\n")
                    }
                    throw InvalidIr(Violation.Ownership, span)
                }
                let _ = values.remove(value)
                true
            },
            Terminator.Abort => false,
            Terminator.CallNever(_, arguments, _, _) => {
                for index in 0usize..arguments.len() {
                    let operand = arguments[index]
                    if consumed.contains(operand) { throw InvalidIr(Violation.Ownership, span) }
                    if values.remove(operand) { let _ = consumed.insert(operand) }
                    try verify_owned_alias(aliases, state, generations, arguments[index], span)
                }
                false
            },
            Terminator.Invoke(target, arguments, yes, no, _) => {
                for index in 0usize..arguments.len() {
                    let operand = arguments[index]
                    if consumed.contains(operand) { throw InvalidIr(Violation.Ownership, span) }
                    if values.remove(operand) { let _ = consumed.insert(operand) }
                    try verify_owned_alias(aliases, state, generations, arguments[index], span)
                }
                if let InvokeTarget.DirectOwned(_, success_root, failure_root) = target {
                    if let present(root) = success_root { try verify_vacant_root(state, root, span) }
                    if let present(root) = failure_root { try verify_vacant_root(state, root, span) }
                    root_targets = present((no.block, failure_root, success_root))
                }
                if let present(edge) = yes.as_view() {
                    successors.push(try owned_edge(function, edge, aliases, state, generations, mut values, span))
                }
                successors.push(try owned_edge(function, no, aliases, state, generations, mut values, span))
                false
            },
            Terminator.Jump(edge) => {
                successors.push(try owned_edge(function, edge, aliases, state, generations, mut values, span))
                false
            },
            Terminator.BranchReadVariant(id, variant, value, yes, no) => {
                try verify_owned_alias(aliases, state, generations, value, span)
                let source = aliases[value]
                let root = source.or(OwnedAlias(state.len(), 0usize, function.blocks.len(), 0usize)).root
                let definition = read enumeration(program, id).or_panic().variants[variant]
                var fields = List<(usize, OwnedAlias)>()
                for field in 0usize..definition.types.len() {
                    if is_owned(program, definition.types[field]) {
                        fields.push((field, OwnedAlias(root, 0usize, index, field)))
                    }
                }
                successors.push(try owned_edge(function, yes, aliases, state, generations, mut values, span, definition.types.len(), fields))
                successors.push(try owned_edge(function, no, aliases, state, generations, mut values, span))
                false
            },
            Terminator.BranchOptionalCell(_, _, yes, no) => {
                successors.push(try owned_edge(function, yes, aliases, state, generations, mut values, span, 1usize))
                successors.push(try owned_edge(function, no, aliases, state, generations, mut values, span))
                false
            },
            Terminator.Branch(_, yes, no) | Terminator.SwitchOutcome(_, _, yes, no) | Terminator.SwitchOptional(_, _, yes, no) | Terminator.BranchVariant(_, _, _, yes, no) => {
                successors.push(try owned_edge(function, yes, aliases, state, generations, mut values, span))
                successors.push(try owned_edge(function, no, aliases, state, generations, mut values, span))
                false
            }
            Terminator.SwitchOwnedOutcome(_, source, success_root, failure_root, yes, no) => {
                try initialized(state, source, span)
                state[source] = 0u8
                generations[source] = aliases.len()
                if let present(root) = success_root { try verify_vacant_root(state, root, span) }
                if let present(root) = failure_root { try verify_vacant_root(state, root, span) }
                root_targets = present((yes.block, success_root, failure_root))
                successors.push(try owned_edge(function, yes, aliases, state, generations, mut values, span))
                successors.push(try owned_edge(function, no, aliases, state, generations, mut values, span))
                false
            }
            Terminator.SwitchOwnedOptional(_, source, destination, yes, no) => {
                try initialized(state, source, span)
                state[source] = 0u8
                generations[source] = aliases.len()
                try verify_vacant_root(state, destination, span)
                root_targets = present((yes.block, present(destination), none))
                successors.push(try owned_edge(function, yes, aliases, state, generations, mut values, span))
                successors.push(try owned_edge(function, no, aliases, state, generations, mut values, span))
                false
            },
            Terminator.BranchOwnedVariant(_, _, source, fields, yes, no) => {
                try initialized(state, source, span)
                for destination in fields.as_slice() {
                    if let present(root) = destination { try verify_vacant_root(state, root, span) }
                }
                var yes_state = state.as_slice().to_vec()
                yes_state[source] = 0u8
                var yes_gens = generations.as_slice().to_vec()
                yes_gens[source] = aliases.len()
                successors.push(try owned_edge(function, yes, aliases, yes_state, yes_gens, mut values, span))
                successors.push(try owned_edge(function, no, aliases, state, generations, mut values, span))
                owned_variant_targets = present((yes.block, source, fields.as_slice().to_vec()))
                false
            }
        }
        try require_no_values(values, span)
        if exiting {
            for ridx in 0usize..state.len() {
                if state[ridx] != 0u8 && is_owned(program, function.owned[ridx].value_type) {
                    if std.env.var_os(std.ffi.os_str_from_text("METTLE_AUDIT")).is_present() {
                        std.io.eprint(f"[AUDIT:own] leaked-root r={ridx} len={state.len()} blk={index}\n")
                    }
                    throw InvalidIr(Violation.Ownership, span)
                }
            }
        }
        loop {
            let popped = successors.pop()
            let present((successor, incoming)) = take popped else { break }
            let initialized_root = if let present((first, first_root, other_root)) = root_targets {
                if successor == first { first_root } else { other_root }
            } else { none }
            if input[successor].is_none() {
                if !incoming.is_empty() {
                    let target = successor
                    let _ = alias_inputs.insert(target, take incoming)
                }
            } else if let present(previous) = alias_inputs.get(successor) {
                var merged = List<(usize, OwnedAlias)>()
                for prev_idx in 0usize..previous.len() {
                    let (parameter, loan) = previous[prev_idx]
                    for inc_idx in 0usize..incoming.len() {
                        let (target, actual) = incoming[inc_idx]
                        if parameter == target && loan.root == actual.root {
                            merged.push((parameter, loan))
                            break
                        }
                    }
                }
                if merged.len() != previous.len() {
                    let target = successor
                    let _ = alias_inputs.insert(target, take merged)
                }
            }
            let changed = if input[successor].is_none() {
                var incoming_state = state.as_slice().to_vec()
                if let present(root) = initialized_root { incoming_state[root] = 1u8 }
                if let present(target) = owned_variant_targets.as_view(), successor == target.0 {
                    incoming_state[target.1] = 0u8
                    for destination in target.2.as_slice() {
                        if let present(root) = destination { incoming_state[root] = 1u8 }
                    }
                }
                input[successor] = present(take incoming_state)
                true
            } else {
                let previous = input[successor].as_mut().or_panic()
                var changed = false
                for root in 0usize..state.len() {
                    var incoming_state = if initialized_root == present(root) { 1u8 } else { state[root] }
                    if let present(target) = owned_variant_targets.as_view(), successor == target.0 {
                        if root == target.1 { incoming_state = 0u8 }
                        else {
                            for destination in target.2.as_slice() {
                                if destination == present(root) { incoming_state = 1u8; break }
                            }
                        }
                    }
                    if previous[root] != 2u8 && previous[root] != incoming_state {
                        previous[root] = 2u8
                        changed = true
                    }
                }
                changed
            }
            let scheduled = successor
            if changed && queued.insert(successor) { pending.push(scheduled) }
        }
    }
}

fn result_field(read program: Program, read function: Function, id: ProductId, field: usize, span: Span): DataType throws InvalidIr {
    let present(result) = function.constructed_result() else { throw InvalidIr(Violation.Return, span) }
    if !result.is(id) { throw InvalidIr(Violation.Product, span) }
    let fields = read product(program, result).or_panic().fields
    if field >= fields.len() { throw InvalidIr(Violation.Operand, span) }
    fields[field]
}

fn successors(read terminator: Terminator): (usize?, usize?) {
    match terminator {
        Terminator.Jump(edge) => (present(edge.block), none),
        Terminator.Branch(_, yes, no) | Terminator.SwitchOutcome(_, _, yes, no) | Terminator.SwitchOptional(_, _, yes, no) =>
            (present(yes.block), present(no.block)),
        Terminator.SwitchOwnedOutcome(_, _, _, _, yes, no) | Terminator.SwitchOwnedOptional(_, _, _, yes, no) =>
            (present(yes.block), present(no.block)),
        Terminator.BranchVariant(_, _, _, yes, no) | Terminator.BranchOwnedVariant(_, _, _, _, yes, no) | Terminator.BranchReadVariant(_, _, _, yes, no) | Terminator.BranchOptionalCell(_, _, yes, no) =>
            (present(yes.block), present(no.block)),
        Terminator.Invoke(_, _, normal, error, _) => (
            if let present(edge) = normal { present(edge.block) } else { none }, present(error.block)),
        Terminator.Return(_) | Terminator.Raise(_) | Terminator.Abort | Terminator.CallNever(_, _, _, _) => (none, none)
    }
}

pub fn verify_result_initialization(read function: Function, fields: usize): Unit throws InvalidIr {
    var predecessors = with_capacity<List<usize>>(function.blocks.len())
    for _ in function.blocks.as_slice() { predecessors.push(List<usize>()) }
    var written = Set<(usize, usize)>()
    var reads = List<(usize, usize, Span)>()
    for index in 0usize..function.blocks.len() {
        let block = read function.blocks[index]
        let (first, second) = successors(block.terminator)
        for successor in [first, second] {
            if let present(next) = successor {
                if next >= function.blocks.len() { throw InvalidIr(Violation.BranchTarget, block.span) }
                let predecessor = index
                predecessors[next].push(predecessor)
            }
        }
        for instruction in block.instructions.as_slice() {
            let origin = index
            match read instruction.operation {
                Operation.InitializeResultField(_, field, _) => { let _ = written.insert((origin, field)) },
                Operation.ReadResultField(_, field) => {
                    if !written.contains((origin, field)) { reads.push((origin, field, instruction.span)) }
                },
                Operation.FinishResult => {
                    for field in 0usize..fields {
                        if !written.contains((origin, field)) {
                            let use_block = origin
                            reads.push((use_block, field, instruction.span))
                        }
                    }
                },
                _ => {}
            }
        }
    }
    var proven = Set<(usize, usize)>()
    var pending = List<usize>()
    for (index, field, span) in reads.as_slice() {
        if !proven.insert((index, field)) { continue }
        pending.push(index)
        while let present(block) = pending.pop() {
            if block == 0usize { throw InvalidIr(Violation.UninitializedResult, span) }
            for previous in predecessors[block].as_slice() {
                if !written.contains((previous, field)) && proven.insert((previous, field)) {
                    pending.push(previous)
                }
            }
        }
    }
}

fn verify_cell_return_source(read program: Program, read function: Function, source: usize): Unit throws InvalidIr {
    var predecessors = with_capacity<List<usize>>(function.blocks.len())
    var pending = List<(usize, usize)>()
    var seen = Set<(usize, usize)>()
    for _ in function.blocks.as_slice() { predecessors.push(List<usize>()) }
    for index in 0usize..function.blocks.len() {
        let block = read function.blocks[index]
        match read block.terminator {
            Terminator.Return(value) => pending.push((index, value)),
            _ => {}
        }
        let (first, second) = successors(block.terminator)
        for successor in [first, second] {
            if let present(next) = successor {
                let previous = index
                predecessors[next].push(previous)
            }
        }
    }
    while let present((index, value)) = pending.pop() {
        if !seen.insert((index, value)) { continue }
        let block = read function.blocks[index]
        let parameters = block.parameters.len()
        if value >= parameters {
            match read block.instructions[value - parameters].operation {
                Operation.Parameter(actual) if actual == source => {},
                Operation.BlackBox(_, operand) => pending.push((index, operand)),
                Operation.Call(target, arguments) => {
                    let present(callee) = lookup(program, target) else { throw InvalidIr(Violation.Return, block.span) }
                    let present(argument) = cell_result_source(callee) else { throw InvalidIr(Violation.Return, block.span) }
                    pending.push((index, arguments[argument]))
                },
                _ => { throw InvalidIr(Violation.Return, block.span) }
            }
            continue
        }
        for previous in predecessors[index].as_slice() {
            let predecessor = read function.blocks[previous]
            let argument = match read predecessor.terminator {
                Terminator.Jump(edge) =>
                    if value < edge.arguments.len() { present(edge.arguments[value]) } else { none },
                Terminator.Branch(_, yes, no) | Terminator.SwitchOutcome(_, _, yes, no) | Terminator.SwitchOptional(_, _, yes, no) | Terminator.SwitchOwnedOutcome(_, _, _, _, yes, no) | Terminator.SwitchOwnedOptional(_, _, _, yes, no) | Terminator.BranchVariant(_, _, _, yes, no) | Terminator.BranchOwnedVariant(_, _, _, _, yes, no) => {
                    let edge = if yes.block == index { read yes } else { read no }
                    if value < edge.arguments.len() { present(edge.arguments[value]) } else { none }
                },
                Terminator.Invoke(_, _, yes, no, _) => {
                    let edge = if no.block == index { read no } else { yes.as_view().or_panic() }
                    if value < edge.arguments.len() { present(edge.arguments[value]) } else { none }
                },
                Terminator.BranchReadVariant(_, _, _, yes, no) => {
                    let edge = if yes.block == index { read yes } else { read no }
                    let prefix = parameters - edge.arguments.len()
                    if value >= prefix { present(edge.arguments[value - prefix]) } else { none }
                },
                Terminator.BranchOptionalCell(_, pointer, yes, no) => {
                    if no.block == index { present(no.arguments[value]) }
                    else if value != 0usize { present(yes.arguments[value - 1usize]) }
                    else {
                        let prefix = predecessor.parameters.len()
                        if pointer < prefix { throw InvalidIr(Violation.Return, block.span) }
                        let cell = match read predecessor.instructions[pointer - prefix].operation {
                            Operation.ProjectOptionalCell(cell) => cell,
                            _ => { throw InvalidIr(Violation.Return, block.span) }
                        }
                        pending.push((previous, cell))
                        continue
                    }
                },
                _ => none
            }
            let present(slot) = argument else { throw InvalidIr(Violation.Return, block.span) }
            pending.push((previous, slot))
        }
    }
}

fn verify_function(read program: Program, read layouts: List<List<LayoutFacts?>>, id: FunctionId,
    read function: Function, ownership: bool): Unit throws InvalidIr {
    if function.blocks.is_empty() || !function.blocks[0usize].parameters.is_empty() {
        throw InvalidIr(Violation.Entry, function.span)
    }
    if let DataType.Array(_) | DataType.ReadAtomicPointer(_) | DataType.ReadOptionalCell(_) | DataType.RawOptionalCell(_) = function.result {
        throw InvalidIr(Violation.Return, function.span)
    }
    try verify_value_storage(program, layouts, function.result, function.span)
    for root in function.owned.as_slice() {
        try verify_value_storage(program, layouts, root.value_type, function.span)
    }
    if let DataType.Pointer(pointer) = function.result { try verify_thin_pointer(program, pointer, function.span) }
    if let DataType.Callable(id) = function.result { try verify_callable(program, id, function.span) }
    var region_parameter: usize? = none
    for index in 0usize..function.parameters.len() {
        let parameter = function.parameters[index]
        try verify_value_storage(program, layouts, parameter, function.span)
        if let DataType.Callable(id) = parameter { try verify_callable(program, id, function.span) }
        if parameter.is_scalar(Scalar.Never) { throw InvalidIr(Violation.Parameter, function.span) }
        match parameter {
            DataType.Pointer(pointer) => try verify_thin_pointer(program, pointer, function.span),
            DataType.ReadAtomicPointer(scalar) => {
                if !scalar.has_scalar_storage() || function.c_symbol.is_present() {
                    throw InvalidIr(Violation.Parameter, function.span)
                }
            },
            DataType.ReadOptionalCell(_) => {
                if function.c_symbol.is_present() { throw InvalidIr(Violation.Parameter, function.span) }
            },
            DataType.RawBytePointer(_) | DataType.RawOptionalCell(_) | DataType.Array(_) => {
                throw InvalidIr(Violation.Parameter, function.span)
            },
            DataType.ReadEnumPlace(id) => {
                if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, function.span) }
            },
            DataType.ArrayPlace(array) | DataType.ReadArrayPlace(array) => {
                if array.hosted_layout().is_none() { throw InvalidIr(Violation.Parameter, function.span) }
            },
            DataType.Product(id) | DataType.ProductPlace(id) | DataType.ReadProductPlace(id) | DataType.BorrowedProducts(id) => {
                if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
            },
            DataType.ReadByteProduct(id) => {
                if !has_byte_tail(program, id) { throw InvalidIr(Violation.Product, function.span) }
            },
            DataType.TrackedSlice(element, backing) => {
                match backing {
                    SliceBacking.Parameter(_) | SliceBacking.Anonymous | SliceBacking.Static => {},
                    _ => { throw InvalidIr(Violation.Parameter, function.span) }
                }
                match element {
                    SliceElement.Product(id) => {
                        if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
                    },
                    SliceElement.Enumeration(id) => {
                        if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, function.span) }
                    },
                    SliceElement.Optional(payload) => try verify_payload(program, payload, function.span, true),
                    _ => {}
                }
            },
            DataType.MutableBytes(backing) => {
                if !backing.is(SliceBacking.Anonymous) || function.c_symbol.is_present() {
                    throw InvalidIr(Violation.Parameter, function.span)
                }
            },
            DataType.ExclusiveByteDescriptor(id, backing) => {
                let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, function.span) }
                if !exclusive_byte_descriptor(item) || !backing.is(SliceBacking.Anonymous) || function.c_symbol.is_present() {
                    throw InvalidIr(Violation.Parameter, function.span)
                }
            },
            DataType.RegionProduct(id, backing) => {
                if region_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
                if !backing.is(SliceBacking.Static) && parameter.region_parameter().is_none() {
                    throw InvalidIr(Violation.Parameter, function.span)
                }
            },
            DataType.ScalarPlace(scalar) | DataType.ReadScalarPlace(scalar) => {
                if !scalar.has_scalar_storage() { throw InvalidIr(Violation.Parameter, function.span) }
            },
            DataType.Outcome(outcome) => try verify_outcome(program, outcome, function.span),
            DataType.Optional(payload) => try verify_payload(program, payload, function.span, true),
            _ => {}
        }
        if let DataType.Enumeration(id) = parameter, enumeration(program, id).is_none() {
            throw InvalidIr(Violation.Enumeration, function.span)
        }
        if let present(source) = parameter.region_parameter() {
            if source >= function.parameters.len() { throw InvalidIr(Violation.Parameter, function.span) }
            if region_parameter.is_none() { region_parameter = present(source) }
        }
    }
    if let DataType.Product(id) = function.result, product(program, id).is_none() {
        throw InvalidIr(Violation.Product, function.span)
    }
    if let DataType.RegionProduct(id, backing) = function.result {
        if region_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
        match backing {
            SliceBacking.Static => {},
            SliceBacking.Anonymous | SliceBacking.Temporary(_) => { throw InvalidIr(Violation.Return, function.span) },
            SliceBacking.Parameter(source) => {
                if region_parameter != present(source) { throw InvalidIr(Violation.Return, function.span) }
            }
        }
    }
    if let DataType.ExclusiveByteDescriptor(_, _) = function.result {
        throw InvalidIr(Violation.Return, function.span)
    }
    if let DataType.MutableBytes(_) = function.result {
        if function.parameters.is_empty() { throw InvalidIr(Violation.Return, function.span) }
    }
    if let DataType.NamedText(_) | DataType.TrackedSlice(_, _) = function.result {
        let has_recv = !function.parameters.is_empty()
        if let present(source) = function.result.region_parameter() {
            if region_parameter != present(source) && !(source == 0usize && has_recv) && source >= function.parameters.len() {
                throw InvalidIr(Violation.Return, function.span)
            }
        } else if !has_recv {
            throw InvalidIr(Violation.Return, function.span)
        }
        if let DataType.TrackedSlice(element, _) = function.result {
            match element {
                SliceElement.Product(id) => {
                    if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
                },
                SliceElement.Enumeration(id) => {
                    if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, function.span) }
                },
                SliceElement.Optional(payload) => try verify_payload(program, payload, function.span, true),
                _ => {}
            }
        }
    }
    if let DataType.Enumeration(id) = function.result, enumeration(program, id).is_none() {
        throw InvalidIr(Violation.Enumeration, function.span)
    }
    if let DataType.Outcome(outcome) = function.result { try verify_outcome(program, outcome, function.span) }
    if let DataType.Optional(payload) = function.result { try verify_payload(program, payload, function.span, true) }
    if let DataType.ProductPlace(id) = function.result {
        let present(item) = nominal_product(program, id) else { throw InvalidIr(Violation.Product, function.span) }
        if function.c_symbol.is_present() || function.error.is_present() {
            throw InvalidIr(Violation.Return, function.span)
        }
        if function.constructed_result().is_present() {
            if item.byte_tail || layouts[id.module_index][id.index].is_none() || item.region_field.is_present() {
                throw InvalidIr(Violation.Return, function.span)
            }
            for field in item.fields.as_slice() {
                if let DataType.Scalar(scalar) = field, !scalar.has_scalar_storage() {
                    throw InvalidIr(Violation.Product, function.span)
                }
            }
        } else {
            let present(source) = function.result_source else { throw InvalidIr(Violation.Return, function.span) }
            if source >= function.parameters.len() { throw InvalidIr(Violation.Return, function.span) }
        }
    } else if let present(source) = function.result_source {
        if source >= function.parameters.len() { throw InvalidIr(Violation.Return, function.span) }
        if cell_result_source(function).is_none() {
            match function.result {
                DataType.ReadByteProduct(id) => {
                    if !has_byte_tail(program, id) { throw InvalidIr(Violation.Return, function.span) }
                },
                DataType.ReadProductPlace(id) => {
                    if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
                },
                DataType.BorrowedBytes | DataType.BorrowedText | DataType.NamedText(_) | DataType.TrackedSlice(_, _) | DataType.BorrowedProducts(_) | DataType.MutableBytes(_) | DataType.ByteSlicePointer(_) | DataType.Optional(_) | DataType.RegionProduct(_, _) => {},
                _ => { throw InvalidIr(Violation.Return, function.span) }
            }
        }
    } else if let DataType.ReadProductPlace(id) = function.result {
        if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
    } else if let DataType.ReadByteProduct(id) = function.result {
        if !has_byte_tail(program, id) || function.parameters.is_empty() {
            throw InvalidIr(Violation.Return, function.span)
        }
    } else if function.result.is(DataType.BorrowedBytes) || function.result.is(DataType.BorrowedText) {
        if function.parameters.is_empty() { throw InvalidIr(Violation.Return, function.span) }
    } else if let DataType.RawBytePointer(_) = function.result {
        throw InvalidIr(Violation.Return, function.span)
    } else if function.result.stored_type().is_present() ||
        (function.result.is_byte_view() && !function.result.is(DataType.StaticBytes) && function.result.region_parameter().is_none()) {
        throw InvalidIr(Violation.Return, function.span)
    }
    if let DataType.BorrowedProducts(id) = function.result {
        if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, function.span) }
        if function.parameters.is_empty() { throw InvalidIr(Violation.Return, function.span) }
    }
    if let present(error) = function.error {
        try verify_value_storage(program, layouts, error, function.span)
        let ok_result = function.result.is_effect_success() || function.result.is_byte_view() || function.result.slice().is_present() || function.result.is_text() || function.result.stored_type().is_present() || function.result.is_receiver_borrow() ||
            (if let DataType.RegionProduct(_, _) | DataType.MutableBytes(_) | DataType.ByteSlicePointer(_) | DataType.Callable(_) = function.result { true } else { false })
        if !error.is_effect_payload() || !ok_result {
            throw InvalidIr(Violation.Effect, function.span)
        }
        if let DataType.Product(id) = error, product(program, id).is_none() {
            throw InvalidIr(Violation.Product, function.span)
        }
        if let DataType.Enumeration(id) = error, enumeration(program, id).is_none() {
            throw InvalidIr(Violation.Enumeration, function.span)
        }
        if let DataType.Optional(payload) = error { try verify_payload(program, payload, function.span, true) }
    }
    var pending = List<usize>()
    var array_sites = Set<u32>()
    var visited = List<bool>()
    var enum_places = false
    visited.resize(function.blocks.len(), false)
    pending.push(0usize)
    var count = 0usize
    while let present(index) = pending.pop() {
        if visited[index] { continue }
        visited[index] = true
        count += 1usize
        let block = read function.blocks[index]
        try verify_block(program, layouts, id, function, block, mut array_sites)
        for parameter in block.parameters.as_slice() {
            if let DataType.ReadEnumPlace(_) = parameter { enum_places = true; break }
        }
        let (first, second) = successors(block.terminator)
        if let present(next) = second { pending.push(next) }
        if let present(next) = first { pending.push(next) }
    }
    let _ = count
    if let present(source) = cell_result_source(function) { try verify_cell_return_source(program, function, source) }
    if let present(result) = function.constructed_result() {
        try verify_result_initialization(function, product(program, result).or_panic().fields.len())
    }
    if ownership || enum_places || !function.owned.is_empty() { try verify_owned_flow(program, function) }
}

fn verify_thin_pointer(read program: Program, pointer: mettle_types.ThinPointer, span: Span): Unit throws InvalidIr {
    match pointer.pointee {
        mettle_types.Pointee.Scalar(_) => {},
        mettle_types.Pointee.Product(id) => {
            if nominal_product(program, id).is_none() { throw InvalidIr(Violation.Product, span) }
        },
        mettle_types.Pointee.Enumeration(id) => {
            if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, span) }
        }
    }
}

fn verify_product_fields(read program: Program): Unit throws InvalidIr {
    for module_index in 0usize..program.modules.len() {
        for index in 0usize..program.modules[module_index].products.len() {
            let root = ProductId(module_index, index)
            let present(root_item) = nominal_product(program, root) else { continue }
            if exclusive_byte_descriptor(root_item) { continue }
            if (root_item.byte_tail || root_item.region_field.is_present()) && (!root_item.copyable || root_item.destructor.is_present()) {
                throw InvalidIr(Violation.Ownership, root_item.span)
            }
            if let present(index) = root_item.region_field {
                if root_item.byte_tail || index >= root_item.fields.len() { throw InvalidIr(Violation.Product, root_item.span) }
                match root_item.fields[index] {
                    DataType.BorrowedBytes => {},
                    DataType.BorrowedProducts(id) => {
                        if product(program, id).is_none() { throw InvalidIr(Violation.Product, root_item.span) }
                    },
                    _ => { throw InvalidIr(Violation.Product, root_item.span) }
                }
            }
            if root_item.byte_tail {
                if !root_item.fields.is_empty() { throw InvalidIr(Violation.Product, root_item.span) }
                continue
            }
            if let present(destructor) = root_item.destructor {
                let present(destructor_fn) = lookup(program, destructor) else { throw InvalidIr(Violation.Ownership, root_item.span) }
                if root_item.copyable || destructor_fn.c_symbol.is_present() || destructor_fn.track_caller || destructor_fn.result_source.is_present() || destructor_fn.unsafe_call ||
                    destructor_fn.error.is_present() || !destructor_fn.result.is_scalar(Scalar.Unit) || destructor_fn.parameters.len() != 1usize ||
                    !destructor_fn.parameters[0usize].is(DataType.ProductPlace(root)) {
                    throw InvalidIr(Violation.Ownership, root_item.span)
                }
            }
            for index in 0usize..root_item.fields.len() {
                if root_item.region_field == present(index) { continue }
                let field = root_item.fields[index]
                if root_item.copyable && is_owned(program, field) { throw InvalidIr(Violation.Ownership, root_item.span) }
                match field {
                    DataType.Scalar(Scalar.Never) => { throw InvalidIr(Violation.Product, root_item.span) },
                    DataType.Scalar(_) | DataType.Array(_) | DataType.StaticBytes | DataType.StaticText | DataType.ByteSlicePointer(_) | DataType.BorrowedBytes | DataType.BorrowedText | DataType.NamedText(_) | DataType.BorrowedProducts(_) | DataType.TrackedSlice(_, _) | DataType.MutableBytes(_) | DataType.ScalarPlace(_) | DataType.ReadScalarPlace(_) => {},
                    DataType.Pointer(pointer) => {
                        if module_index == 0usize { try verify_thin_pointer(program, pointer, root_item.span) }
                    },
                    DataType.Callable(id) => try verify_callable(program, id, root_item.span),
                    DataType.Optional(payload) => try verify_payload(program, payload, root_item.span, !root_item.copyable),
                    DataType.Outcome(outcome) => try verify_outcome(program, outcome, root_item.span),
                    DataType.Enumeration(id) | DataType.ReadEnumPlace(id) => {
                        if enumeration(program, id).is_none() { throw InvalidIr(Violation.Enumeration, root_item.span) }
                    },
                    DataType.Product(target) => {
                        if product(program, target).is_none() { throw InvalidIr(Violation.Product, root_item.span) }
                    },
                    DataType.RegionProduct(target, _) | DataType.ProductPlace(target) | DataType.ReadProductPlace(target) => {
                        if nominal_product(program, target).is_none() { throw InvalidIr(Violation.Product, root_item.span) }
                    },
                    DataType.ReadByteProduct(target) => {
                        if !has_byte_tail(program, target) { throw InvalidIr(Violation.Product, root_item.span) }
                    },
                    _ => { throw InvalidIr(Violation.Product, root_item.span) }
                }
            }
        }
    }
}

fn layout_node(read program: Program, field: DataType): (usize, usize)? {
    let payload = if let DataType.Optional(payload) = field { payload.value_type() } else { field }
    match payload {
        DataType.Product(id) | DataType.RegionProduct(id, _) | DataType.ExclusiveByteDescriptor(id, _) => present((id.module_index, id.index)),
        DataType.Enumeration(id) => {
            if id.module_index >= program.modules.len() || id.index >= program.modules[id.module_index].enumerations.len() {
                none
            } else { present((id.module_index, program.modules[id.module_index].products.len() + id.index)) }
        },
        _ => none,
    }
}

copy type LayoutFacts { object: ObjectLayout; address_only: bool }

fn verify_value_storage(read program: Program, read layouts: List<List<LayoutFacts?>>,
    value: DataType, span: Span): Unit throws InvalidIr {
    if let DataType.ReadOptionalCell(id) = value {
        if !is_owned(program, DataType.Product(id)) { throw InvalidIr(Violation.Ownership, span) }
        if has_byte_tail(program, id) { return }
        let present(layout) = layouts[id.module_index][id.index] else { throw InvalidIr(Violation.Product, span) }
        if layout.address_only || layout.object.tagged_optional().is_none() { throw InvalidIr(Violation.Product, span) }
        return
    }
    if let DataType.RawOptionalCell(id) = value {
        if has_byte_tail(program, id) { return }
        let present(layout) = layouts[id.module_index][id.index] else { throw InvalidIr(Violation.Product, span) }
        if layout.address_only || layout.object.tagged_optional().is_none() { throw InvalidIr(Violation.Product, span) }
        return
    }
    if let DataType.Outcome(outcome) = value {
        try verify_value_storage(program, layouts, outcome.ok.value_type(), span)
        try verify_value_storage(program, layouts, outcome.err.value_type(), span)
        return
    }
}

fn field_object_layout(read program: Program, read layouts: List<List<LayoutFacts?>>,
    field: DataType, span: Span): (ObjectLayout, bool) throws InvalidIr {
    if let DataType.Outcome(outcome) = field {
        let (ok, ok_addr) = try field_object_layout(program, layouts, outcome.ok.value_type(), span)
        let (err, err_addr) = try field_object_layout(program, layouts, outcome.err.value_type(), span)
        let present(storage) = ok.tagged_outcome(err) else { throw InvalidIr(Violation.Product, span) }
        return (storage, ok_addr || err_addr)
    }
    let payload = if let DataType.Optional(payload) = field { payload.value_type() } else { field }
    var address_only = false
    let layout = match payload {
        DataType.Scalar(scalar) => scalar.hosted_layout(),
        DataType.Array(array) => {
            let present(layout) = array.hosted_layout() else { throw InvalidIr(Violation.Product, span) }
            address_only = true
            layout
        },
        DataType.StaticBytes | DataType.StaticText | DataType.BorrowedBytes | DataType.BorrowedText | DataType.NamedText(_) | DataType.BorrowedProducts(_) | DataType.TrackedSlice(_, _) | DataType.MutableBytes(_) | DataType.ByteSlicePointer(_) | DataType.ReadByteProduct(_) =>
            ObjectLayout(16u64, 8u64),
        DataType.Pointer(_) | DataType.Callable(_) | DataType.ReadScalarPlace(_) | DataType.ScalarPlace(_) | DataType.ReadEnumPlace(_) | DataType.ArrayPlace(_) | DataType.ReadArrayPlace(_) => ObjectLayout(8u64, 8u64),
        DataType.ReadProductPlace(id) | DataType.ProductPlace(id) =>
            if has_byte_tail(program, id) { ObjectLayout(16u64, 8u64) } else { ObjectLayout(8u64, 8u64) },
        DataType.Product(id) | DataType.RegionProduct(id, _) | DataType.ExclusiveByteDescriptor(id, _) => {
            if has_byte_tail(program, id) { ObjectLayout(16u64, 8u64) }
            else {
                let present((owner, slot)) = layout_node(program, payload) else { throw InvalidIr(Violation.Product, span) }
                let present(layout) = layouts[owner][slot] else { throw InvalidIr(Violation.Product, span) }
                address_only = layout.address_only
                layout.object
            }
        },
        _ => {
            let present((owner, slot)) = layout_node(program, payload) else { throw InvalidIr(Violation.Product, span) }
            let present(layout) = layouts[owner][slot] else { throw InvalidIr(Violation.Product, span) }
            address_only = layout.address_only
            layout.object
        },
    }
    let present(storage) = (if let DataType.Optional(_) = field { layout.tagged_optional() } else { present(layout) }) else {
        throw InvalidIr(Violation.Product, span)
    }
    (storage, address_only)
}

fn append_field_layout(read program: Program, read layouts: List<List<LayoutFacts?>>, mut result: ProductLayout,
    field: DataType, span: Span): bool throws InvalidIr {
    let (storage, address_only) = try field_object_layout(program, layouts, field, span)
    let present(_) = result.append(storage) else { throw InvalidIr(Violation.Product, span) }
    address_only
}

fn verify_layouts(read program: Program): List<List<LayoutFacts?>> throws InvalidIr {
    var status = List<List<u8>>()
    var layouts = List<List<LayoutFacts?>>()
    for module_ir in program.modules.as_slice() {
        let count = module_ir.products.len() + module_ir.enumerations.len()
        var entries = List<u8>()
        entries.resize(count, 0u8)
        status.push(take entries)
        var sizes = with_capacity<LayoutFacts?>(count)
        for _ in 0usize..count { sizes.push(none) }
        layouts.push(take sizes)
    }
    var work = List<(usize, usize, bool)>()
    for owner in 0usize..program.modules.len() {
        let count = status[owner].len()
        for slot in 0usize..count {
            work.push((owner, slot, false))
            while let present((module_index, index, finish)) = work.pop() {
                if status[module_index][index] == 2u8 { continue }
                let products = program.modules[module_index].products.len()
                if index < products {
                    let present(item) = nominal_product(program, ProductId(module_index, index)) else { continue }
                    if item.byte_tail { continue }
                    if finish {
                        var result = ProductLayout.new()
                        var address_only = false
                        for field in item.fields.as_slice() {
                            address_only = (try append_field_layout(program, layouts, mut result, field, item.span)) || address_only
                        }
                        layouts[module_index][index] = present(LayoutFacts(result.finish(), address_only))
                    } else {
                        if status[module_index][index] == 1u8 { throw InvalidIr(Violation.Product, item.span) }
                        status[module_index][index] = 1u8
                        work.push((module_index, index, true))
                        for field in item.fields.as_slice() {
                            if let DataType.Outcome(outcome) = field {
                                if let present((child, field_slot)) = layout_node(program, outcome.ok.value_type()) { work.push((child, field_slot, false)) }
                                if let present((child, field_slot)) = layout_node(program, outcome.err.value_type()) { work.push((child, field_slot, false)) }
                            } else if let present((child, field_slot)) = layout_node(program, field) { work.push((child, field_slot, false)) }
                        }
                        continue
                    }
                } else {
                    let present(item) = enumeration(program, EnumId(module_index, index - products)) else { continue }
                    if item.variants.is_empty() {
                        layouts[module_index][index] = present(LayoutFacts(item.representation.hosted_layout(), false))
                    } else if finish {
                        var result = ProductLayout.new()
                        let _ = try append_field_layout(program, layouts, mut result, DataType.Scalar(Scalar.I32), item.span)
                        var address_only = false
                        for variant in item.variants.as_slice() {
                            for field in variant.types.as_slice() {
                                address_only = (try append_field_layout(program, layouts, mut result, field, item.span)) || address_only
                            }
                        }
                        layouts[module_index][index] = present(LayoutFacts(result.finish(), address_only))
                    } else {
                        if status[module_index][index] == 1u8 { throw InvalidIr(Violation.Enumeration, item.span) }
                        status[module_index][index] = 1u8
                        work.push((module_index, index, true))
                        for variant in item.variants.as_slice() {
                            for field in variant.types.as_slice() {
                                if let DataType.Outcome(outcome) = field {
                                    if let present((child, field_slot)) = layout_node(program, outcome.ok.value_type()) { work.push((child, field_slot, false)) }
                                    if let present((child, field_slot)) = layout_node(program, outcome.err.value_type()) { work.push((child, field_slot, false)) }
                                } else if let present((child, field_slot)) = layout_node(program, field) { work.push((child, field_slot, false)) }
                            }
                        }
                        continue
                    }
                }
                status[module_index][index] = 2u8
            }
        }
    }
    take layouts
}

fn valid_character(bits: u128): bool {
    bits <= 0x10ffffu128 && (bits < 0xd800u128 || bits > 0xdfffu128)
}

pub fn verify(take program: Program): VerifiedProgram throws InvalidIr {
    for item in program.statics.as_slice() {
        let valid = match item.initializer {
            mettle_types.StaticInitializer.Scalar(scalar, bits) =>
                if !scalar.has_scalar_storage() { false }
                else if scalar.is(Scalar.Char) { valid_character(bits) }
                else if scalar.is_float() { scalar.is(Scalar.F64) || bits <= 0xffffffffu128 }
                else { bits <= (if scalar.is(Scalar.Bool) { 1u128 } else { scalar.integer_mask() }) },
            mettle_types.StaticInitializer.AtomicNull(pointee) => pointee.has_scalar_storage(),
            mettle_types.StaticInitializer.EmptyOptionalCell(payload) =>
                product(program, payload).is_none() || is_owned(program, DataType.Product(payload))
        }
        if !valid { throw InvalidIr(Violation.Operand, item.span) }
    }
    for array in program.static_arrays.as_slice() {
        let element = array.element
        if !element.has_scalar_storage() { throw InvalidIr(Violation.Operand, array.span) }
        let mask = if element.is(Scalar.Bool) { 1u128 }
            else if element.is(Scalar.F32) { 0xffffffffu128 }
            else if element.is(Scalar.F64) { 0xffffffffffffffffu128 }
            else { element.integer_mask() }
        for bits in array.values.as_slice() {
            let valid = if element.is(Scalar.Char) { valid_character(bits) } else { bits <= mask }
            if !valid {
                throw InvalidIr(Violation.Operand, array.span)
            }
        }
    }
    for signature in program.callables.as_slice() {
        if signature.result.is(Scalar.Never) ||
            (if let present(CopyPayload.Scalar(Scalar.Never)) = signature.error { true } else { false }) { throw InvalidIr(Violation.CallTarget, Span(0, 0, 0)) }
        for parameter in signature.parameters.as_slice() {
            match parameter {
                DataType.Scalar(Scalar.Never) => { throw InvalidIr(Violation.CallTarget, Span(0, 0, 0)) },
                DataType.Scalar(_) | DataType.BorrowedText | DataType.StaticText | DataType.BorrowedBytes | DataType.StaticBytes | DataType.ProductPlace(_) | DataType.ReadProductPlace(_) | DataType.Product(_) | DataType.ReadByteProduct(_) | DataType.RegionProduct(_, _) | DataType.Enumeration(_) | DataType.Pointer(_) | DataType.ByteSlicePointer(_) | DataType.TrackedSlice(_, _) | DataType.Optional(_) | DataType.ScalarPlace(_) | DataType.ReadScalarPlace(_) => {},
                _ => { throw InvalidIr(Violation.CallTarget, Span(0, 0, 0)) }
            }
        }
    }
    for module_ir in program.modules.as_slice() {
        for entry in module_ir.enumerations.as_slice() {
            let present(item) = entry.as_view() else { continue }
            let present(tag_type) = item.representation.tag() else { throw InvalidIr(Violation.Enumeration, item.span) }
            if tag_type.integer_width() == 0u32 || item.tags.is_empty() {
                throw InvalidIr(Violation.Enumeration, item.span)
            }
            let mask = tag_type.integer_mask()
            for tag in item.tags.iter() {
                if *tag > mask { throw InvalidIr(Violation.Enumeration, item.span) }
            }
            if !item.copyable && item.variants.is_empty() { throw InvalidIr(Violation.Ownership, item.span) }
            if !item.variants.is_empty() {
                let EnumRepresentation.Native = item.representation else { throw InvalidIr(Violation.Enumeration, item.span) }
                if item.variants.len() != item.tags.len() { throw InvalidIr(Violation.Enumeration, item.span) }
                var first = 1usize
                for index in 0usize..item.variants.len() {
                    let variant = read item.variants[index]
                    if variant.first != first || !item.tags.contains(index as u128) {
                        throw InvalidIr(Violation.Enumeration, item.span)
                    }
                    for field in variant.types.as_slice() {
                        if item.copyable && is_owned(program, field) { throw InvalidIr(Violation.Ownership, item.span) }
                        match field {
                            DataType.Scalar(Scalar.Never) => { throw InvalidIr(Violation.Enumeration, item.span) },
                            DataType.Scalar(_) | DataType.Array(_) | DataType.StaticBytes | DataType.StaticText | DataType.BorrowedBytes | DataType.BorrowedText | DataType.NamedText(_) | DataType.BorrowedProducts(_) | DataType.TrackedSlice(_, _) | DataType.ByteSlicePointer(_) | DataType.MutableBytes(_) | DataType.ScalarPlace(_) | DataType.ReadScalarPlace(_) => {},
                            DataType.ReadByteProduct(target) => {
                                if !has_byte_tail(program, target) { throw InvalidIr(Violation.Product, item.span) }
                            },
                            DataType.ReadProductPlace(target) | DataType.ProductPlace(target) | DataType.RegionProduct(target, _) => {
                                if nominal_product(program, target).is_none() { throw InvalidIr(Violation.Product, item.span) }
                            },
                            DataType.Pointer(pointer) => {
                                try verify_thin_pointer(program, pointer, item.span)
                            },
                            DataType.Callable(c) => try verify_callable(program, c, item.span),
                            DataType.Optional(payload) => try verify_payload(program, payload, item.span, !item.copyable),
                            DataType.Outcome(outcome) => try verify_outcome(program, outcome, item.span),
                            DataType.Product(target) => {
                                if nominal_product(program, target).is_none() { throw InvalidIr(Violation.Product, item.span) }
                            },
                            DataType.Enumeration(target) | DataType.ReadEnumPlace(target) => {
                                if enumeration(program, target).is_none() { throw InvalidIr(Violation.Enumeration, item.span) }
                            },
                            _ => { throw InvalidIr(Violation.Enumeration, item.span) }
                        }
                    }
                    first += variant.types.len()
                }
                if first == 1usize { throw InvalidIr(Violation.Enumeration, item.span) }
            }
        }
    }
    try verify_product_fields(program)
    let layouts = try verify_layouts(program)
    for item in program.statics.as_slice() {
        if let mettle_types.StaticInitializer.EmptyOptionalCell(payload) = item.initializer, product(program, payload).is_present() {
            try verify_value_storage(program, layouts, DataType.ReadOptionalCell(payload), item.span)
        }
    }
    if let present(entry) = program.entry {
        let present(function) = lookup(program, entry) else {
            throw InvalidIr(Violation.Entry, Span(0, 0, 0))
        }
        if function.c_symbol.is_present() || function.error.is_present() || !function.parameters.is_empty() ||
            !function.result.is_scalar(Scalar.I32) {
            throw InvalidIr(Violation.Entry, function.span)
        }
    }
    var ownership = false
    for module_ir in program.modules.as_slice() {
        for entry in module_ir.products.as_slice() {
            if let present(item) = entry.as_view(), !item.copyable { ownership = true; break }
        }
        if ownership { break }
        for entry in module_ir.enumerations.as_slice() {
            if let present(item) = entry.as_view(), !item.copyable { ownership = true; break }
        }
        if ownership { break }
    }
    var symbols = Map<List<u8>, FunctionId>()
    for module_index in 0usize..program.modules.len() {
        let functions = read program.modules[module_index].functions
        for index in 0usize..functions.len() {
            let function = read functions[index]
            if let present(symbol) = function.c_symbol.as_view() {
                let name = symbol.name.as_slice()
                if (function.blocks.is_empty() && !function.owned.is_empty()) || !mettle_types.hosted_c_symbol(name) ||
                    (symbol.variadic && (!function.blocks.is_empty() || function.parameters.is_empty())) ||
                    name == b"mettle_rt_cleanup" || name == b"mettle_rt_unwind_begin" || name == b"mettle_rt_unwind_end" ||
                    name == b"__gxx_personality_v0" ||

                    !function.result.is_c_value() || function.track_caller || function.error.is_present() || function.result_source.is_present() {
                    throw InvalidIr(Violation.CImport, function.span)
                }
                for parameter in function.parameters.as_slice() {
                    if !parameter.is_c_value() || parameter.is_scalar(Scalar.Never) {
                        throw InvalidIr(Violation.Parameter, function.span)
                    }
                }
                if let present(previous) = symbols.get(symbol.name) {
                    let earlier = lookup(program, *previous).or_panic()
                    if earlier.c_symbol.as_view().or_panic().variadic != symbol.variadic ||
                        !mettle_types.same_c_signature(earlier.result, earlier.parameters.as_slice(), function.result, function.parameters.as_slice()) {
                        throw InvalidIr(Violation.CImport, function.span)
                    }
                    if function.blocks.is_empty() { continue }
                    if !earlier.blocks.is_empty() { throw InvalidIr(Violation.CImport, function.span) }
                }
                let _ = symbols.insert(name.to_vec(), FunctionId(module_index, index))
                if function.blocks.is_empty() { continue }
            } else if function.blocks.is_empty() && module_index > 0usize { continue }
            let auditing = std.env.var_os(std.ffi.os_str_from_text("METTLE_AUDIT")).is_present()
            if auditing {
                if function.blocks.is_empty() { continue }
                if let failure(err) = capture verify_function(program, layouts, FunctionId(module_index, index), function, ownership) {
                    let v = err.violation as u32
                    let src = err.span.source
                    let beg = err.span.begin
                    std.io.eprint(f"[AUDIT:ir] v={v} mod={module_index} fn={index} src={src} byte={beg}\n")
                }
            } else {
                try verify_function(program, layouts, FunctionId(module_index, index), function, ownership)
            }
        }
    }
    VerifiedProgram(take program)
}

@test
fn reject_forged_callable_targets(): Unit {
    let span = Span(1, 2, 3)
    let scalar = DataType.Scalar(Scalar.I32)
    let pointer = DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, mettle_types.Pointee.Scalar(Scalar.U8)))
    for operation in alloc.vec.from_array([
        Operation.IndirectCall(0usize, 0usize, alloc.vec.from_array([1usize]), false),
        Operation.IndirectCall(1usize, 0usize, alloc.vec.from_array([1usize]), false),
        Operation.FunctionAddress(FunctionId(0usize, 1usize), 0usize),
        Operation.FunctionAddress(FunctionId(0usize, 2usize), 0usize),
        Operation.FunctionAddress(FunctionId(0usize, 3usize), 0usize)
    ]) {
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.Integer(Scalar.I32, 0u128), span),
            Instruction(take operation, span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(1usize), span)])
        var functions = alloc.vec.from_array([Function(alloc.vec.from_array([pointer]), scalar,
            take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        for variant in 0usize..3usize {
            let parameters = alloc.vec.from_array([scalar])
            let result = if variant == 1usize { DataType.Scalar(Scalar.U32) } else { scalar }
            let instructions = alloc.vec.from_array([Instruction(Operation.Integer(
                if variant == 1usize { Scalar.U32 } else { Scalar.I32 }, 0u128), span)])
            let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(0usize), span)])
            let effect = if variant == 2usize { present(scalar) } else { none }
            functions.push(Function(take parameters, result, take blocks, span, InlineHint.Default,
                false, variant == 0usize, none, effect, none, List<OwnedRoot>()))
        }
        let module_ir = Module(take functions, List<Product?>(), List<Enumeration?>())
        let contracts = alloc.vec.from_array([mettle_types.CallableSignature(alloc.vec.from_array([DataType.Scalar(Scalar.I32)]), Scalar.I32, none, none, false)])
        let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, take contracts, List<StaticArray>(), List<StaticStorage>())) else {
            core.panic.panic("verifier admitted a forged callable target")
        }
        let Violation.CallTarget = error.violation else { core.panic.panic("incorrect callable target diagnostic") }
    }
}

@test
fn reject_forged_indirect_arguments_and_effects(): Unit {
    let span = Span(1, 2, 3)
    for (operation, expected) in alloc.vec.from_array([
        (Operation.IndirectCall(0usize, 1usize, alloc.vec.from_array([2usize]), true), Violation.CallTarget),
        (Operation.IndirectCall(0usize, 0usize, List<usize>(), false), Violation.ArgumentCount),
        (Operation.IndirectCall(0usize, 0usize, alloc.vec.from_array([3usize]), false), Violation.ArgumentType),
        (Operation.IndirectCall(0usize, 0usize, alloc.vec.from_array([2usize]), true), Violation.Effect),
        (Operation.IndirectCall(1usize, 1usize, alloc.vec.from_array([2usize]), false), Violation.Effect)
    ]) {
        let parameters = alloc.vec.from_array([DataType.Callable(0usize), DataType.Callable(1usize)])
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.Parameter(1usize), span),
            Instruction(Operation.Integer(Scalar.I32, 0u128), span),
            Instruction(Operation.Boolean(false), span),
            Instruction(take operation, span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(2usize), span)])
        let functions = alloc.vec.from_array([Function(take parameters, DataType.Scalar(Scalar.I32), take blocks,
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let contracts = alloc.vec.from_array([
            CallableSignature(alloc.vec.from_array([DataType.Scalar(Scalar.I32)]), Scalar.I32, none, none, false),
            CallableSignature(alloc.vec.from_array([DataType.Scalar(Scalar.I32)]), Scalar.I32, present(CopyPayload.Scalar(Scalar.I32)), none, false)
        ])
        let modules = alloc.vec.from_array([Module(take functions, List<Product?>(), List<Enumeration?>())])
        let failure(error) = capture verify(Program(take modules, none, take contracts, List<StaticArray>(), List<StaticStorage>())) else {
            core.panic.panic("verifier admitted a forged indirect call")
        }
        if (error.violation as u32) != (expected as u32) { core.panic.panic("incorrect indirect call diagnostic") }
    }
}

@test
fn reject_forged_stored_callable_operands(): Unit {
    let span = Span(1, 2, 3)
    let holder = ProductId(0usize, 0usize)
    let other = ProductId(0usize, 1usize)
    let scalar = DataType.Scalar(Scalar.I32)
    let read_byte = DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, mettle_types.Pointee.Scalar(Scalar.U8)))
    let mut_byte = DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, mettle_types.Pointee.Scalar(Scalar.U8)))
    for (operation, expected) in alloc.vec.from_array([
        (Operation.Construct(holder, alloc.vec.from_array([2usize])), Violation.ArgumentType),
        (Operation.LoadField(holder, 0usize, 1usize), Violation.Operand),
        (Operation.IndirectCall(3usize, 0usize, alloc.vec.from_array([2usize, 0usize]), false), Violation.ArgumentType),
        (Operation.IndirectCall(3usize, 0usize, alloc.vec.from_array([4usize, 1usize]), false), Violation.ArgumentType)
    ]) {
        let parameters = alloc.vec.from_array([DataType.ProductPlace(holder), DataType.ProductPlace(other), read_byte, mut_byte])
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.Parameter(1usize), span),
            Instruction(Operation.Parameter(2usize), span),
            Instruction(Operation.LoadField(holder, 0usize, 0usize), span),
            Instruction(Operation.Parameter(3usize), span),
            Instruction(take operation, span),
            Instruction(Operation.Integer(Scalar.I32, 0u128), span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(6usize), span)])
        let functions = alloc.vec.from_array([Function(take parameters, scalar, take blocks,
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let products = alloc.vec.from_array([
            present(Product(alloc.vec.from_array([DataType.Callable(0usize)]), span, false, none, true, none)),
            present(Product(List<DataType>(), span, false, none, true, none))
        ])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let contracts = alloc.vec.from_array([CallableSignature(
            alloc.vec.from_array([mut_byte, DataType.ProductPlace(holder)]), Scalar.I32, none, none, false)])
        let failure(error) = capture verify(Program(take modules, none, take contracts, List<StaticArray>(), List<StaticStorage>())) else {
            core.panic.panic("verifier admitted a forged stored callback operand")
        }
        if (error.violation as u32) != (expected as u32) { core.panic.panic("incorrect stored callback diagnostic") }
    }
}

@test
fn reject_invalid_scalar_storage_operands(): Unit {
    let span = Span(1, 2, 3)
    let scalar = DataType.Scalar(Scalar.I32)
    for operation in alloc.vec.from_array([
        Operation.LocalStorage(DataType.Scalar(Scalar.I32), 1usize),
        Operation.LoadStorage(0usize),
        Operation.StoreStorage(3usize, 0usize),
        Operation.StoreStorage(2usize, 1usize),
        Operation.StoreStorage(2usize, 2usize)
    ]) {
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.I32, 0u128), span),
            Instruction(Operation.Integer(Scalar.U32, 0u128), span),
            Instruction(Operation.LocalStorage(DataType.Scalar(Scalar.I32), 0usize), span),
            Instruction(Operation.StaticAddress(StaticId(0usize)), span),
            Instruction(take operation, span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(0usize), span)])
        let functions = alloc.vec.from_array([Function(List<DataType>(), scalar, take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let module_ir = Module(take functions, List<Product?>(), List<Enumeration?>())
        let statics = alloc.vec.from_array([StaticStorage(mettle_types.StaticInitializer.Scalar(Scalar.I32, 0u128), span)])
        let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none,
            List<mettle_types.CallableSignature>(), List<StaticArray>(), take statics)) else {
            core.panic.panic("verifier admitted invalid scalar storage operands")
        }
        let Violation.Operand = error.violation else { core.panic.panic("incorrect storage operand diagnostic") }
    }
}

@test
fn reject_forged_atomic_operands(): Unit {
    let span = Span(1, 2, 3)
    for operation in alloc.vec.from_array([
        Operation.LoadStorage(0usize),
        Operation.AtomicLoad(0usize, 1usize),
        Operation.AtomicLoad(1usize, 2usize),
        Operation.AtomicCompareExchange(0usize, 4usize, 3usize, 2usize, 2usize),
        Operation.AtomicCompareExchange(0usize, 3usize, 3usize, 2usize, 1usize)
    ]) {
        let instructions = alloc.vec.from_array([
            Instruction(Operation.StaticAddress(StaticId(0usize)), span),
            Instruction(Operation.Integer(Scalar.I32, 0u128), span),
            Instruction(Operation.AtomicOrder(mettle_types.AtomicOrdering.Acquire), span),
            Instruction(Operation.AtomicLoad(0usize, 2usize), span),
            Instruction(Operation.PointerCast(Scalar.I32, 3usize), span),
            Instruction(take operation, span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(1usize), span)])
        let functions = alloc.vec.from_array([Function(List<DataType>(), DataType.Scalar(Scalar.I32), take blocks,
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let modules = alloc.vec.from_array([Module(take functions, List<Product?>(), List<Enumeration?>())])
        let statics = alloc.vec.from_array([StaticStorage(mettle_types.StaticInitializer.AtomicNull(Scalar.U8), span)])
        let failure(error) = capture verify(Program(take modules, none, List<CallableSignature>(),
            List<StaticArray>(), take statics)) else { panic("verifier admitted invalid atomic storage operands") }
        let Violation.Operand = error.violation else { panic("incorrect atomic storage operand diagnostic") }
    }
}

@test
fn construct_address_only_product_storage(): Unit {
    let span = Span(1, 2, 3)
    let construction = Span(1, 4, 5)
    let id = ProductId(0usize, 0usize)
    let array = ScalarArray(Scalar.U8, 2usize)
    let scalar = DataType.Scalar(Scalar.U8)
    for mode in [0u8, 1u8, 2u8] {
        let fields = alloc.vec.from_array([DataType.Array(array), scalar])
        let products = alloc.vec.from_array([present(Product(take fields, span, false, none, false, none))])
        var operands = alloc.vec.from_array([1usize])
        if mode != 1u8 { operands.push(if mode == 2u8 { 1usize } else { 0usize }) }
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.U8, 42u128), span),
            Instruction(Operation.RepeatArray(array, 0usize), span),
            Instruction(Operation.ConstructStorage(id, take operands), construction),
            Instruction(Operation.ProjectStorage(id, 0usize, 2usize), span),
            Instruction(Operation.Integer(Scalar.Usize, 1u128), span),
            Instruction(Operation.IndexArray(array, 3usize, 4usize, Scalar.Usize), span),
            Instruction(Operation.LoadStorage(5usize), span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(6usize), span)])
        let functions = alloc.vec.from_array([Function(List<DataType>(), scalar, take blocks,
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let program = Program(alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())]),
            none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>())
        if mode == 0u8 {
            let _ = (capture verify(take program)).or_panic()
        } else {
            let failure(error) = capture verify(take program) else { panic("accepted incomplete product storage") }
            match (mode, error.violation) {
                (1u8, Violation.ArgumentCount) | (2u8, Violation.ArgumentType) => {},
                _ => panic("incorrect product storage diagnostic")
            }
            assert(error.span.begin == construction.begin, "wrong product storage rejection span")
        }
    }
}

@test
fn result_fields_must_be_initialized_on_every_path(): Unit {
    let span = Span(1, 0, 1)
    let reading = Span(1, 3, 5)
    let finishing = Span(1, 6, 8)
    let id = ProductId(0usize, 0usize)
    let array = ScalarArray(Scalar.U8, 2usize)
    for read_first in [true, false] {
        let fields = alloc.vec.from_array([DataType.Array(array)])
        let products = alloc.vec.from_array([present(Product(take fields, span, false, none, true, none))])
        let entry = Block(List<DataType>(), alloc.vec.from_array([Instruction(Operation.Parameter(0usize), span)]),
            Terminator.Branch(0usize, Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span)
        let written = Block(List<DataType>(), alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.U8, 1u128), span),
            Instruction(Operation.RepeatArray(array, 0usize), span),
            Instruction(Operation.InitializeResultField(id, 0usize, 1usize), span)
        ]), Terminator.Jump(Edge(2usize, List<usize>())), span)
        var ending = List<Instruction>()
        if read_first { ending.push(Instruction(Operation.ReadResultField(id, 0usize), reading)) }
        ending.push(Instruction(Operation.FinishResult, finishing))
        let returned = ending.len() - 1usize
        let joined = Block(List<DataType>(), take ending, Terminator.Return(returned), span)
        let blocks = alloc.vec.from_array([take entry, take written, take joined])
        let functions = alloc.vec.from_array([Function(alloc.vec.from_array([DataType.Scalar(Scalar.Bool)]),
            DataType.ProductPlace(id), take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let program = Program(alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())]),
            none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>())
        let failure(error) = capture verify(take program) else { panic("accepted a path that skipped initialization") }
        let Violation.UninitializedResult = error.violation else { panic("wrong uninitialized result diagnostic") }
        assert(error.span.begin == (if read_first { reading.begin } else { finishing.begin }),
            "expected the first use of the uninitialized result field to be rejected")
    }
}

@test
fn constructed_storage_result_cannot_alias_parameter(): Unit {
    let span = Span(1, 0, 1)
    let ending = Span(1, 3, 5)
    let id = ProductId(0usize, 0usize)
    let place = DataType.ProductPlace(id)
    let fields = alloc.vec.from_array([DataType.Array(ScalarArray(Scalar.U8, 2usize))])
    let products = alloc.vec.from_array([present(Product(take fields, span, false, none, true, none))])
    let instructions = alloc.vec.from_array([Instruction(Operation.Parameter(0usize), span)])
    let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(0usize), ending)])
    let functions = alloc.vec.from_array([Function(alloc.vec.from_array([place]), place, take blocks,
        span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
    let program = Program(alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())]),
        none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>())
    let failure(error) = capture verify(take program) else { panic("a constructed result aliases an input") }
    let Violation.Return = error.violation else { panic("wrong construction return diagnostic") }
    assert(error.span.begin == ending.begin, "expected the aliasing return to be rejected")
}

@test
fn reject_whole_value_of_array_bearing_product(): Unit {
    let span = Span(1, 2, 3)
    let inner = ProductId(0usize, 0usize)
    let outer = ProductId(0usize, 1usize)
    let scalar = DataType.Scalar(Scalar.I32)
    for load in [false, true] {
        let fields = alloc.vec.from_array([DataType.Array(ScalarArray(Scalar.U8, 8usize))])
        let products = alloc.vec.from_array([
            present(Product(take fields, span, false, none, true, none)),
            present(Product(alloc.vec.from_array([DataType.Product(inner)]), span, false, none, true, none))
        ])
        let parameter = if load { DataType.ReadProductPlace(outer) } else { DataType.Product(outer) }
        var instructions = alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.I32, 0u128), span),
            Instruction(Operation.Parameter(0usize), span)
        ])
        if load { instructions.push(Instruction(Operation.LoadStorage(1usize), span)) }
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(0usize), span)])
        let functions = alloc.vec.from_array([Function(alloc.vec.from_array([parameter]), scalar, take blocks,
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let failure(error) = capture verify(Program(take modules, none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
            core.panic.panic("verifier admitted an array-bearing aggregate value")
        }
        let Violation.Product = error.violation else { core.panic.panic("incorrect array-bearing product diagnostic") }
    }
}

@test
fn reject_wrong_nominal_product_storage(): Unit {
    let span = Span(1, 2, 3)
    let first = ProductId(0usize, 0usize)
    let second = ProductId(0usize, 1usize)
    let first_value = DataType.Product(first)
    let second_value = DataType.Product(second)
    for operation in alloc.vec.from_array([
        Operation.ProjectStorage(second, 0usize, 2usize),
        Operation.StoreStorage(2usize, 1usize)
    ]) {
        let fields = DataType.Scalar(Scalar.I32)
        let products = alloc.vec.from_array([
            present(Product(alloc.vec.from_array([fields]), span, false, none, true, none)),
            present(Product(alloc.vec.from_array([fields]), span, false, none, true, none))
        ])
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.Parameter(1usize), span),
            Instruction(Operation.LocalStorage(first_value, 0usize), span),
            Instruction(take operation, span),
            Instruction(Operation.Unit, span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(4usize), span)])
        let functions = alloc.vec.from_array([
            Function(alloc.vec.from_array([first_value, second_value]), DataType.Scalar(Scalar.Unit),
                take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        ])
        let failure(error) = capture verify(Program(alloc.vec.from_array([
            Module(take functions, take products, List<Enumeration?>())
        ]), none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else { core.panic.panic("verifier admitted a different nominal product") }
        let Violation.Operand = error.violation else { core.panic.panic("incorrect product storage diagnostic") }
    }
}

@test
fn reject_write_through_read_projection(): Unit {
    let span = Span(1, 2, 3)
    let product = ProductId(0usize, 0usize)
    let scalar = DataType.Scalar(Scalar.I32)
    let products = alloc.vec.from_array([present(Product(alloc.vec.from_array([scalar]), span, false, none, true, none))])
    let instructions = alloc.vec.from_array([
        Instruction(Operation.Parameter(0usize), span),
        Instruction(Operation.ProjectStorage(product, 0usize, 0usize), span),
        Instruction(Operation.LoadStorage(1usize), span),
        Instruction(Operation.StoreStorage(1usize, 2usize), span)
    ])
    let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(2usize), span)])
    let functions = alloc.vec.from_array([
        Function(alloc.vec.from_array([DataType.ReadProductPlace(product)]), scalar, take blocks,
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    ])
    let module_ir = Module(take functions, take products, List<Enumeration?>())
    let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
        core.panic.panic("verifier admitted a write through a read projection")
    }
    let Violation.Operand = error.violation else { core.panic.panic("incorrect storage operand diagnostic") }
}

@test
fn reject_returned_scalar_storage(): Unit {
    let span = Span(1, 2, 3)
    let place = DataType.ScalarPlace(Scalar.I32)
    let instructions = alloc.vec.from_array([Instruction(Operation.Parameter(0usize), span)])
    let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(0usize), span)])
    let functions = alloc.vec.from_array([
        Function(alloc.vec.from_array([place]), place, take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    ])
    let module_ir = Module(take functions, List<Product?>(), List<Enumeration?>())
    let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
        core.panic.panic("verifier admitted an escaping scalar place")
    }
    let Violation.Return = error.violation else { core.panic.panic("incorrect storage return diagnostic") }
}

@test
fn reject_read_result_from_other_parameter(): Unit {
    let span = Span(1, 2, 3)
    let product = ProductId(0usize, 0usize)
    let place = DataType.ReadProductPlace(product)
    let products = alloc.vec.from_array([present(Product(alloc.vec.from_array([DataType.Scalar(Scalar.I32)]), span, false, none, true, none))])
    let instructions = alloc.vec.from_array([Instruction(Operation.Parameter(1usize), span)])
    let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(0usize), span)])
    let functions = alloc.vec.from_array([
        Function(alloc.vec.from_array([place, place]), place, take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    ])
    let module_ir = Module(take functions, take products, List<Enumeration?>())
    let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
        core.panic.panic("verifier admitted a read place from the wrong parameter")
    }
    let Violation.Return = error.violation else { core.panic.panic("incorrect storage return diagnostic") }
}

@test
fn reject_forward_value(): Unit {
    let span = Span(1, 2, 3)
    var instructions = List<Instruction>()
    instructions.push(Instruction(Operation.Arithmetic(Arithmetic.Add, Scalar.I32, 1, 1), span))
    instructions.push(Instruction(Operation.Integer(Scalar.I32, 2), span))
    var blocks = List<Block>()
    blocks.push(Block(List<DataType>(), take instructions, Terminator.Return(0), span))
    var functions = List<Function>()
    functions.push(Function(List<DataType>(), DataType.Scalar(Scalar.I32), take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>()))
    var modules = List<Module>()
    modules.push(Module(take functions, List<Product?>(), List<Enumeration?>()))
    let failure(error) = capture verify(Program(take modules, none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
        core.panic.panic("verifier admitted an instruction using a future value")
    }
    let Violation.Operand = error.violation else { core.panic.panic("incorrect IR rejection reason") }
    assert(error.span.source == 1 && error.span.begin == 2,
        "invalid operand lost its reason or source position")
}

@test
fn reject_forged_byte_tail_operations(): Unit {
    let span = Span(1, 2, 3)
    let first = ProductId(0usize, 0usize)
    let second = ProductId(0usize, 1usize)
    let view = DataType.ReadByteProduct(first)
    for fault in 0u32..5u32 {
        let products = alloc.vec.from_array([
            present(Product(List<DataType>(), span, true, none, true, none)), present(Product(List<DataType>(), span, true, none, true, none))
        ])
        var instructions = List<Instruction>()
        let (parameter, result, returned) = match fault {
            0u32 => {
                instructions.push(Instruction(Operation.Parameter(0usize), span))
                instructions.push(Instruction(Operation.ProjectByteTail(second, 0usize), span))
                instructions.push(Instruction(Operation.SliceLength(1usize), span))
                (view, DataType.Scalar(Scalar.Usize), 2usize)
            },
            1u32 => {
                instructions.push(Instruction(Operation.Parameter(1usize), span))
                (view, view, 0usize)
            },
            2u32 => {
                instructions.push(Instruction(Operation.Parameter(0usize), span))
                (DataType.Product(first), DataType.Product(first), 0usize)
            },
            _ => {
                instructions.push(Instruction(Operation.Parameter(1usize), span))
                instructions.push(Instruction(Operation.ByteFromRef(0usize), span))
                instructions.push(Instruction(Operation.ByteTransmute(first, 1usize), span))
                instructions.push(Instruction(Operation.ByteReborrow(if fault == 3u32 { second } else { first }, 2usize), span))
                (DataType.BorrowedBytes, view, 3usize)
            }
        }
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(returned), span)])
        let functions = alloc.vec.from_array([
            Function(alloc.vec.from_array([parameter, parameter]), result, take blocks, span, InlineHint.Default, false, false, none, none,
                if fault >= 3u32 { present(0usize) } else { none }, List<OwnedRoot>())
        ])
        let module_ir = Module(take functions, take products, List<Enumeration?>())
        let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
            core.panic.panic("verifier admitted an invalid byte-tail operation")
        }
        let expected = match fault { 0u32 | 3u32 => Violation.Operand, 1u32 | 4u32 => Violation.Return, _ => Violation.Product }
        assert((error.violation as u32) == (expected as u32), "incorrect byte-tail diagnostic")
    }
}

@test
fn reject_byte_tail_forwarded_from_another_receiver(): Unit {
    let span = Span(1, 2, 3)
    let id = ProductId(0usize, 0usize)
    let view = DataType.ReadByteProduct(id)
    for fault in 0usize..3usize {
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Parameter(if fault == 1usize { 1usize } else { 0usize }), span),
            Instruction(Operation.Parameter(1usize), span),
            Instruction(Operation.Call(FunctionId(0usize, 1usize), alloc.vec.from_array([0usize, 1usize])), span),
            Instruction(Operation.Call(FunctionId(0usize, 2usize), alloc.vec.from_array([2usize])), span)
        ])
        let project = alloc.vec.from_array([
            Instruction(Operation.Parameter(if fault == 2usize { 1usize } else { 0usize }), span),
            Instruction(Operation.ProjectByteTail(id, 0usize), span)
        ])
        let wrap = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.ByteFromRef(0usize), span),
            Instruction(Operation.ByteTransmute(id, 1usize), span),
            Instruction(Operation.ByteReborrow(id, 2usize), span)
        ])
        let functions = alloc.vec.from_array([
            Function(alloc.vec.from_array([view, view]), view,
                alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(3usize), span)]),
                span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>()),
            Function(alloc.vec.from_array([view, view]), DataType.BorrowedBytes,
                alloc.vec.from_array([Block(List<DataType>(), take project, Terminator.Return(1usize), span)]),
                span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>()),
            Function(alloc.vec.from_array([DataType.BorrowedBytes]), view,
                alloc.vec.from_array([Block(List<DataType>(), take wrap, Terminator.Return(3usize), span)]),
                span, InlineHint.Default, false, false, none, none, present(0usize), List<OwnedRoot>())
        ])
        let module_ir = Module(take functions, alloc.vec.from_array([present(Product(List<DataType>(), span, true, none, true, none))]), List<Enumeration?>())
        let outcome = take capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>()))
        if fault == 0usize {
            let success(_) = take outcome else { core.panic.panic("verifier rejected a receiver-derived byte-tail view") }
        } else {
            let failure(error) = take outcome else { core.panic.panic("verifier admitted a different receiver") }
            assert((error.violation as u32) == (Violation.Return as u32), "incorrect receiver provenance diagnostic")
        }
    }
}

@test
fn reject_cross_block_argument_type(): Unit {
    let span = Span(1, 2, 3)
    var start = List<Instruction>()
    start.push(Instruction(Operation.Boolean(true), span))
    var blocks = List<Block>()
    blocks.push(Block(List<DataType>(), take start, Terminator.Jump(Edge(1, alloc.vec.from_array([0usize]))), span))
    blocks.push(Block(alloc.vec.from_array([DataType.Scalar(Scalar.I32)]), List<Instruction>(), Terminator.Return(0), span))
    var functions = List<Function>()
    functions.push(Function(List<DataType>(), DataType.Scalar(Scalar.I32), take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>()))
    var modules = List<Module>()
    modules.push(Module(take functions, List<Product?>(), List<Enumeration?>()))
    let failure(error) = capture verify(Program(take modules, none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
        core.panic.panic("verifier admitted a bool on an i32 block parameter edge")
    }
    let Violation.EdgeArguments = error.violation else { core.panic.panic("incorrect edge diagnostic") }
}

@test
fn reject_static_promotion_of_borrowed_subslice(): Unit {
    let span = Span(1, 2, 3)
    let instructions = alloc.vec.from_array([
        Instruction(Operation.Parameter(0usize), span),
        Instruction(Operation.Integer(Scalar.Usize, 0u128), span),
        Instruction(Operation.SliceRange(0usize, 1usize, none, false, DataType.Scalar(Scalar.U8)), span)
    ])
    let blocks = alloc.vec.from_array([
        Block(List<DataType>(), take instructions, Terminator.Jump(Edge(1usize, alloc.vec.from_array([2usize]))), span),
        Block(alloc.vec.from_array([DataType.StaticBytes]), List<Instruction>(), Terminator.Return(0usize), span)
    ])
    let functions = alloc.vec.from_array([
        Function(alloc.vec.from_array([DataType.BorrowedBytes]), DataType.StaticBytes, take blocks,
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    ])
    let module_ir = Module(take functions, List<Product?>(), List<Enumeration?>())
    let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
        core.panic.panic("verifier promoted borrowed byte storage to static backing")
    }
    let Violation.EdgeArguments = error.violation else { core.panic.panic("incorrect borrowed byte escape diagnostic") }
}

@test
fn reject_region_product_escape(): Unit {
    let span = Span(1, 2, 3)
    let id = ProductId(0usize, 0usize)
    for (operand, backing) in [(0usize, SliceBacking.Parameter(0usize)),
        (1usize, SliceBacking.Parameter(0usize)), (0usize, SliceBacking.Static)] {
        let parameters = alloc.vec.from_array([
            if let SliceBacking.Static = backing { DataType.BorrowedBytes } else { DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Parameter(0usize)) },
            DataType.BorrowedBytes
        ])
        let ops = alloc.vec.from_array([
            Instruction(Operation.Parameter(operand), span),
            Instruction(Operation.Construct(id, alloc.vec.from_array([0usize])), span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take ops, Terminator.Return(1usize), span)])
        let function = Function(take parameters, DataType.RegionProduct(id, backing), take blocks,
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let products = alloc.vec.from_array([
            present(Product(alloc.vec.from_array([DataType.BorrowedBytes]), span, false, present(0usize), true, none))
        ])
        let module_ir = Module(alloc.vec.from_array([take function]), take products, List<Enumeration?>())
        let verdict = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>()))
        if operand == 0usize, let SliceBacking.Parameter(_) = backing {
            let _ = verdict.or_panic();
        } else {
            let failure(error) = take verdict else { core.panic.panic("verifier admitted a borrowed product escape") }
            let Violation.Return = error.violation else { core.panic.panic("incorrect borrowed product escape diagnostic") }
        }
    }
}

@test
fn reject_reusing_consumed_scoped_descriptor(): Unit {
    let span = Span(1, 2, 3)
    let field = ProductId(0usize, 0usize)
    let descriptor = ProductId(0usize, 1usize)
    let scalar = DataType.Scalar(Scalar.I32)
    let products = alloc.vec.from_array([
        present(Product(alloc.vec.from_array([scalar]), span, false, none, true, none)),
        present(Product(alloc.vec.from_array([DataType.BorrowedProducts(field)]), span, false, present(0usize), true, none))
    ])
    let source = SliceBacking.Parameter(0usize)
    let descriptor_type = DataType.RegionProduct(descriptor, source)
    let construct = alloc.vec.from_array([
        Instruction(Operation.Parameter(0usize), span),
        Instruction(Operation.Construct(descriptor, alloc.vec.from_array([0usize])), span)
    ])
    let build = Function(alloc.vec.from_array([DataType.TrackedSlice(SliceElement.Product(field), source)]),
        descriptor_type, alloc.vec.from_array([Block(List<DataType>(), take construct, Terminator.Return(1usize), span)]),
        span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    let render_ops = alloc.vec.from_array([Instruction(Operation.Integer(Scalar.I32, 42u128), span)])
    let render = Function(alloc.vec.from_array([descriptor_type]), scalar,
        alloc.vec.from_array([Block(List<DataType>(), take render_ops, Terminator.Return(0usize), span)]),
        span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    let operations = alloc.vec.from_array([
        Instruction(Operation.Integer(Scalar.I32, 1u128), span),
        Instruction(Operation.Construct(field, alloc.vec.from_array([0usize])), span),
        Instruction(Operation.StackSlice(7u32, field, alloc.vec.from_array([1usize])), span),
        Instruction(Operation.Call(FunctionId(0usize, 1usize), alloc.vec.from_array([2usize])), span),
        Instruction(Operation.Call(FunctionId(0usize, 2usize), alloc.vec.from_array([3usize])), span),
        Instruction(Operation.Call(FunctionId(0usize, 2usize), alloc.vec.from_array([3usize])), span)
    ])
    let caller = Function(List<DataType>(), scalar,
        alloc.vec.from_array([Block(List<DataType>(), take operations, Terminator.Return(5usize), span)]),
        span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    let module_ir = Module(alloc.vec.from_array([take caller, take build, take render]), take products, List<Enumeration?>())
    let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
        core.panic.panic("verifier admitted reuse after the consuming call")
    }
    let Violation.ArgumentType = error.violation else { core.panic.panic("incorrect array-backed descriptor diagnostic") }
}

@test
fn reject_forged_or_reused_fixed_byte_view(): Unit {
    let span = Span(1, 2, 3)
    let scalar = DataType.Scalar(Scalar.I32)
    for mode in [0u8, 1u8, 2u8] {
        let callee = Function(alloc.vec.from_array([DataType.BorrowedBytes]), scalar,
            alloc.vec.from_array([Block(List<DataType>(), alloc.vec.from_array([
                Instruction(Operation.Integer(Scalar.I32, 42u128), span)
            ]), Terminator.Return(0usize), span)]),
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let target = FunctionId(0usize, 1usize)
        let code = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.ByteArrayView(7u32, if mode == 0u8 { 3usize } else { 2usize }, 0usize, false, none), span),
            Instruction(Operation.Integer(Scalar.Usize, 1u128), span),
            Instruction(Operation.SliceRange(1usize, 2usize, none, false, DataType.Scalar(Scalar.U8)), span),
            Instruction(Operation.Call(target, alloc.vec.from_array([if mode == 1u8 { 1usize } else { 3usize }])), span),
            Instruction(Operation.Call(target, alloc.vec.from_array([3usize])), span)
        ])
        let caller = Function(alloc.vec.from_array([DataType.ReadArrayPlace(ScalarArray(Scalar.U8, 2usize))]), scalar,
            alloc.vec.from_array([Block(List<DataType>(), take code, Terminator.Return(5usize), span)]),
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let module_ir = Module(alloc.vec.from_array([take caller, take callee]), List<Product?>(), List<Enumeration?>())
        let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
            core.panic.panic("verifier admitted a forged extent or reuse of a consumed byte view")
        }
        match (mode, error.violation) {
            (0u8, Violation.Operand) | (1u8, Violation.ArgumentType) | (2u8, Violation.ArgumentType) => {},
            _ => core.panic.panic("incorrect fixed byte view diagnostic")
        }
    }
}

@test
fn reject_forged_exclusive_byte_range_and_reuse(): Unit {
    let span = Span(1, 2, 3)
    let invalid = Span(1, 4, 5)
    let scalar = DataType.Scalar(Scalar.I32)
    let bytes = DataType.MutableBytes(SliceBacking.Anonymous)
    let array = ScalarArray(Scalar.U8, 2usize)
    let target = FunctionId(0usize, 1usize)
    for (readonly, reused) in [(true, 4usize), (false, 1usize), (false, 4usize)] {
        let callee = Function(alloc.vec.from_array([bytes]), scalar,
            alloc.vec.from_array([Block(List<DataType>(), alloc.vec.from_array([
                Instruction(Operation.Integer(Scalar.I32, 42u128), span)
            ]), Terminator.Return(0usize), span)]),
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let caller = Function(alloc.vec.from_array([if readonly { DataType.ReadArrayPlace(array) } else { DataType.ArrayPlace(array) }]),
            scalar, alloc.vec.from_array([Block(List<DataType>(), alloc.vec.from_array([
                Instruction(Operation.Parameter(0usize), span),
                Instruction(Operation.ByteArrayView(7u32, 2usize, 0usize, true, none), if readonly { invalid } else { span }),
                Instruction(Operation.Integer(Scalar.Usize, 0u128), span),
                Instruction(Operation.Integer(Scalar.Usize, 1u128), span),
                Instruction(Operation.SliceRange(1usize, 2usize, present(3usize), false, DataType.Scalar(Scalar.U8)), span),
                Instruction(Operation.Call(target, alloc.vec.from_array([reused])), if reused == 1usize { invalid } else { span }),
                Instruction(Operation.Call(target, alloc.vec.from_array([4usize])), invalid)
            ]), Terminator.Return(6usize), span)]),
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let module_ir = Module(alloc.vec.from_array([take caller, take callee]), List<Product?>(), List<Enumeration?>())
        let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
            core.panic.panic("verifier admitted forged or reused exclusive byte range")
        }
        match (readonly, error.violation) {
            (true, Violation.Operand) | (false, Violation.ArgumentType) => {},
            _ => core.panic.panic("incorrect exclusive byte range diagnostic")
        }
        assert(error.span.begin == invalid.begin, "wrong rejected byte range instruction")
    }
}

@test
fn reject_exclusive_byte_descriptor_with_wrong_nominal_type(): Unit {
    let span = Span(1, 2, 3)
    let wrong = Span(1, 4, 5)
    let array = DataType.ArrayPlace(ScalarArray(Scalar.U8, 2usize))
    let integer = DataType.Scalar(Scalar.I32)
    let first = ProductId(0usize, 0usize)
    let second = ProductId(0usize, 1usize)
    let bytes = DataType.MutableBytes(SliceBacking.Anonymous)
    let descriptor = DataType.ExclusiveByteDescriptor(first, SliceBacking.Anonymous)
    let callee = Function(alloc.vec.from_array([descriptor]), integer,
        alloc.vec.from_array([Block(List<DataType>(), alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.I32, 42u128), span)
        ]), Terminator.Return(0usize), span)]),
        span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    let caller = Function(alloc.vec.from_array([array]), integer,
        alloc.vec.from_array([Block(List<DataType>(), alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.ByteArrayView(7u32, 2usize, 0usize, true, present(second)), span),
            Instruction(Operation.Call(FunctionId(0usize, 1usize), alloc.vec.from_array([1usize])), wrong)
        ]), Terminator.Return(2usize), span)]),
        span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    let products = alloc.vec.from_array([
        present(Product(alloc.vec.from_array([bytes]), span, false, present(0usize), false, none)),
        present(Product(alloc.vec.from_array([bytes]), span, false, present(0usize), false, none))
    ])
    let module_ir = Module(alloc.vec.from_array([take caller, take callee]), take products, List<Enumeration?>())
    let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
        core.panic.panic("verifier substituted a different exclusive descriptor")
    }
    let Violation.ArgumentType = error.violation else { core.panic.panic("incorrect exclusive descriptor diagnostic") }
    assert(error.span.begin == wrong.begin, "wrong rejected descriptor instruction")
}

@test
fn reject_forged_mutable_receiver_result(): Unit {
    let span = Span(1, 2, 3)
    let returned = Span(1, 4, 5)
    let receiver_type = ProductId(0usize, 0usize)
    let place = DataType.ProductPlace(receiver_type)
    for (source, return_copy, valid) in [
        (present(0usize), false, true),
        (present(0usize), true, false),
        (present(1usize), false, false),
        (none, false, false)
    ] {
        var code = alloc.vec.from_array([Instruction(Operation.Parameter(0usize), span)])
        if return_copy {
            code.push(Instruction(Operation.LoadStorage(0usize), span))
            code.push(Instruction(Operation.LocalStorage(DataType.Product(receiver_type), 1usize), span))
        }
        let body = Block(List<DataType>(), take code, Terminator.Return(if return_copy { 2usize } else { 0usize }), returned)
        let function = Function(alloc.vec.from_array([place]), place, alloc.vec.from_array([take body]),
            span, InlineHint.Default, false, false, none, none, source, List<OwnedRoot>())
        let item = Product(alloc.vec.from_array([DataType.Scalar(Scalar.I32)]), span, false, none, true, none)
        let module_ir = Module(alloc.vec.from_array([take function]), alloc.vec.from_array([present(take item)]), List<Enumeration?>())
        match capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) {
            success(_) => assert(valid, "verifier admitted a forged mutable receiver result"),
            failure(error) => {
                let Violation.Return = error.violation else { core.panic.panic("incorrect receiver result diagnostic") }
                assert(!valid && error.span.begin == if source == present(0usize) { returned.begin } else { span.begin },
                    "wrong rejected receiver result")
            }
        }
    }
}

@test
fn reject_forged_text_values(): Unit {
    let span = Span(1, 2, 3)
    for invalid_literal in [true, false] {
        let parameters = if invalid_literal { List<DataType>() } else { alloc.vec.from_array([DataType.BorrowedText]) }
        let operand = if invalid_literal { Operation.StaticView(alloc.vec.from_array([255u8]), true) }
            else { Operation.Parameter(0usize) }
        let blocks = alloc.vec.from_array([
            Block(List<DataType>(), alloc.vec.from_array([Instruction(take operand, span)]), Terminator.Return(0usize), span)
        ])
        let functions = alloc.vec.from_array([
            Function(take parameters, DataType.StaticText, take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        ])
        let module_ir = Module(take functions, List<Product?>(), List<Enumeration?>())
        let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
            core.panic.panic("verifier admitted invalid UTF-8 or borrowed Text as a static Text result")
        }
        match (invalid_literal, error.violation) {
            (true, Violation.Operand) | (false, Violation.Return) => {},
            _ => core.panic.panic("incorrect Text verification diagnostic")
        }
    }
}

@test
fn reject_static_promotion_of_text_join(): Unit {
    let span = Span(1, 2, 3)
    let yes = Edge(2usize, alloc.vec.from_array([2usize]))
    let no = Edge(1usize, alloc.vec.from_array([1usize]))
    let entry = Block(List<DataType>(), alloc.vec.from_array([
        Instruction(Operation.Parameter(0usize), span),
        Instruction(Operation.Parameter(1usize), span),
        Instruction(Operation.StaticView(List<u8>(), true), span)
    ]), Terminator.Branch(0usize, take yes, take no), span)
    let borrowed = Block(alloc.vec.from_array([DataType.BorrowedText]), List<Instruction>(),
        Terminator.Jump(Edge(2usize, alloc.vec.from_array([0usize]))), span)
    let join = Block(alloc.vec.from_array([DataType.BorrowedText]), List<Instruction>(), Terminator.Return(0usize), span)
    let functions = alloc.vec.from_array([
        Function(alloc.vec.from_array([DataType.Scalar(Scalar.Bool), DataType.BorrowedText]), DataType.StaticText,
            alloc.vec.from_array([take entry, take borrowed, take join]), span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    ])
    let module_ir = Module(take functions, List<Product?>(), List<Enumeration?>())
    let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
        core.panic.panic("verifier returned borrowed Text after a join as static")
    }
    let Violation.Return = error.violation else { core.panic.panic("Text loan must shorten at the join and be rejected at return") }
}

@test
fn reject_inconsistent_assembly_outputs(): Unit {
    let span = Span(1, 2, 3)
    let projection = Span(1, 4, 5)
    let general = AssemblyRegister.General
    for duplicate in [true, false] {
        let inputs = if duplicate {
            alloc.vec.from_array([(0usize, Scalar.U32, general, present(0usize)), (0usize, Scalar.U32, general, present(0usize))])
        } else { alloc.vec.from_array([(0usize, Scalar.U32, general, present(0usize))]) }
        let assembly = Assembly(alloc.vec.from_array([
            AssemblyPiece.Operand(AssemblyOperand.Output(0usize), b'e'),
            AssemblyPiece.Operand(AssemblyOperand.Output(1usize), b'e')
        ]), take inputs, alloc.vec.from_array([(Scalar.U32, general), (Scalar.I32, general)]),
            AssemblyOptions(true, true, true, true))
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.U32, 1u128), span),
            Instruction(Operation.InlineAssembly(take assembly), span),
            Instruction(Operation.AssemblyOutput(1usize, 2usize), projection)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(2usize), span)])
        let functions = alloc.vec.from_array([Function(List<DataType>(), DataType.Scalar(Scalar.I32),
            take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let failure(error) = capture verify(Program(alloc.vec.from_array([Module(take functions, List<Product?>(), List<Enumeration?>())]), none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
            core.panic.panic("verifier admitted inconsistent assembly IR")
        }
        let Violation.Operand = error.violation else { core.panic.panic("wrong assembly diagnostic") }
        assert(error.span.begin == (if duplicate { span.begin } else { projection.begin }), "wrong rejected assembly instruction")
    }
}

@test
fn reject_invalid_integer_representation(): Unit {
    let span = Span(1, 2, 3)
    for operation in alloc.vec.from_array([
        Operation.Integer(Scalar.U8, 256),
        Operation.Integer(Scalar.Char, 0xd800),
        Operation.Integer(Scalar.Char, 0x110000),
        Operation.TypeIdentity(TypeIdentity.Named(Pointee.Product(ProductId(0usize, 0usize)))),
        Operation.Arithmetic(Arithmetic.Add, Scalar.U32, 0, 0),
        Operation.TrailingZeros(Scalar.I8, 0),
        Operation.WrappingSub(Scalar.I8, 0, 0),
        Operation.Shift(Shift.Left, Scalar.U8, Scalar.U32, 0, 0),
        Operation.Cast(Scalar.I32, Scalar.U32, 0),
        Operation.Cast(Scalar.U8, Scalar.Bool, 0),
        Operation.Cast(Scalar.U32, Scalar.Char, 1)
    ]) {
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.U8, 255), span),
            Instruction(Operation.Integer(Scalar.U32, 0xd800), span),
            Instruction(take operation, span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(0), span)])
        let functions = alloc.vec.from_array([Function(List<DataType>(), DataType.Scalar(Scalar.U8), take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let failure(error) = capture verify(Program(alloc.vec.from_array([Module(take functions, List<Product?>(), List<Enumeration?>())]), none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
            core.panic.panic("verifier admitted inconsistent integer IR")
        }

        let Violation.Operand = error.violation else { core.panic.panic("incorrect integer operand diagnostic") }
    }
}

@test
fn reject_missing_nominal_pointer_target(): Unit {
    let span = Span(1, 2, 3)
    let pointer = DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Mut,
        mettle_types.Pointee.Product(ProductId(0usize, 0usize))))
    let instructions = alloc.vec.from_array([Instruction(Operation.Parameter(0usize), span)])
    let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(0usize), span)])
    let functions = alloc.vec.from_array([Function(alloc.vec.from_array([pointer]), pointer, take blocks,
        span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
    let modules = alloc.vec.from_array([Module(take functions, List<Product?>(), List<Enumeration?>())])
    let failure(error) = capture verify(Program(take modules, none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
        core.panic.panic("verifier admitted a missing pointer pointee")
    }
    let Violation.Product = error.violation else { core.panic.panic("incorrect pointer pointee diagnostic") }
}

@test
fn reject_forged_raw_witness_receivers(): Unit {
    let span = Span(1, 2, 3)
    let owner = ProductId(0usize, 0usize)
    let allocator = ProductId(0usize, 1usize)
    let other = ProductId(0usize, 2usize)
    let caller = FunctionId(0usize, 0usize)
    let target = FunctionId(0usize, 1usize)
    let unit = DataType.Scalar(Scalar.Unit)
    let cases = [
        (false, true, mettle_types.PointerAccess.Mut, allocator, Violation.Ownership),
        (true, false, mettle_types.PointerAccess.Mut, allocator, Violation.CallTarget),
        (true, true, mettle_types.PointerAccess.Read, allocator, Violation.ArgumentType),
        (true, true, mettle_types.PointerAccess.Mut, other, Violation.ArgumentType)
    ]
    for (registered, unsafe_call, access, pointee, violation) in cases {
        let pointer = DataType.Pointer(mettle_types.ThinPointer(access, mettle_types.Pointee.Product(pointee)))
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.LoadField(owner, 0usize, 0usize), span),
            Instruction(Operation.RawWitnessCall(target, 0usize, alloc.vec.from_array([1usize])), span)
        ])
        let functions = alloc.vec.from_array([
            Function(alloc.vec.from_array([DataType.ProductPlace(owner)]), unit,
                alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(2usize), span)]),
                span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>()),
            Function(alloc.vec.from_array([DataType.ProductPlace(allocator)]), unit,
                alloc.vec.from_array([Block(List<DataType>(), alloc.vec.from_array([Instruction(Operation.Unit, span)]),
                    Terminator.Return(0usize), span)]), span, InlineHint.Default, false, unsafe_call, none, none, none, List<OwnedRoot>())
        ])
        let destructor = if registered { present(caller) } else { none }
        let products = alloc.vec.from_array([
            present(Product(alloc.vec.from_array([pointer]), span, false, none, false, destructor)),
            present(Product(List<DataType>(), span, false, none, true, none)),
            present(Product(List<DataType>(), span, false, none, true, none))
        ])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let failure(error) = take capture verify(Program(take modules, none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
            core.panic.panic("verifier admitted a forged raw witness call")
        }
        assert(error.violation as u32 == violation as u32, "unexpected raw witness call diagnostic")
    }
}

@test
fn reject_inconsistent_pointer_operands(): Unit {
    let span = Span(1, 2, 3)
    let pointer = DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Read, mettle_types.Pointee.Scalar(Scalar.U8)))
    for operation in alloc.vec.from_array([
        Operation.PointerAdd(Scalar.U32, 0usize, 1usize),
        Operation.PointerAdd(Scalar.U8, 0usize, 2usize),
        Operation.PointerCast(Scalar.U32, 1usize),
        Operation.PointerReadUnaligned(Scalar.U32, 0usize)
    ]) {
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.Integer(Scalar.Usize, 0), span),
            Instruction(Operation.Integer(Scalar.I32, 0), span),
            Instruction(take operation, span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(0), span)])
        let functions = alloc.vec.from_array([Function(alloc.vec.from_array([pointer]), pointer, take blocks,
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let failure(error) = capture verify(Program(alloc.vec.from_array([Module(take functions, List<Product?>(), List<Enumeration?>())]), none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
            core.panic.panic("verifier admitted inconsistent raw pointer IR")
        }
        let Violation.Operand = error.violation else { core.panic.panic("incorrect pointer operand diagnostic") }
    }
}

@test
fn reject_projection_from_same_shape_different_product(): Unit {
    let span = Span(1, 2, 3)
    let first = ProductId(0usize, 0usize)
    let second = ProductId(0usize, 1usize)
    let products = alloc.vec.from_array([
        present(Product(alloc.vec.from_array([DataType.Scalar(Scalar.I32)]), span, false, none, true, none)),
        present(Product(alloc.vec.from_array([DataType.Scalar(Scalar.I32)]), span, false, none, true, none))
    ])
    let instructions = alloc.vec.from_array([
        Instruction(Operation.Integer(Scalar.I32, 42u128), span),
        Instruction(Operation.Construct(first, alloc.vec.from_array([0usize])), span),
        Instruction(Operation.Project(second, 0usize, 1usize), span)
    ])
    let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(2usize), span)])
    let functions = alloc.vec.from_array([Function(List<DataType>(), DataType.Scalar(Scalar.I32), take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
    let failure(error) = capture verify(Program(alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())]), none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
        core.panic.panic("verifier admitted projection from a different nominal product")
    }
    let Violation.Operand = error.violation else { core.panic.panic("wrong product projection diagnostic") }
}

@test
fn reject_cross_module_product_signature_mismatch(): Unit {
    let span = Span(1, 2, 3)
    let local_type = DataType.Product(ProductId(0usize, 0usize))
    let remote_id = ProductId(1usize, 0usize)
    let remote_type = DataType.Product(remote_id)
    for wrong_argument in [true, false] {
        let caller_ops = alloc.vec.from_array([
            Instruction(Operation.Construct(remote_id, List<usize>()), span),
            Instruction(Operation.Call(FunctionId(1usize, 0usize), alloc.vec.from_array([0usize])), span)
        ])
        let caller_blocks = alloc.vec.from_array([
            Block(List<DataType>(), take caller_ops, Terminator.Return(1usize), span)
        ])
        let caller = Function(List<DataType>(), if wrong_argument { remote_type } else { local_type },
            take caller_blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let callee_ops = alloc.vec.from_array([Instruction(Operation.Parameter(0usize), span)])
        let callee_blocks = alloc.vec.from_array([
            Block(List<DataType>(), take callee_ops, Terminator.Return(0usize), span)
        ])
        let callee_type = if wrong_argument { local_type } else { remote_type }
        let callee = Function(alloc.vec.from_array([callee_type]), callee_type, take callee_blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let modules = alloc.vec.from_array([
            Module(alloc.vec.from_array([take caller]), alloc.vec.from_array([present(Product(List<DataType>(), span, false, none, true, none))]), List<Enumeration?>()),
            Module(alloc.vec.from_array([take callee]), alloc.vec.from_array([present(Product(List<DataType>(), span, false, none, true, none))]), List<Enumeration?>())
        ])
        let failure(error) = capture verify(Program(take modules, none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
            core.panic.panic("different modules' product identities matched")
        }

        match (wrong_argument, error.violation) {
            (true, Violation.ArgumentType) | (false, Violation.Return) => {},
            _ => core.panic.panic("incorrect product signature diagnostic")
        }
    }
}

@test
fn reject_forged_enum_operations(): Unit {
    let span = Span(1, 2, 3)
    let declared = EnumId(0usize, 0usize)
    let other = EnumId(0usize, 1usize)
    for (test, wrong_tag) in [(false, true), (false, false), (true, true), (true, false)] {
        var tags = Set<u128>()
        let _ = tags.insert(7u128)
        var other_tags = Set<u128>()
        let _ = other_tags.insert(7u128)
        let representation = EnumRepresentation.Integer(Scalar.U8)
        let enums = alloc.vec.from_array([
            present(Enumeration(representation, take tags, List<VariantFields>(), true, span)),
            present(Enumeration(representation, take other_tags, List<VariantFields>(), true, span))
        ])
        let bits = if wrong_tag { 8u128 } else { 7u128 }
        var instructions = List<Instruction>()
        if test {
            instructions.push(Instruction(Operation.EnumVariant(declared, 7u128), span))
            let owner = if wrong_tag { declared } else { other }
            instructions.push(Instruction(Operation.EnumTest(owner, bits, 0usize), span))
        } else {
            instructions.push(Instruction(Operation.EnumVariant(declared, bits), span))
        }
        let blocks = alloc.vec.from_array([
            Block(List<DataType>(), take instructions, Terminator.Return(if test { 1usize } else { 0usize }), span)
        ])
        let result = if test { DataType.Scalar(Scalar.Bool) } else { DataType.Enumeration(if wrong_tag { declared } else { other }) }
        let functions = alloc.vec.from_array([Function(List<DataType>(), result, take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let failure(error) = capture verify(Program(alloc.vec.from_array([Module(take functions, List<Product?>(), take enums)]), none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
            core.panic.panic("verifier admitted an invalid enum value")
        }
        match (test || wrong_tag, error.violation) {
            (true, Violation.Operand) | (false, Violation.Return) => {},
            _ => core.panic.panic("incorrect enum operation diagnostic")
        }
    }
}

@test
fn reject_forged_variant_edges(): Unit {
    let span = Span(1, 2, 3)
    let id = EnumId(0usize, 0usize)
    let payload = DataType.Scalar(Scalar.I32)
    for wrong_edge in [false, true] {
        var tags = Set<u128>()
        let _ = tags.insert(0u128)
        let variants = alloc.vec.from_array([VariantFields(1usize, alloc.vec.from_array([payload]))])
        let enums = alloc.vec.from_array([present(Enumeration(EnumRepresentation.Native, take tags, take variants, true, span))])
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.I32, 42u128), span),
            Instruction(Operation.ConstructVariant(id, 0usize, alloc.vec.from_array([0usize])), span)
        ])
        let yes_types = alloc.vec.from_array([if wrong_edge { payload } else { DataType.Scalar(Scalar.U32) }])
        let no_types = if wrong_edge { alloc.vec.from_array([payload]) } else { List<DataType>() }
        let blocks = alloc.vec.from_array([
            Block(List<DataType>(), take instructions,
                Terminator.BranchVariant(id, 0usize, 1usize, Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span),
            Block(take yes_types, List<Instruction>(), Terminator.Abort, span),
            Block(take no_types, List<Instruction>(), Terminator.Abort, span)
        ])
        let functions = alloc.vec.from_array([Function(List<DataType>(), payload, take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())])
        let failure(error) = capture verify(Program(alloc.vec.from_array([Module(take functions, List<Product?>(), take enums)]), none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
            core.panic.panic("verifier admitted a forged payload argument")
        }
        let Violation.EdgeArguments = error.violation else { core.panic.panic("incorrect variant-edge diagnostic") }
    }
}

@test
fn typed_failure_pointer_success(): Unit {
    let span = Span(1, 2, 3)
    let pointer = DataType.Pointer(mettle_types.ThinPointer(mettle_types.PointerAccess.Mut, mettle_types.Pointee.Scalar(Scalar.U8)))
    for error_type in [DataType.Scalar(Scalar.U8), pointer] {
        let instructions = alloc.vec.from_array([Instruction(Operation.Parameter(0usize), span)])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(0usize), span)])
        let functions = alloc.vec.from_array([Function(alloc.vec.from_array([pointer]), pointer, take blocks,
            span, InlineHint.Default, false, false, none, present(error_type), none, List<OwnedRoot>())])
        let modules = alloc.vec.from_array([Module(take functions, List<Product?>(), List<Enumeration?>())])
        let result = capture verify(Program(take modules, none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>()))
        if error_type.is(pointer) {
            let failure(error) = take result else { core.panic.panic("verifier admitted a pointer error") }
            let Violation.Effect = error.violation else { core.panic.panic("incorrect pointer error diagnostic") }
        } else {
            let _ = (take result).or_panic()
        }
    }
}

@test
fn reject_forged_typed_failures(): Unit {
    let span = Span(1, 2, 3)
    let target = FunctionId(0usize, 1usize)
    let result = DataType.Scalar(Scalar.I32)
    let declared = ProductId(0usize, 0usize)
    let distinct = ProductId(0usize, 1usize)
    for fault in 0u32..4u32 {
        var caller_blocks = List<Block>()
        if fault == 0u32 {
            let instructions = alloc.vec.from_array([Instruction(Operation.Call(target, List<usize>()), span)])
            caller_blocks.push(Block(List<DataType>(), take instructions, Terminator.Return(0usize), span))
        } else {
            let edge = Edge(1usize, List<usize>())
            caller_blocks.push(Block(List<DataType>(), List<Instruction>(),
                Terminator.Invoke(InvokeTarget.Direct(target), List<usize>(), present(take edge), Edge(2usize, List<usize>()), span), span))
            caller_blocks.push(Block(alloc.vec.from_array([result]), List<Instruction>(), Terminator.Return(0usize), span))
            let error_type = DataType.Product(if fault == 1u32 { distinct } else { declared })
            let instructions = if fault == 3u32 {
                alloc.vec.from_array([Instruction(Operation.Construct(distinct, List<usize>()), span)])
            } else { List<Instruction>() }
            caller_blocks.push(Block(alloc.vec.from_array([error_type]), take instructions,
                Terminator.Raise(if fault == 3u32 { 1usize } else { 0usize }), span))
        }
        let outer = DataType.Product(if fault == 2u32 { distinct } else { declared })
        let callee_blocks = alloc.vec.from_array([Block(List<DataType>(),
            alloc.vec.from_array([Instruction(Operation.Construct(declared, List<usize>()), span)]),
            Terminator.Raise(0usize), span)])
        let functions = alloc.vec.from_array([
            Function(List<DataType>(), result, take caller_blocks, span, InlineHint.Default, false, false, none, present(outer), none, List<OwnedRoot>()),
            Function(List<DataType>(), result, take callee_blocks, span, InlineHint.Default, false, false, none, present(DataType.Product(declared)), none, List<OwnedRoot>())
        ])
        let products = alloc.vec.from_array([present(Product(List<DataType>(), span, false, none, true, none)), present(Product(List<DataType>(), span, false, none, true, none))])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let failure(error) = capture verify(Program(take modules, none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
            core.panic.panic("verifier admitted a forged typed failure operation")
        }
        match (fault, error.violation) {
            (0u32, Violation.CallTarget) | (1u32, Violation.EdgeArguments) | (2u32 | 3u32, Violation.Effect) => {},
            _ => core.panic.panic("incorrect typed failure diagnostic")
        }
    }
}

@test
fn reject_forged_outcome_payloads(): Unit {
    let span = Span(1, 2, 3)
    let packet = ProductId(0usize, 0usize)
    let other = ProductId(0usize, 1usize)
    let scalar = DataType.Scalar(Scalar.I32)
    let outcome = OutcomeType(EffectPayload.Product(packet), EffectPayload.Product(other))
    for wrong_constructor in [false, true] {
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Construct(if wrong_constructor { other } else { packet }, List<usize>()), span),
            Instruction(Operation.ConstructOutcome(outcome, false, 0usize), span)
        ])
        let blocks = alloc.vec.from_array([
            Block(List<DataType>(), take instructions,
                Terminator.SwitchOutcome(outcome, 1usize, Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span),
            Block(alloc.vec.from_array([DataType.Product(other)]), alloc.vec.from_array([
                Instruction(Operation.Integer(Scalar.I32, 0u128), span)
            ]), Terminator.Return(1usize), span),
            Block(alloc.vec.from_array([DataType.Product(other)]), alloc.vec.from_array([
                Instruction(Operation.Integer(Scalar.I32, 1u128), span)
            ]), Terminator.Return(1usize), span)
        ])
        let functions = alloc.vec.from_array([
            Function(List<DataType>(), scalar, take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        ])
        let products = alloc.vec.from_array([present(Product(List<DataType>(), span, false, none, true, none)), present(Product(List<DataType>(), span, false, none, true, none))])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let failure(error) = capture verify(Program(take modules, none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
            core.panic.panic("verifier admitted an invalid Outcome payload")
        }
        match (wrong_constructor, error.violation) {
            (true, Violation.Operand) | (false, Violation.EdgeArguments) => {},
            _ => core.panic.panic("incorrect Outcome payload diagnostic")
        }
    }
}

@test
fn owned_outcome_switch_initializes_only_the_selected_destination(): Unit {
    let span = Span(1, 2, 3)
    let id = ProductId(0usize, 0usize)
    let owner = DataType.Product(id)
    let scalar = DataType.Scalar(Scalar.I32)
    let outcome = OutcomeType(EffectPayload.Product(id), EffectPayload.Scalar(Scalar.I32))
    for mode in [0u8, 1u8, 2u8] {
        let destination = if mode == 1u8 { 1usize } else { 0usize }
        let blocks = alloc.vec.from_array([
            Block(List<DataType>(), alloc.vec.from_array([
                Instruction(if mode == 2u8 { Operation.Construct(id, List<usize>()) } else { Operation.Unit }, span),
                Instruction(if mode == 2u8 { Operation.InitOwned(0usize, 0usize) } else { Operation.Unit }, span),
                Instruction(Operation.Construct(id, List<usize>()), span),
                Instruction(Operation.ConstructOutcome(outcome, false, 2usize), span),
                Instruction(Operation.InitOwned(1usize, 3usize), span)
            ]), Terminator.SwitchOwnedOutcome(outcome, 1usize, present(destination), none,
                Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span),
            Block(List<DataType>(), alloc.vec.from_array([
                Instruction(Operation.DropOwned(0usize), span),
                Instruction(Operation.Integer(Scalar.I32, 7u128), span)
            ]), Terminator.Return(1usize), span),
            Block(alloc.vec.from_array([scalar]), List<Instruction>(), Terminator.Return(0usize), span)
        ])
        let roots = alloc.vec.from_array([OwnedRoot(owner, none), OwnedRoot(DataType.Outcome(outcome), none)])
        let functions = alloc.vec.from_array([
            Function(List<DataType>(), scalar, take blocks, span, InlineHint.Default, false, false, none, none, none, take roots)
        ])
        let products = alloc.vec.from_array([present(Product(List<DataType>(), span, false, none, false, none))])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let result = capture verify(Program(take modules, none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>()))
        match take result {
            success(_) if mode == 0u8 => {},
            failure(error) if mode != 0u8 => match error.violation {
                Violation.Ownership => {},
                _ => core.panic.panic("incorrect owned Outcome diagnostic")
            },
            _ => core.panic.panic("owned Outcome switch admitted the wrong root state")
        }
    }
}

@test
fn owned_invoke_requires_a_vacant_result_root(): Unit {
    let span = Span(1, 2, 3)
    let id = ProductId(0usize, 0usize)
    let owner = DataType.Product(id)
    let scalar = DataType.Scalar(Scalar.I32)
    let target = FunctionId(0usize, 1usize)
    for mode in [0u8, 1u8, 2u8] {
        var caller_code = List<Instruction>()
        if mode == 2u8 {
            caller_code.push(Instruction(Operation.Construct(id, List<usize>()), span))
            caller_code.push(Instruction(Operation.InitOwned(0usize, 0usize), span))
        }
        let invoke = if mode == 1u8 { InvokeTarget.Direct(target) } else { InvokeTarget.DirectOwned(target, none, present(0usize)) }
        let caller = alloc.vec.from_array([
            Block(List<DataType>(), take caller_code, Terminator.Invoke(invoke, List<usize>(),
                present(Edge(1usize, List<usize>())), Edge(2usize, List<usize>()), span), span),
            Block(alloc.vec.from_array([scalar]), List<Instruction>(), Terminator.Return(0usize), span),
            Block(List<DataType>(), alloc.vec.from_array([Instruction(Operation.MoveOwned(0usize), span)]),
                Terminator.Raise(0usize), span)
        ])
        let callee = alloc.vec.from_array([Block(List<DataType>(),
            alloc.vec.from_array([Instruction(Operation.Construct(id, List<usize>()), span)]), Terminator.Raise(0usize), span)])
        let functions = alloc.vec.from_array([
            Function(List<DataType>(), scalar, take caller, span, InlineHint.Default, false, false, none, present(owner), none,
                alloc.vec.from_array([OwnedRoot(owner, none)])),
            Function(List<DataType>(), scalar, take callee, span, InlineHint.Default, false, false, none, present(owner), none, List<OwnedRoot>())
        ])
        let products = alloc.vec.from_array([present(Product(List<DataType>(), span, false, none, false, none))])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let result = capture verify(Program(take modules, none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>()))
        match take result {
            success(_) if mode == 0u8 => {},
            failure(error) if mode != 0u8 => match error.violation {
                Violation.Ownership => {},
                _ => core.panic.panic("incorrect owned invoke diagnostic")
            },
            _ => core.panic.panic("owned invoke admitted the wrong root state")
        }
    }
}

@test
fn reject_slice_index_with_wrong_nominal_element(): Unit {
    let span = Span(1, 2, 3)
    let element = ProductId(0usize, 0usize)
    let other = DataType.Product(ProductId(0usize, 1usize))
    let fields = DataType.Scalar(Scalar.I32)
    let products = alloc.vec.from_array([
        present(Product(alloc.vec.from_array([fields]), span, false, none, true, none)),
        present(Product(alloc.vec.from_array([fields]), span, false, none, true, none))
    ])
    let instructions = alloc.vec.from_array([
        Instruction(Operation.Parameter(0usize), span),
        Instruction(Operation.Integer(Scalar.Usize, 0u128), span),
        Instruction(Operation.SliceIndex(0usize, 1usize, Scalar.Usize, other, false), span)
    ])
    let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(2usize), span)])
    let functions = alloc.vec.from_array([
        Function(alloc.vec.from_array([DataType.BorrowedProducts(element)]), other, take blocks,
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
    ])
    let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
    let failure(error) = capture verify(Program(take modules, none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
        core.panic.panic("verifier admitted a different nominal slice element")
    }
    let Violation.Operand = error.violation else { core.panic.panic("incorrect slice element diagnostic") }
}

@test
fn reject_forged_array_call_arguments(): Unit {
    let span = Span(1, 2, 3)
    let scalar = DataType.Scalar(Scalar.I32)
    for oversized in [false, true] {
        var products = List<Product?>()
        products.push(present(Product(alloc.vec.from_array([DataType.Scalar(Scalar.U64)]), span, false, none, true, none)))
        let count = if oversized { 60usize } else { 2usize }
        for index in 1usize..count {
            let child = DataType.Product(ProductId(0usize, index - 1usize))
            let fields = if oversized { alloc.vec.from_array([child, child]) }
                else { alloc.vec.from_array([DataType.Scalar(Scalar.U64)]) }
            products.push(present(Product(take fields, span, false, none, true, none)))
        }
        let element = ProductId(0usize, count - 1usize)
        let supplied = if oversized { element } else { ProductId(0usize, 0usize) }
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.CallWithArrays(FunctionId(0usize, 1usize), List<usize>(),
                alloc.vec.from_array([ArrayArgument(0usize, element, alloc.vec.from_array([0usize, 0usize]))])), span)
        ])
        let caller = Function(alloc.vec.from_array([DataType.Product(supplied)]), scalar,
            alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(1usize), span)]),
            span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let callee = Function(alloc.vec.from_array([DataType.BorrowedProducts(element)]), scalar,
            alloc.vec.from_array([Block(List<DataType>(), alloc.vec.from_array([Instruction(Operation.Integer(Scalar.I32, 0u128), span)]),
                Terminator.Return(0usize), span)]), span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        let modules = alloc.vec.from_array([
            Module(alloc.vec.from_array([take caller, take callee]), take products, List<Enumeration?>())
        ])
        let failure(error) = capture verify(Program(take modules, none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
            core.panic.panic("verifier admitted invalid call-scoped array storage")
        }
        match (oversized, error.violation) {
            (true, Violation.Product) | (false, Violation.ArgumentType) => {},
            _ => core.panic.panic("incorrect call-scoped array diagnostic")
        }
    }
}

@test
fn reject_forged_optional_payloads(): Unit {
    let span = Span(1, 2, 3)
    let integer = DataType.Scalar(Scalar.Usize)
    let payload = CopyPayload.Scalar(Scalar.Usize)
    for wrong_constructor in [false, true] {
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.I32, 1u128), span),
            Instruction(Operation.ConstructOptional(payload, if wrong_constructor { present(0usize) } else { none }), span)
        ])
        let blocks = alloc.vec.from_array([
            Block(List<DataType>(), take instructions,
                Terminator.SwitchOptional(payload, 1usize, Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span),
            Block(alloc.vec.from_array([integer]), List<Instruction>(), Terminator.Return(0usize), span),
            Block(alloc.vec.from_array([integer]), List<Instruction>(), Terminator.Return(0usize), span)
        ])
        let functions = alloc.vec.from_array([
            Function(List<DataType>(), integer, take blocks, span, InlineHint.Default, false, false, none, none, none, List<OwnedRoot>())
        ])
        let modules = alloc.vec.from_array([Module(take functions, List<Product?>(), List<Enumeration?>())])
        let failure(error) = capture verify(Program(take modules, none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
            core.panic.panic("verifier admitted an invalid optional payload")
        }

        match (wrong_constructor, error.violation) {
            (true, Violation.Operand) | (false, Violation.EdgeArguments) => {},
            _ => core.panic.panic("incorrect optional payload diagnostic")
        }
    }
}

@test
fn optional_cell_requires_an_owned_replacement_and_exposes_only_a_read_payload(): Unit throws InvalidIr {
    let span = Span(1, 2, 3)
    let id = ProductId(0usize, 0usize)
    let payload = CopyPayload.Product(id)
    let scalar = DataType.Scalar(Scalar.I32)
    for mode in 0u32..3u32 {
        var instructions = alloc.vec.from_array([
            Instruction(Operation.StaticAddress(StaticId(0usize)), span),
            Instruction(Operation.ProjectOptionalCell(0usize), span),
            Instruction(Operation.ConstructOptional(payload, none), span),
            Instruction(Operation.InitOwned(0usize, 2usize), span),
            Instruction(Operation.ReplaceOptionalCell(id, 1usize, 0usize), span)
        ])
        if mode == 1u32 { instructions.push(Instruction(Operation.ReplaceOptionalCell(id, 1usize, 0usize), span)) }
        let address = if mode == 2u32 { DataType.ProductPlace(id) } else { DataType.ReadProductPlace(id) }
        let blocks = alloc.vec.from_array([
            Block(List<DataType>(), take instructions,
                Terminator.BranchOptionalCell(id, 1usize, Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span),
            Block(alloc.vec.from_array([address]), alloc.vec.from_array([
                Instruction(Operation.ProjectStorage(id, 0usize, 0usize), span),
                Instruction(Operation.LoadStorage(1usize), span)
            ]), Terminator.Return(2usize), span),
            Block(List<DataType>(), alloc.vec.from_array([Instruction(Operation.Integer(Scalar.I32, 42u128), span)]),
                Terminator.Return(0usize), span)
        ])
        let owner = OwnedRoot(DataType.Optional(payload), none)
        let functions = alloc.vec.from_array([Function(List<DataType>(), scalar, take blocks, span, InlineHint.Default,
            false, false, none, none, none, alloc.vec.from_array([owner]))])
        let products = alloc.vec.from_array([present(Product(alloc.vec.from_array([scalar]), span, false, none, false, none))])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let statics = alloc.vec.from_array([StaticStorage(mettle_types.StaticInitializer.EmptyOptionalCell(id), span)])
        let result = capture verify(Program(take modules, none, List<CallableSignature>(), List<StaticArray>(), take statics))
        match take result {
            success(_) => { if mode != 0u32 { core.panic.panic("verifier admitted an invalid optional cell program") } },
            failure(error) => {
                match (mode, error.violation) {
                    (1u32, Violation.Ownership) | (2u32, Violation.EdgeArguments) => {},
                    _ => throw error
                }
            }
        }
    }
}

@test
fn optional_cell_return_requires_the_declared_source_on_every_edge(): Unit throws InvalidIr {
    let span = Span(1, 2, 3)
    let id = ProductId(0usize, 0usize)
    let address = DataType.ReadOptionalCell(id)
    let result_type = DataType.ReadProductPlace(id)
    let scalar = DataType.Scalar(Scalar.I32)
    for source in [0usize, 1usize] {
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Parameter(0usize), span),
            Instruction(Operation.ProjectOptionalCell(0usize), span)
        ])
        let blocks = alloc.vec.from_array([
            Block(List<DataType>(), take instructions,
                Terminator.BranchOptionalCell(id, 1usize, Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span),
            Block(alloc.vec.from_array([result_type]), alloc.vec.from_array([Instruction(Operation.Parameter(2usize), span)]),
                Terminator.Branch(1usize, Edge(4usize, alloc.vec.from_array([0usize])), Edge(3usize, List<usize>())), span),
            Block(List<DataType>(), List<Instruction>(), Terminator.Abort, span),
            Block(List<DataType>(), alloc.vec.from_array([
                Instruction(Operation.Parameter(source), span),
                Instruction(Operation.ProjectOptionalCell(0usize), span)
            ]), Terminator.BranchOptionalCell(id, 1usize, Edge(4usize, List<usize>()), Edge(2usize, List<usize>())), span),
            Block(alloc.vec.from_array([result_type]), List<Instruction>(), Terminator.Return(0usize), span)
        ])
        let parameters = alloc.vec.from_array([address, address, DataType.Scalar(Scalar.Bool)])
        let functions = alloc.vec.from_array([Function(take parameters, result_type, take blocks, span, InlineHint.Default,
            false, false, none, none, present(0usize), List<OwnedRoot>())])
        let products = alloc.vec.from_array([present(Product(alloc.vec.from_array([scalar]), span, false, none, false, none))])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let result = capture verify(Program(take modules, none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>()))
        match take result {
            success(_) => { if source != 0usize { core.panic.panic("verifier accepted a cell payload borrowed from the wrong parameter") } },
            failure(error) => {
                if source == 0usize { throw error }
                if let Violation.Return = error.violation {} else { throw error }
            }
        }
    }
}

@test
fn owned_optional_only_initializes_present_payload(): Unit {
    let span = Span(1, 2, 3)
    let id = ProductId(0usize, 0usize)
    let payload = CopyPayload.Product(id)
    let optional = DataType.Optional(payload)
    for read_absent in [false, true] {
        let blocks = alloc.vec.from_array([
            Block(List<DataType>(), List<Instruction>(),
                Terminator.SwitchOwnedOptional(payload, 0usize, 1usize, Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span),
            Block(List<DataType>(), alloc.vec.from_array([
                Instruction(Operation.MoveOwned(1usize), span),
                Instruction(Operation.ConstructOptional(payload, present(0usize)), span),
            ]), Terminator.Return(1usize), span),
            Block(List<DataType>(), alloc.vec.from_array([
                Instruction(if read_absent { Operation.MoveOwned(1usize) } else { Operation.Unit }, span),
                Instruction(Operation.ConstructOptional(payload, none), span)
            ]), Terminator.Return(1usize), span)
        ])
        let roots = alloc.vec.from_array([OwnedRoot(optional, present(0usize)), OwnedRoot(payload.value_type(), none)])
        let functions = alloc.vec.from_array([
            Function(alloc.vec.from_array([optional]), optional, take blocks, span, InlineHint.Default, false,
                false, none, none, none, take roots)
        ])
        let products = alloc.vec.from_array([present(Product(List<DataType>(), span, false, none, false, none))])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let result = capture verify(Program(take modules, none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>()))
        match take result {
            success(_) if !read_absent => {},
            failure(error) if read_absent => {
                let Violation.Ownership = error.violation else { core.panic.panic("incorrect owned Optional diagnostic") }
            },
            _ => core.panic.panic("owned Optional switch admitted the wrong root state")
        }
    }
}

@test
fn black_box_consumes_owned_operand(): Unit throws InvalidIr {
    let span = Span(1, 2, 3)
    let id = ProductId(0usize, 0usize)
    let scalar = DataType.Scalar(Scalar.I32)
    let owner = DataType.Product(id)
    for returned in [1usize, 2usize] {
        let instructions = alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.I32, 42u128), span),
            Instruction(Operation.Construct(id, alloc.vec.from_array([0usize])), span),
            Instruction(Operation.BlackBox(owner, 1usize), span)
        ])
        let blocks = alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(returned), span)])
        let functions = alloc.vec.from_array([Function(List<DataType>(), owner, take blocks, span, InlineHint.Default,
            false, false, none, none, none, List<OwnedRoot>())])
        let products = alloc.vec.from_array([present(Product(alloc.vec.from_array([scalar]), span, false, none, false, none))])
        let modules = alloc.vec.from_array([Module(take functions, take products, List<Enumeration?>())])
        let result = capture verify(Program(take modules, none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>()))
        match take result {
            success(_) => { if returned == 1usize { core.panic.panic("black box allowed the moved operand to be returned") } },
            failure(error) => {
                if returned != 1usize { throw error }
                if let Violation.Ownership = error.violation {} else { throw error }
            }
        }
    }
}

@test
fn reject_recursive_optional_product_storage(): Unit {
    let span = Span(1, 2, 3)
    let first = ProductId(0usize, 0usize)
    let second = ProductId(0usize, 1usize)
    let products = alloc.vec.from_array([
        present(Product(alloc.vec.from_array([DataType.Optional(CopyPayload.Product(second))]), span, false, none, true, none)),
        present(Product(alloc.vec.from_array([DataType.Product(first)]), span, false, none, true, none))
    ])
    let modules = alloc.vec.from_array([Module(List<Function>(), take products, List<Enumeration?>())])
    let failure(error) = capture verify(Program(take modules, none, List<mettle_types.CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
        core.panic.panic("verifier admitted a cycle through an optional payload")
    }
    let Violation.Product = error.violation else { core.panic.panic("incorrect optional product cycle diagnostic") }
}

@test
fn owned_join_requires_cleanup_and_definite_initialization(): Unit {
    let span = Span(0, 0, 0)
    let id = ProductId(0usize, 0usize)
    for mode in [0u8, 1u8, 2u8] {
        let entry = Block(List<DataType>(), alloc.vec.from_array([Instruction(Operation.Boolean(true), span)]),
            Terminator.Branch(0usize, Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span)
        let live = Block(List<DataType>(), alloc.vec.from_array([
            Instruction(Operation.Construct(id, List<usize>()), span), Instruction(Operation.InitOwned(0usize, 0usize), span)
        ]), Terminator.Jump(Edge(3usize, List<usize>())), span)
        let dead = Block(List<DataType>(), List<Instruction>(), Terminator.Jump(Edge(3usize, List<usize>())), span)
        var ending = List<Instruction>()
        if mode == 0u8 { ending.push(Instruction(Operation.DropOwned(0usize), span)) }
        if mode == 1u8 { ending.push(Instruction(Operation.BorrowOwned(0usize, false), span)) }
        let result = ending.len()
        ending.push(Instruction(Operation.Unit, span))
        let join = Block(List<DataType>(), take ending, Terminator.Return(result), span)
        let body = Function(List<DataType>(), DataType.Scalar(Scalar.Unit),
            alloc.vec.from_array([take entry, take live, take dead, take join]), span,
            InlineHint.Default, false, false, none, none, none, alloc.vec.from_array([OwnedRoot(DataType.Product(id), none)]))
        let products = alloc.vec.from_array([present(Product(List<DataType>(), span, false, none, false, none))])
        let program = Program(alloc.vec.from_array([Module(alloc.vec.from_array([take body]), take products,
            List<Enumeration?>())]), none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>())
        match take capture verify(take program) {
            success(_) => assert(mode == 0u8, "owned root accepted without definite initialization or cleanup"),
            failure(error) => {
                let Violation.Ownership = error.violation else { core.panic.panic("wrong ownership diagnostic") }
                assert(mode != 0u8, "conditional drop must accept a maybe-initialized root")
            },
        }
    }
}

@test
fn reject_copies_into_temporary_arrays_and_stale_owned_views(): Unit {
    let span = Span(0, 0, 0)
    let id = ProductId(0usize, 0usize)
    for array in [true, false] {
        var instructions = alloc.vec.from_array([Instruction(Operation.Integer(Scalar.I32, 7u128), span),
            Instruction(Operation.Construct(id, alloc.vec.from_array([0usize])), span)])
        if array {
            instructions.push(Instruction(Operation.StackSlice(0u32, id, alloc.vec.from_array([1usize])), span))
        } else {
            instructions.push(Instruction(Operation.InitOwned(0usize, 1usize), span))
            instructions.push(Instruction(Operation.BorrowOwned(0usize, false), span))
            instructions.push(Instruction(Operation.DropOwned(0usize), span))
            instructions.push(Instruction(Operation.Construct(id, alloc.vec.from_array([0usize])), span))
            instructions.push(Instruction(Operation.InitOwned(0usize, 5usize), span))
            instructions.push(Instruction(Operation.ProjectStorage(id, 0usize, 3usize), span))
            instructions.push(Instruction(Operation.DropOwned(0usize), span))
        }
        let result = instructions.len()
        instructions.push(Instruction(Operation.Unit, span))
        let body = Function(List<DataType>(), DataType.Scalar(Scalar.Unit),
            alloc.vec.from_array([Block(List<DataType>(), take instructions, Terminator.Return(result), span)]),
            span, InlineHint.Default, false, false, none, none, none, alloc.vec.from_array([OwnedRoot(DataType.Product(id), none)]))
        let products = alloc.vec.from_array([present(Product(alloc.vec.from_array([DataType.Scalar(Scalar.I32)]),
            span, false, none, false, none))])
        let module_ir = Module(alloc.vec.from_array([take body]), take products, List<Enumeration?>())
        let failure(error) = capture verify(Program(alloc.vec.from_array([take module_ir]), none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>())) else {
            core.panic.panic("verifier admitted an untracked owner or a stale borrow")
        }
        let Violation.Ownership = error.violation else { core.panic.panic("wrong ownership diagnostic") }
    }
}

@test
fn owned_variant_moves_nested_payload_and_rejects_reuse(): Unit {
    let span = Span(0, 0, 0)
    let owner = EnumId(0usize, 0usize)
    let child = ProductId(0usize, 0usize)
    let unit = DataType.Scalar(Scalar.Unit)
    for mode in [0u8, 1u8, 2u8] {
        let held = DataType.Enumeration(owner)
        let payload = if mode == 2u8 { DataType.Optional(CopyPayload.Enumeration(EnumId(0usize, 1usize))) }
            else { DataType.Product(child) }
        var tags = Set<u128>()
        let _ = tags.insert(0u128)
        let copyable = mode == 2u8
        let variants = alloc.vec.from_array([VariantFields(1usize, alloc.vec.from_array([payload]))])
        var nested_tags = Set<u128>()
        let _ = nested_tags.insert(0u128)
        let nested = if mode == 2u8 { present(Enumeration(EnumRepresentation.Native, take nested_tags,
            alloc.vec.from_array([VariantFields(1usize, alloc.vec.from_array([held]))]), true, span)) } else { none }
        let enums = alloc.vec.from_array([present(Enumeration(EnumRepresentation.Native, take tags, take variants, copyable, span)),
            take nested])
        var code = alloc.vec.from_array([
            Instruction(Operation.Construct(child, List<usize>()), span),
            Instruction(Operation.ConstructVariant(owner, 0usize, alloc.vec.from_array([0usize])), span),
            Instruction(Operation.InitOwned(0usize, 1usize), span)
        ])
        if mode == 1u8 { code.push(Instruction(Operation.ConstructVariant(owner, 0usize, alloc.vec.from_array([0usize])), span)) }
        code.push(Instruction(Operation.DropOwned(0usize), span))
        let result = code.len()
        code.push(Instruction(Operation.Unit, span))
        let function = Function(List<DataType>(), unit,
            alloc.vec.from_array([Block(List<DataType>(), take code, Terminator.Return(result), span)]),
            span, InlineHint.Default, false, false, none, none, none, alloc.vec.from_array([OwnedRoot(held, none)]))
        let products = alloc.vec.from_array([present(Product(List<DataType>(), span, false, none, false, none))])
        let program = Program(alloc.vec.from_array([Module(alloc.vec.from_array([take function]), take products, take enums)]),
            none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>())
        match take capture verify(take program) {
            success(_) => assert(mode == 0u8, "admitted repeated transfer or recursive payload layout"),
            failure(error) => {
                let expected = match error.violation {
                    Violation.Ownership => mode == 1u8,
                    Violation.Enumeration => mode == 2u8,
                    _ => false,
                }
                assert(expected, "unexpected enum verification failure")
            },
        }
    }
}

@test
fn read_variant_payload_cannot_outlive_its_root(): Unit {
    let span = Span(0, 0, 0)
    let scalar = DataType.Scalar(Scalar.I32)
    let leaf = ProductId(0usize, 0usize)
    let wrapper = ProductId(0usize, 1usize)
    let id = EnumId(0usize, 0usize)
    let ty = DataType.Enumeration(id)
    for stale in [false, true] {
        let products = alloc.vec.from_array([
            present(Product(alloc.vec.from_array([scalar]), span, false, none, false, none)),
            present(Product(alloc.vec.from_array([ty]), span, false, none, false, none))
        ])
        var tags = Set<u128>()
        let _ = tags.insert(0u128)
        let enums = alloc.vec.from_array([present(Enumeration(EnumRepresentation.Native, take tags,
            alloc.vec.from_array([VariantFields(1usize, alloc.vec.from_array([DataType.Product(leaf)]))]), false, span))])
        let entry = Block(List<DataType>(), alloc.vec.from_array([
            Instruction(Operation.Integer(Scalar.I32, 42u128), span),
            Instruction(Operation.Construct(leaf, alloc.vec.from_array([0usize])), span),
            Instruction(Operation.ConstructVariant(id, 0usize, alloc.vec.from_array([1usize])), span),
            Instruction(Operation.Construct(wrapper, alloc.vec.from_array([2usize])), span),
            Instruction(Operation.InitOwned(0usize, 3usize), span),
            Instruction(Operation.BorrowOwned(0usize, false), span),
            Instruction(Operation.ProjectStorage(wrapper, 0usize, 5usize), span),
        ]), Terminator.BranchReadVariant(id, 0usize, 6usize,
            Edge(1usize, List<usize>()), Edge(2usize, List<usize>())), span)
        let loan = DataType.ReadProductPlace(leaf)
        let relay = if stale { alloc.vec.from_array([
            Instruction(Operation.DropOwned(0usize), span),
            Instruction(Operation.Integer(Scalar.I32, 0u128), span),
            Instruction(Operation.Construct(leaf, alloc.vec.from_array([2usize])), span),
            Instruction(Operation.ConstructVariant(id, 0usize, alloc.vec.from_array([3usize])), span),
            Instruction(Operation.Construct(wrapper, alloc.vec.from_array([4usize])), span),
            Instruction(Operation.InitOwned(0usize, 5usize), span),
        ]) } else { List<Instruction>() }
        let projected = Block(alloc.vec.from_array([loan]), take relay,
            Terminator.Jump(Edge(3usize, alloc.vec.from_array([0usize]))), span)
        var body = List<Instruction>()
        body.push(Instruction(Operation.ProjectStorage(leaf, 0usize, 0usize), span))
        let field = body.len()
        body.push(Instruction(Operation.LoadStorage(field), span))
        body.push(Instruction(Operation.DropOwned(0usize), span))
        let arm = Block(alloc.vec.from_array([DataType.ReadProductPlace(leaf)]), take body, Terminator.Return(field + 1usize), span)
        let fallback = Block(List<DataType>(), alloc.vec.from_array([
            Instruction(Operation.DropOwned(0usize), span), Instruction(Operation.Integer(Scalar.I32, 0u128), span)
        ]), Terminator.Return(1usize), span)
        let function = Function(List<DataType>(), scalar, alloc.vec.from_array([take entry, take projected, take fallback, take arm]), span,
            InlineHint.Default, false, false, none, none, none, alloc.vec.from_array([OwnedRoot(DataType.Product(wrapper), none)]))
        let program = Program(alloc.vec.from_array([Module(alloc.vec.from_array([take function]), take products, take enums)]),
            none, List<CallableSignature>(), List<StaticArray>(), List<StaticStorage>())
        match take capture verify(take program) {
            success(_) => assert(!stale, "admitted payload access after dropping its root"),
            failure(error) => {
                let Violation.Ownership = error.violation else { core.panic.panic("unexpected read projection violation") }
                assert(stale, "rejected a live read projection")
            },
        }
    }
}
