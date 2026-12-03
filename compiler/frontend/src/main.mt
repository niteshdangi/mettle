import alloc.hash_map.{ Map, Set }
import alloc.string.String
import alloc.vec.{ List, with_capacity }
import alloc.vec_deque
import alloc.vec_deque.Deque
import core.iter.Iterator
import core.text.{ FromStr, Text, from_utf8_unchecked }
import mettle_foundation.{ Diagnostics, Phase, Span }
import mettle_syntax.{ IndexRange, Kind, NodeId, NodeKind, Parsed, SyntaxNode, byte_string_length, character_value }
import mettle_syntax.macros.{ Expansion, ExpansionError, Edit, Origin, invocations }
import mettle_types.{ CallableSignature, CSymbol, DataType, EffectPayload, EnumId, EnumRepresentation, FieldType, InlineHint, ObjectLayout, OutcomeType, Pointee, PointerAccess, ProductId, ProductLayout, Scalar, SliceBacking, SliceElement }
import mettle_types.TypeIdentity

module cfg;
module interfaces;
module constants;
pub module assembly;

pub copy enum CheckPhase { Feature, Lex, Name, Type, Signature, Attribute, Macro, Constant, Parse, Limit, Unsafe, Ownership, Effects, Region }

pub copy type CheckError {
    pub phase: CheckPhase
    pub span: Span
    pub message: read Text from static
}

pub type Function {
    pub declaration: NodeId
    pub body: NodeId
    pub result: DataType
    pub parameters: List<DataType>
    pub exported: bool
    pub local_count: usize
    pub inline_hint: InlineHint
    pub unsafe_call: bool
    pub track_caller: bool
    pub c_symbol: CSymbol?
    pub error: DataType?
    pub defaults: DefaultArguments?
    pub result_source: usize?
    pub format_parameters: List<usize>
}

extend Function {
    pub fn is_c_import(): bool { self.c_symbol.is_present() && self.body.index == self.declaration.index }
}

pub copy type DefaultArguments { pub first_parameter: usize; pub first_helper: usize }

copy enum InherentOwner { Product(ProductId), Enumeration(EnumId) }
copy type MethodReceiver { owner: InherentOwner; annotation: NodeId?; access: interfaces.Receiver }

type FunctionHeader {
    declaration: NodeId
    body: NodeId
    result: NodeId
    parameters: List<NodeId>
    visibility: ModuleVisibility
    inline_hint: InlineHint
    unsafe_call: bool
    track_caller: bool
    c_symbol: CSymbol?
    generics: GenericSignature?
    error: NodeId?
    method_receiver: MethodReceiver?
    region_binder: NodeId?
    constructor: ProductId?
}

pub copy type FunctionId { pub module_index: usize; pub index: usize }

copy type FunctionDeclaration { module_index: usize; index: usize }
copy enum GenericPayload { Concrete(EffectPayload), Parameter(usize) }

extend GenericPayload {
    fn is(other: GenericPayload): bool {
        match (self, other) {
            (GenericPayload.Parameter(a), GenericPayload.Parameter(b)) => a == b,
            (GenericPayload.Concrete(a), GenericPayload.Concrete(b)) => a.value_type().is(b.value_type()),
            _ => false
        }
    }
}

copy enum CallbackOutput { Parameter(usize), Scalar(Scalar), Deferred(NodeId) }
copy type CallbackBound { inputs: NodeId; output: CallbackOutput; taking: bool; mutable: bool }

copy enum GenericType {
    Scalar(Scalar), Parameter(usize), ReadInterface(interfaces.InterfaceId), ReadProduct(ProductId), Product(ProductId),
    DeferredResult(NodeId), TupleResult(NodeId), DependentProduct(ProductId, usize), CopyProductParameter(ProductId, usize), StaticText, Bytes, ReadParameter(usize), Enumeration(EnumId),
    DeferredOutcome(usize, NodeId), Outcome(usize, EffectPayload), CapturedOutcome(GenericPayload, GenericPayload), ReadSliceParameter(usize, usize),
    DeferredParameter(NodeId, bool), DeferredMutParameter(NodeId), MutProduct(ProductId), MutScalar(Scalar), MutParameter(usize), ReadByteProduct(ProductId),
    DeferredFormatParameter(NodeId, Span), FormatMessage(ProductId),
    RefCell(usize), OptionalRefCell(usize, usize), RefCellParameter(usize, usize), ReadRefCell(usize, usize),
    Pointer(mettle_types.ThinPointer), ByteSlicePointer(PointerAccess), PointerParameter(PointerAccess, usize),
    DirectCallback(usize, CallbackBound)
}
copy enum GenericArgument { Named(Pointee), Text, Slice(Pointee), Optional(Pointee), DirectCallback(FunctionId) }

extend GenericArgument {
    fn identity(): TypeIdentity? {
        match self {
            GenericArgument.Named(ty) => present(TypeIdentity.Named(ty)),
            GenericArgument.Text => present(TypeIdentity.Text),
            GenericArgument.Slice(ty) => present(TypeIdentity.Slice(ty)),
            GenericArgument.Optional(_) | GenericArgument.DirectCallback(_) => none
        }
    }

    fn key(): (usize, usize, usize) {
        if let GenericArgument.Optional(ty) = self { return ty.identity_key(7usize) }
        if let GenericArgument.DirectCallback(target) = self { return (10usize, target.module_index, target.index) }
        self.identity().or_panic().key()
    }
}
type GenericLocal { name: List<u8>; value: GenericType }
type GenericMoves { slots: List<bool>; locals: List<GenericLocal>; unsafe_context: bool }

extend GenericMoves {
    mut fn bind(take name: List<u8>, value: GenericType): Unit {
        self.locals.push(GenericLocal(take name, value))
        self.slots.push(false)
    }

    mut fn restore(mark: usize): Unit {
        while self.locals.len() > mark {
            let _ = self.locals.pop()
            let _ = self.slots.pop()
        }
    }

    fn find_local(read spelling: [u8]): usize? {
        for offset in 0usize..self.locals.len() {
            let index = self.locals.len() - offset - 1usize
            if self.locals[index].name.as_slice() == spelling { return present(index) }
        }
        none
    }
}
copy type RegionalEquality { pointee: TypeIdentity; region_slot: usize }

type InterfaceRequirement {
    contract: interfaces.InterfaceId
    positional: List<usize>
    equalities: Map<usize, Pointee>
    read_equalities: Map<usize, RegionalEquality>
}

copy enum AssociatedEquality { Associated(usize), Concrete(Pointee) }
type AssociatedRequirement { slot: usize; contract: interfaces.InterfaceId; equalities: Map<usize, AssociatedEquality> }

enum GenericObligations { Unresolved(List<NodeId>), Resolved(List<InterfaceRequirement>) }

type GenericBounds { static_bound: NodeId?; unsized: bool; nominal: GenericObligations; callback: CallbackBound? }

type GenericSignature {
    implicit_read: bool
    constant: bool
    regions: List<List<u8>>
    names: List<List<u8>>
    bounds: List<GenericBounds>
    parameters: List<GenericType>
    takes: List<bool>
    result: GenericType
    error: GenericType?
}
enum SpecializationArguments {
    Explicit(List<GenericArgument>, DataType, DataType?, usize?), ReadProducts(List<ProductId>),
    ConsumingMethod(NodeId, ProductId, ProductId, ProductId, interfaces.InterfaceId, usize, Map<List<u8>, usize>)
}
copy enum SpecializedEffect { Plain, ConsumingReceiver, Propagate(DataType), Capture(OutcomeType) }
type Specialization { call: NodeId; declaration: FunctionDeclaration; arguments: SpecializationArguments; effect: SpecializedEffect }
type DefinitionWork { id: FunctionId; arguments: List<GenericArgument> }
copy type BinaryProductDemand { origin: ProductId; first: ProductId; second: ProductId; span: Span }
copy enum TupleComponent { Pointee(Pointee), Outcome(OutcomeType) }

extend TupleComponent {
    fn append_key(mut key: List<(usize, usize, usize)>): Unit {
        match self {
            TupleComponent.Pointee(value) => key.push(value.identity_key()),
            TupleComponent.Outcome(outcome) => {
                key.push((9usize, 0usize, 0usize))
                key.push(outcome.ok.identity_key())
                key.push(outcome.err.identity_key())
            }
        }
    }

    fn value_type(): ValueType {
        match self {
            TupleComponent.Pointee(Pointee.Scalar(scalar)) => ValueType.Concrete(scalar),
            TupleComponent.Pointee(Pointee.Product(product)) => ValueType.Product(product),
            TupleComponent.Pointee(Pointee.Enumeration(id)) => ValueType.Enumeration(id),
            TupleComponent.Outcome(outcome) => ValueType.Outcome(outcome)
        }
    }
}

enum ProductDemand { Binary(BinaryProductDemand), RefCell(usize, Pointee, Span), Tuple(usize, NodeId, List<TupleComponent>) }
copy type ClosureDemand { expression: NodeId; body: NodeId; result: DataType }
alias BinaryProductKey = (usize, (usize, usize, usize), (usize, usize, usize))
enum CheckedDefinition { Body(BodyFacts, usize, List<Specialization>), Product(ProductDemand), Closure(ClosureDemand) }

pub copy enum Binding {
    Function(FunctionId), ValueReceiverCall(FunctionId), ThrowingCall(FunctionId, DataType, bool),
    Parameter(usize), Local(usize), Loop(NodeId), Abort, BlackBox(NodeId), Constant(usize), DiscardPlace,
    ConstantText(usize, Span), StaticScalar(usize), StaticAtomic(usize), AtomicOrder(mettle_types.AtomicOrdering),
    AtomicLoad(NodeId), AtomicCompareExchange(NodeId),
    ReadOptionalCell(CellSource, ProductId), OptionalCellArgument(CellSource, ProductId), OptionalCellParameter(usize, ProductId),
    ReplaceOptionalCell(CellSource, ProductId),
    ConstantArrayIndex(usize), StaticArrayView(usize), ArrayIndex(bool), MutableSliceIndex,
    Construct(ProductId), ConstructRefCell(ProductId), Project(ProductId, usize), ProjectPlace(ProductId, usize), BorrowReceiver(NodeId), SliceLength(bool),
    InitializeResultField(ProductId, usize), ReadResultField(ProductId, usize),
    TextBytes(NodeId), ByteParts(NodeId, ProductId), FormatLiteral(FunctionId),
    SliceRange(NodeId?, NodeId?, bool), CallerLocation(ProductId), TypeIdentity(TypeIdentity), TypeName(TypeIdentity),
    NullPointer, PointerAdd, PointerCast, PointerReadUnaligned, ByteFromRef(NodeId), ByteTransmute(NodeId, ProductId),
    ByteSliceToRaw(NodeId, PointerAccess), RawToByteSlice(NodeId),
    ByteReborrow(NodeId, ProductId, usize?), IntegerMethod(IntegerMethod), IntegerBigEndianBytes, EnumVariant(u128), PatternVariant(u128),
    ConstructVariant(usize), PayloadPattern(usize, u32), ReadMatchPlace(NodeId), ArrayArgument(NodeId), ScopedArray(NodeId),
    ByteArrayArgument(bool, ProductId?), ByteSliceReborrow(usize, bool, ProductId?),
    FunctionAddress(FunctionId), IndirectCall(IndirectEffect), LoadField(ProductId, usize), RawWitnessCall(FunctionId, NodeId, usize),
    DirectCallbackArgument, DirectCallbackParameter(FunctionId),
    CaptureCall(FunctionId, OutcomeType, bool), UnwrapOutcome(OutcomeType), TaggedPattern(bool, usize?), TuplePattern, OptionalPattern(usize?), LetElse, TakeLocal(usize),
    TakeOwned(bool, usize), TakeTupleField(bool, usize, usize)
}

pub copy enum IndirectEffect { Plain, Capture, Propagate(DataType) }

pub copy enum IntegerMethod { TrailingZeros, WrappingAdd, WrappingSub, WrappingMul, RotateRight }

extend IntegerMethod {
    pub fn operand_type(scalar: Scalar): Scalar? {
        match self {
            IntegerMethod.TrailingZeros => none,
            IntegerMethod.RotateRight => present(Scalar.U32),
            IntegerMethod.WrappingAdd | IntegerMethod.WrappingSub | IntegerMethod.WrappingMul => present(scalar)
        }
    }

    pub fn result_type(scalar: Scalar): Scalar {
        if let IntegerMethod.TrailingZeros = self { Scalar.U32 } else { scalar }
    }
}

pub copy enum CellSource { Static(usize), Parameter(usize) }

pub copy enum MutArgument { Local(usize, Span), Parameter(usize), Temporary(NodeId), Projected(NodeId), StaticScalar(usize, Scalar), AtomicPlace(NodeId) }

pub copy type Expression {
    pub scalar: Scalar?
    pub binding: Binding?
    pub integer: u128?
    pub product: ProductId?
    pub view: DataType?
    pub pointer: mettle_types.ThinPointer?
    pub enumeration: EnumId?
    pub outcome: OutcomeType?
    pub optional: mettle_types.CopyPayload?
    pub callable: usize?
}

pub type BodyFacts {
    first: usize
    expressions: List<Expression?>
    mutable_arguments: Map<u32, MutArgument>
    addressed_locals: Set<usize>
    addressed_parameters: Set<usize>
    taken_places: Set<(bool, usize)>
}

extend BodyFacts {
    pub fn expression(id: NodeId): Expression? {
        let index = id.index as usize
        if index < self.first || index - self.first >= self.expressions.len() { return none }
        self.expressions[index - self.first]
    }

    pub fn mutable_argument(id: NodeId): MutArgument? {
        if let present(argument) = self.mutable_arguments.get(id.index) { present(*argument) } else { none }
    }

    pub fn local_is_addressed(index: usize): bool { self.addressed_locals.contains(index) }
    pub fn parameter_is_addressed(index: usize): bool { self.addressed_parameters.contains(index) }
    pub fn has_place_takes(): bool { !self.taken_places.is_empty() }
    pub fn local_is_taken(index: usize): bool { self.taken_places.contains((false, index)) }
    pub fn parameter_is_taken(index: usize): bool { self.taken_places.contains((true, index)) }

    pub fn split_tuple_places(): List<(bool, usize)> {
        var result = List<(bool, usize)>()
        for entry in self.expressions.as_slice() {
            if let present(fact) = entry, let present(Binding.TakeTupleField(parameter, index, _)) = fact.binding {
                result.push((parameter, index))
            }
        }
        result
    }

    mut fn resolve_constants(read values: List<constants.Value?>): Unit {
        for index in 0usize..self.expressions.len() {
            if let present(fact) = self.expressions[index], let present(Binding.Constant(target)) = fact.binding {
                let present(value) = values[target] else { panic("missing evaluated constant") }
                let (binding, bits) = match value {
                    constants.Value.Bits(bits) => (fact.binding, present(bits)),
                    constants.Value.Identity(identity) => (present(Binding.TypeIdentity(identity)), none),
                    constants.Value.Text(owner, span) => (present(Binding.ConstantText(owner, span)), none)
                }
                self.expressions[index] = present(Expression(fact.scalar, binding, bits, none, fact.view, none, none, none, none, none))
            }
        }
    }

    mut fn set_call(id: NodeId, binding: Binding): Unit {
        let index = id.index as usize - self.first
        let present(fact) = self.expressions[index] else { panic("missing checked call") }
        self.expressions[index] = present(Expression(fact.scalar, present(binding), fact.integer,
            fact.product, fact.view, fact.pointer, fact.enumeration, fact.outcome, fact.optional, fact.callable))
    }
}

pub type ProductField {
    pub name: List<u8>
    pub field_type: FieldType
    pub offset: u64
    pub exported: bool
    pub declaration: NodeId
}

pub type Product {
    pub declaration: NodeId
    pub name: List<u8>
    pub fields: List<ProductField>
    pub layout: ObjectLayout?
    pub c_layout: bool
    pub copyable: bool
    pub exported: bool
    pub value_eligible: bool
    pub read_eligible: bool
    pub region_field: usize?
    pub generic_template: bool
    pub destructor: FunctionId?
}

pub type EnumVariant {
    pub name: List<u8>
    pub discriminant_bits: u128
    fields: IndexRange
    pub types: List<DataType>
}

type EnumApplication {
    origin: EnumId
    arguments: List<TypeIdentity>
    span: Span
}

pub type Enumeration {
    pub declaration: NodeId
    pub name: List<u8>
    pub variants: List<EnumVariant>
    pub representation: EnumRepresentation
    pub copyable: bool
    visibility: ModuleVisibility
    pub variant_indices: Map<List<u8>, usize>
    pub has_payloads: bool
    payload_layout: ObjectLayout?
    pub value_eligible: bool
    pub regions: Map<List<u8>, usize>
    type_parameter: SyntaxNode?
    parameters: List<ProductParameter>
    application: EnumApplication?
}

pub type CheckedConstantArray {
    pub declaration: usize
    pub element: Scalar
    pub values: List<u128>
    pub span: Span
    pub static_storage: bool
}

pub type CheckedModule {
    pub constant_arrays: List<CheckedConstantArray>
    pub statics: List<(mettle_types.StaticInitializer, Span)>
    pub callables: List<CallableSignature>
    pub functions: List<Function>
    pub products: List<Product>
    pub enumerations: List<Enumeration>
    pub bodies: List<BodyFacts>
    pub entry: usize?
}

pub type SourceFile {
    pub bytes: List<u8>
    pub syntax: Parsed
    pub macro_references: List<(u32, usize)>
}

pub type SourceModule {
    pub content: SourceFile?
    pub file: usize
    pub modules: Map<List<u8>, ModuleLink>
    pub package_index: usize
    pub parent: usize?
    pub items: List<ActiveItem>
}

pub fn source_file<region r>(read sources: List<SourceModule> from r, index: usize): read SourceFile from r {
    sources[sources[index].file].content.as_view().or_panic()
}

pub copy enum ModuleVisibility { Private, Parent, Internal, Public }
extend ModuleVisibility {
    fn exported(): bool { if let ModuleVisibility.Public = self { true } else { false } }
}
pub copy type ModuleLink { pub index: usize; pub visibility: ModuleVisibility }

pub copy type ActiveItem { id: NodeId; offset: u32; test_entry: bool }

pub type TestFunction {
    pub path: List<List<u8>>
    pub span: Span
    pub bench: bool
    pub ignored: bool
    pub should_panic: bool
    pub fallible: bool
    pub ignore_reason: List<u8>
    pub panic_message: List<u8>
}

pub type ModuleDeclaration {
    pub name: List<u8>
    pub span: Span
    pub visibility: ModuleVisibility
    pub body: NodeId?
}

pub copy enum LibraryRoot { Core, Alloc, Std }

extend LibraryRoot {
    pub fn spelling(): read Text from static {
        match self { LibraryRoot.Core => "core", LibraryRoot.Alloc => "alloc", LibraryRoot.Std => "std" }
    }
}

fn library_root(read spelling: [u8]): LibraryRoot? {
    let bytes = read spelling[..]
    if bytes == b"core" { present(LibraryRoot.Core) }
    else if bytes == b"alloc" { present(LibraryRoot.Alloc) }
    else if bytes == b"std" { present(LibraryRoot.Std) }
    else { none }
}

copy type AliasId { module_index: usize; index: usize }
copy enum AliasState { Unseen, Visiting, Resolved(Pointee) }
copy type TypeAlias { declaration: NodeId; target: NodeId; visibility: ModuleVisibility; state: AliasState }

copy enum NominalType { Product(ProductId), Enumeration(EnumId), Interface(interfaces.InterfaceId), Alias(AliasId), Text }

extend NominalType {
    fn is(other: NominalType): bool {
        match (self, other) {
            (NominalType.Product(left), NominalType.Product(right)) => left.is(right),
            (NominalType.Enumeration(left), NominalType.Enumeration(right)) =>
                left.module_index == right.module_index && left.index == right.index,
            (NominalType.Interface(left), NominalType.Interface(right)) =>
                left.module_index == right.module_index && left.index == right.index,
            (NominalType.Alias(left), NominalType.Alias(right)) =>
                left.module_index == right.module_index && left.index == right.index,
            (NominalType.Text, NominalType.Text) => true,
            _ => false
        }
    }

    fn pointee(span: Span): Pointee throws CheckError {
        match self {
            NominalType.Product(id) => Pointee.Product(id),
            NominalType.Enumeration(id) => Pointee.Enumeration(id),
            NominalType.Interface(_) | NominalType.Alias(_) | NominalType.Text => throw unsupported(span)
        }
    }

    fn visibility(read declarations: List<Declarations>): ModuleVisibility {
        match self {
            NominalType.Product(id) => declarations[id.module_index].products[id.index].visibility,
            NominalType.Enumeration(id) => declarations[id.module_index].enumerations[id.index].visibility,
            NominalType.Interface(id) => declarations[id.module_index].interfaces.visibility(id.index),
            NominalType.Alias(id) => declarations[id.module_index].aliases[id.index].visibility,
            NominalType.Text => ModuleVisibility.Public
        }
    }
}

copy type Imported {
    namespace: usize?
    function: FunctionDeclaration?
    nominal: NominalType?
    constant: usize?
    namespace_origin: u32
    function_origin: u32
    nominal_origin: u32
    constant_origin: u32
    namespace_exported: bool
    function_exported: bool
    nominal_exported: bool
    constant_exported: bool
    namespace_public_target: bool
    macro_link: MacroLink?
    macro_origin: u32
}

copy type MacroId { module_index: usize; declaration: NodeId; exported: bool }
copy type MacroLink { target: MacroId; exported: bool }

copy type ImportItem { id: NodeId; offset: u32; exported: bool }
copy type ConstantArrayElements { start: usize; count: usize; declaration: Span; static_storage: bool }
copy enum ConstantType { Scalar(Scalar), StaticText(NodeId), StaticScalar(Scalar, usize), StaticAtomic(Scalar, usize), StaticOptionalCell(NodeId, usize), StaticProduct(NodeId, usize), Deferred(NodeId) }
copy type Constant { module_index: usize; initializer: NodeId; ty: ConstantType; visibility: ModuleVisibility; elements: ConstantArrayElements? }

extend ConstantType {
    fn value_type(): ValueType {
        match self {
            ConstantType.Scalar(scalar) | ConstantType.StaticScalar(scalar, _) => ValueType.Concrete(scalar),
            ConstantType.StaticText(_) => ValueType.StaticText,
            ConstantType.StaticAtomic(scalar, _) => ValueType.AtomicPlace(scalar),
            ConstantType.StaticOptionalCell(_, _) | ConstantType.StaticProduct(_, _) | ConstantType.Deferred(_) =>
                panic("deferred constant is not a scalar constant value")
        }
    }

    fn scalar(): Scalar {
        let ConstantType.Scalar(scalar) = self else { panic("missing scalar constant type") }
        scalar
    }
}

type ProductParameter { name: List<u8>; bound: SyntaxNode?; default_type: SyntaxNode?; unsized: bool }

type ProductApplication {
    origin: ProductId
    arguments: List<TypeIdentity>
    fields: List<ProductField>
    span: Span
    destructor_body: NodeId?
}

type ProductHeader {
    declaration: NodeId
    name: List<u8>
    members: SyntaxNode
    regions: Map<List<u8>, usize>
    parameters: List<ProductParameter>
    destructor: NodeId?
    destructor_function: FunctionId?
    c_layout: bool
    copyable: bool
    visibility: ModuleVisibility
    application: ProductApplication?
    tuple_fields: List<ProductField>?
    unwind_denials: u8
}

type Declarations {
    functions: List<Function>
    closure_bodies: Map<(usize, u32), FunctionId>
    function_headers: List<FunctionHeader>
    definition_ids: List<usize?>
    parameter_owners: List<usize>
    products: List<ProductHeader>
    product_applications: Map<u32, ProductId>
    enum_applications: Map<u32, EnumId>
    unary_product_instances: Map<(usize, (usize, usize, usize)), ProductId>
    binary_product_instances: Map<BinaryProductKey, ProductId>
    ref_cells: Map<(usize, usize, usize), ProductId>
    enumerations: List<Enumeration>
    aliases: List<TypeAlias>
    type_names: Map<List<u8>, NominalType>
    callable_types: Map<u32, usize>
    callables: List<CallableSignature>
    names: Map<List<u8>, usize>
    constant_names: Map<List<u8>, usize>
    parameters: List<Map<List<u8>, usize>>
    imports: Map<List<u8>, Imported>
    import_items: List<ImportItem>
    macros: Map<List<u8>, MacroId>
    interfaces: interfaces.Table
    implementations: List<interfaces.Implementation>
    nominal_implementations: List<ActiveItem>
    inherent_extensions: List<ActiveItem>
    inherent_methods: Map<(bool, usize, List<u8>), FunctionDeclaration>
    constructors: Map<usize, FunctionDeclaration>
    interface_defaults: Map<usize, (interfaces.InterfaceId, usize)>
}

copy enum ValueType {
    Concrete(Scalar), Integer(usize), Product(ProductId), ReadProduct(ProductId), MutReceiverResult(ProductId), Enumeration(EnumId),
    StaticBytes, BorrowedBytes, MutableBytes(SliceBacking), ByteArray(usize), ConstantArray(usize), Array(mettle_types.ScalarArray),
    BorrowedProducts(ProductId), Pointer(mettle_types.ThinPointer), ByteSlicePointer(PointerAccess),
    Outcome(OutcomeType), Optional(mettle_types.CopyPayload), StaticText, BorrowedText, NamedText(usize), ReadByteProduct(ProductId),
    RawBytePointer(ProductId?, usize?), Callable(usize), RegionProduct(ProductId, SliceBacking),
    ExclusiveByteDescriptor(ProductId, SliceBacking), TrackedSlice(SliceElement, SliceBacking),
    AtomicPlace(Scalar), AtomicOrdering
}

extend ValueType {
    fn receiver_borrow_operand(): ValueType? {
        match self {
            ValueType.ReadProduct(id) => present(ValueType.Product(id)),
            ValueType.ReadByteProduct(_) => present(self),
            _ => none
        }
    }

    static fn from_result(value: DataType): ValueType {
        if let DataType.ReadProductPlace(id) = value { return ValueType.ReadProduct(id) }
        if let DataType.ProductPlace(id) = value { return ValueType.MutReceiverResult(id) }
        ValueType.from_data(value)
    }

    static fn from_data(value: DataType): ValueType {
        match value {
            DataType.Scalar(scalar) | DataType.ScalarPlace(scalar) | DataType.ReadScalarPlace(scalar) => ValueType.Concrete(scalar),
            DataType.Array(array) | DataType.ArrayPlace(array) | DataType.ReadArrayPlace(array) => ValueType.Array(array),
            DataType.Product(id) | DataType.ProductPlace(id) | DataType.ReadProductPlace(id) => ValueType.Product(id),
            DataType.RegionProduct(id, backing) => ValueType.RegionProduct(id, backing),
            DataType.ExclusiveByteDescriptor(id, backing) => ValueType.ExclusiveByteDescriptor(id, backing),
            DataType.ReadByteProduct(id) => ValueType.ReadByteProduct(id),
            DataType.RawBytePointer(id) => ValueType.RawBytePointer(id, none),
            DataType.Enumeration(id) => ValueType.Enumeration(id),
            DataType.ReadEnumPlace(_) => core.panic.panic("readonly enum place is internal to IR"),
            DataType.StaticBytes => ValueType.StaticBytes,
            DataType.BorrowedBytes => ValueType.BorrowedBytes,
            DataType.MutableBytes(backing) => ValueType.MutableBytes(backing),
            DataType.TrackedSlice(element, backing) => ValueType.TrackedSlice(element, backing),
            DataType.StaticText => ValueType.StaticText,
            DataType.BorrowedText => ValueType.BorrowedText,
            DataType.NamedText(index) => ValueType.NamedText(index),
            DataType.BorrowedProducts(id) => ValueType.BorrowedProducts(id),
            DataType.Pointer(pointer) => ValueType.Pointer(pointer),
            DataType.ByteSlicePointer(access) => ValueType.ByteSlicePointer(access),
            DataType.Callable(id) => ValueType.Callable(id),
            DataType.Outcome(outcome) => ValueType.Outcome(outcome),
            DataType.Optional(payload) => ValueType.Optional(payload),
            DataType.ReadAtomicPointer(scalar) => ValueType.AtomicPlace(scalar),
            DataType.ReadOptionalCell(_) | DataType.RawOptionalCell(_) => panic("owned optional cell is an internal storage operand"),
            DataType.AtomicOrdering => ValueType.AtomicOrdering
        }
    }

    fn is_non_scalar(): bool {
        match self {
            ValueType.Product(_) | ValueType.ReadProduct(_) | ValueType.MutReceiverResult(_) | ValueType.ReadByteProduct(_) | ValueType.RegionProduct(_, _) | ValueType.ExclusiveByteDescriptor(_, _) => true,
            ValueType.RawBytePointer(_, _) | ValueType.Callable(_) => true,
            ValueType.Enumeration(_) | ValueType.Outcome(_) | ValueType.Optional(_) => true,
            ValueType.ConstantArray(_) | ValueType.Array(_) => true,
            ValueType.StaticBytes | ValueType.BorrowedBytes | ValueType.MutableBytes(_) | ValueType.TrackedSlice(_, _) | ValueType.ByteArray(_) | ValueType.BorrowedProducts(_) | ValueType.Pointer(_) | ValueType.ByteSlicePointer(_) => true,
            ValueType.StaticText | ValueType.BorrowedText | ValueType.NamedText(_) | ValueType.AtomicPlace(_) | ValueType.AtomicOrdering => true,
            _ => false
        }
    }

    fn is_bytes(): bool {
        match self {
            ValueType.ByteArray(_) => true,
            _ => self.is_byte_view()
        }
    }

    fn is_byte_view(): bool {
        self.byte_backing().is_present()
    }

    fn byte_backing(): SliceBacking? {
        if let present((SliceElement.Byte, backing)) = self.slice() { present(backing) } else { none }
    }

    fn slice(): (SliceElement, SliceBacking)? {
        match self {
            ValueType.StaticBytes => present((SliceElement.Byte, SliceBacking.Static)),
            ValueType.BorrowedBytes => present((SliceElement.Byte, SliceBacking.Anonymous)),
            ValueType.BorrowedProducts(id) => present((SliceElement.Product(id), SliceBacking.Anonymous)),
            ValueType.TrackedSlice(element, backing) => present((element, backing)),
            _ => none
        }
    }

    fn region_operand(): DataType? {
        if let ValueType.RegionProduct(id, backing) = self { return present(DataType.RegionProduct(id, backing)) }
        if let present((element, backing)) = self.slice() { return present(backing.view(element)) }
        match self {
            ValueType.StaticText => present(DataType.StaticText),
            ValueType.BorrowedText => present(DataType.BorrowedText),
            ValueType.NamedText(index) => present(DataType.NamedText(index)),
            _ => none
        }
    }

    fn is_text(): bool {
        match self { ValueType.StaticText | ValueType.BorrowedText | ValueType.NamedText(_) => true, _ => false }
    }

    fn slice_element(): ValueType? {
        if let ValueType.MutableBytes(_) = self { return present(ValueType.Concrete(Scalar.U8)) }
        if let present((SliceElement.Product(id), _)) = self.slice() { present(ValueType.Product(id)) }
        else if self.is_bytes() { present(ValueType.Concrete(Scalar.U8)) }
        else { none }
    }

    fn outcome(): OutcomeType? {
        if let ValueType.Outcome(outcome) = self { present(outcome) } else { none }
    }

    fn optional(): mettle_types.CopyPayload? {
        if let ValueType.Optional(payload) = self { present(payload) } else { none }
    }
}
copy type Fact { scalar: ValueType?; binding: Binding?; integer: u128? }
copy type Literal { id: NodeId; operand: NodeId; magnitude: u128 }
copy type IntegerType { parent: usize; size: usize; scalar: Scalar? }
type IntegerTypes { entries: List<IntegerType> }

copy type Local {
    scalar: ValueType?
    binding: Binding
    writable: bool
}

copy type Shadow {
    symbol: usize
    previous: usize
}

copy type LoopScope {
    id: NodeId
    label_node: NodeId?
    result: ValueType?
    exits: bool
    in_range: bool
}

type Body {
    first: usize
    expressions: List<Fact?>
    integers: IntegerTypes
    literals: List<Literal>
    negations: List<NodeId>
    c_varargs: List<(Span, ValueType)>
    specializations: List<Specialization>
    product_demand: ProductDemand?
    closure_demand: ClosureDemand?
    cell_return_match: NodeId?
    cell_arm_sources: Map<usize, usize>
    symbols: Map<List<u8>, usize>
    visible: List<usize>
    bindings: List<Local>
    shadows: List<Shadow>
    binary: List<NodeId>
    loops: List<LoopScope>
    loop_isolation: usize?
    local_count: usize
    required_constant: bool
    unsafe_context: bool
    default_argument: bool
    exclusive_loans: LoanIndex
    receiver_loan_initializer: NodeId?
    receiver_loan_locals: Set<usize>
    receiver_loan_uses: Map<List<u8>, u32>?
    receiver_loan_expirations: Map<u32, List<usize>>
    mutable_arguments: Map<u32, MutArgument>
    addressed_locals: Set<usize>
    addressed_parameters: Set<usize>
    taken_places: Set<(bool, usize)>
    propagating: bool
    effect: DataType?
}

copy type PlaceRoot { parameter: bool; index: usize }
type PlacePath { root: PlaceRoot; fields: List<usize> }
type CheckedPlace { path: PlacePath; target: Local; read_only: bool }

copy enum LoanMode { Shared, Reserved, Exclusive }
copy type LoanCounts { readers: usize; reserved: usize; exclusive: usize }
copy type LoanNode { parent: usize?; tree: LoanCounts; leaf: LoanCounts }
copy type HeldLoan { index: usize; mode: LoanMode; active: bool }
type LoanIndex {
    roots: Map<(bool, usize), usize>
    edges: Map<(usize, usize), usize>
    nodes: List<LoanNode>
    held: List<HeldLoan>
}

extend LoanCounts {
    mut fn change(mode: LoanMode, add: bool): Unit {
        match mode {
            LoanMode.Shared => { self.readers = if add { self.readers + 1usize } else { self.readers - 1usize } },
            LoanMode.Reserved => { self.reserved = if add { self.reserved + 1usize } else { self.reserved - 1usize } },
            LoanMode.Exclusive => { self.exclusive = if add { self.exclusive + 1usize } else { self.exclusive - 1usize } }
        }
    }

    fn conflict(access: LoanMode): LoanMode? {
        if self.exclusive != 0usize { present(LoanMode.Exclusive) }
        else {
            match access {
                LoanMode.Shared => none,
                LoanMode.Reserved => if self.reserved != 0usize { present(LoanMode.Reserved) } else { none },
                LoanMode.Exclusive => if self.reserved != 0usize { present(LoanMode.Reserved) }
                    else if self.readers != 0usize { present(LoanMode.Shared) } else { none }
            }
        }
    }
}

extend LoanIndex {
    static fn new(): LoanIndex {
        LoanIndex(Map<(bool, usize), usize>(), Map<(usize, usize), usize>(), List<LoanNode>(), List<HeldLoan>())
    }

    fn conflict(root: PlaceRoot, fields: read [usize], access: LoanMode): LoanMode? {
        if self.held.is_empty() { return none }
        let present(start) = self.roots.get((root.parameter, root.index)) else { return none }
        var index = *start
        for field in fields {
            if let present(mode) = self.nodes[index].leaf.conflict(access) { return present(mode) }
            let present(next) = self.edges.get((index, field)) else { return none }
            index = *next
            if self.nodes[index].tree.conflict(access).is_none() { return none }
        }
        self.nodes[index].tree.conflict(access)
    }

    mut fn acquire(read path: PlacePath, mode: LoanMode): Unit {
        let key = (path.root.parameter, path.root.index)
        let empty = LoanCounts(0usize, 0usize, 0usize)
        var index = if let present(root) = self.roots.get(key) { *root } else {
            let added = self.nodes.len()
            self.nodes.push(LoanNode(none, empty, empty))
            let slot = added
            let _ = self.roots.insert(key, slot)
            added
        }
        self.nodes[index].tree.change(mode, true)
        for field in path.fields.as_slice() {
            let edge = (index, field)
            index = if let present(next) = self.edges.get(edge) { *next } else {
                let added = self.nodes.len()
                self.nodes.push(LoanNode(present(index), empty, empty))
                let slot = added
                let _ = self.edges.insert(edge, slot)
                added
            }
            self.nodes[index].tree.change(mode, true)
        }
        self.nodes[index].leaf.change(mode, true)
        self.held.push(HeldLoan(index, mode, true))
    }

    mut fn release(slot: usize): Unit {
        let loan = self.held[slot]
        if !loan.active { return }
        self.held[slot].active = false
        self.nodes[loan.index].leaf.change(loan.mode, false)
        var ancestor = present(loan.index)
        while let present(index) = ancestor {
            self.nodes[index].tree.change(loan.mode, false)
            ancestor = self.nodes[index].parent
        }
    }

    mut fn release_to(mark: usize): Unit {
        while self.held.len() > mark {
            self.release(self.held.len() - 1usize)
            let _ = self.held.pop()
        }
    }

    fn check_activation(mark: usize, span: Span): Unit throws CheckError {
        if mark >= self.held.len() { return }
        let loan = self.held[mark]
        let LoanMode.Reserved = loan.mode else { return }
        var overlaps = self.nodes[loan.index].tree.readers != 0usize
        var ancestor = self.nodes[loan.index].parent
        while !overlaps {
            let present(index) = ancestor else { break }
            overlaps = self.nodes[index].leaf.readers != 0usize
            ancestor = self.nodes[index].parent
        }
        if overlaps { throw CheckError(CheckPhase.Ownership, span, "access or storage conflicts with a live read loan") }
    }
}

fn place_key(binding: Binding): PlaceRoot? {
    match binding {
        Binding.Local(index) => present(PlaceRoot(false, index)),
        Binding.Parameter(index) => present(PlaceRoot(true, index)),
        _ => none
    }
}

extend Body {
    mut fn add_effect(error: DataType, span: Span): Unit throws CheckError {
        if let present(previous) = self.effect, !previous.is(error) {
            throw CheckError(CheckPhase.Effects, span, "expression combines incompatible typed failure types")
        }
        self.effect = present(error)
    }

    mut fn record(id: NodeId, fact: Fact): Unit {
        self.expressions[id.index as usize - self.first] = present(fact)
    }

    fn check_unloaned(root: PlaceRoot, fields: read [usize], span: Span, reachable: bool,
        access: LoanMode = LoanMode.Exclusive): Unit throws CheckError {
        if reachable, let present(mode) = self.exclusive_loans.conflict(root, fields, access) {
            throw CheckError(CheckPhase.Ownership, span, match mode {
                LoanMode.Shared => "access or storage conflicts with a live read loan",
                _ => "access or storage conflicts with a live exclusive loan"
            })
        }
    }
}

extend IntegerTypes {
    mut fn fresh(): ValueType {
        let index = self.entries.len()
        self.entries.push(IntegerType(index, 1usize, none))
        ValueType.Integer(index)
    }

    mut fn root_of(index: usize): usize {
        var root = index
        while self.entries[root].parent != root {
            let parent = self.entries[root].parent
            let grandparent = self.entries[parent].parent
            self.entries[root].parent = grandparent
            root = grandparent
        }
        root
    }

    mut fn known(value: ValueType): Scalar? {
        match value {
            ValueType.Concrete(scalar) => present(scalar),
            ValueType.Product(_) | ValueType.ReadProduct(_) | ValueType.MutReceiverResult(_) | ValueType.ReadByteProduct(_) | ValueType.RegionProduct(_, _) | ValueType.ExclusiveByteDescriptor(_, _) => none,
            ValueType.RawBytePointer(_, _) | ValueType.Callable(_) => none,
            ValueType.Enumeration(_) | ValueType.Outcome(_) | ValueType.Optional(_) => none,
            ValueType.ConstantArray(_) | ValueType.Array(_) => none,
            ValueType.StaticBytes | ValueType.BorrowedBytes | ValueType.MutableBytes(_) | ValueType.TrackedSlice(_, _) | ValueType.ByteArray(_) | ValueType.BorrowedProducts(_) | ValueType.Pointer(_) | ValueType.ByteSlicePointer(_) => none,
            ValueType.StaticText | ValueType.BorrowedText | ValueType.NamedText(_) => none,
            ValueType.AtomicPlace(_) | ValueType.AtomicOrdering => none,
            ValueType.Integer(index) => {
                let root = self.root_of(index)
                self.entries[root].scalar
            }
        }
    }

    mut fn constrain_integer(index: usize, scalar: Scalar): bool {
        if scalar.integer_width() == 0u32 { return false }
        let root = self.root_of(index)
        if let present(previous) = self.entries[root].scalar { return previous.is(scalar) }
        self.entries[root].scalar = present(scalar)
        true
    }

    mut fn unify(left: ValueType, right: ValueType): bool {
        match (left, right) {
            (ValueType.Concrete(a), ValueType.Concrete(b)) => a.is(b),
            (ValueType.Concrete(scalar), ValueType.Integer(index)) => self.constrain_integer(index, scalar),
            (ValueType.Integer(index), ValueType.Concrete(scalar)) => self.constrain_integer(index, scalar),
            (ValueType.Product(a), ValueType.Product(b)) => a.is(b),
            (ValueType.RegionProduct(a, x), ValueType.RegionProduct(b, y)) => a.is(b) && x.is(y),
            (ValueType.RegionProduct(_, _), _) | (_, ValueType.RegionProduct(_, _)) => false,
            (ValueType.ExclusiveByteDescriptor(a, x), ValueType.ExclusiveByteDescriptor(b, y)) => a.is(b) && x.is(y),
            (ValueType.ExclusiveByteDescriptor(_, _), _) | (_, ValueType.ExclusiveByteDescriptor(_, _)) => false,
            (ValueType.TrackedSlice(a, x), ValueType.TrackedSlice(b, y)) => a.is(b) && x.is(y),
            (ValueType.TrackedSlice(_, _), _) | (_, ValueType.TrackedSlice(_, _)) => false,
            (ValueType.ReadProduct(a), ValueType.ReadProduct(b)) => a.is(b),
            (ValueType.MutReceiverResult(a), ValueType.MutReceiverResult(b)) => a.is(b),
            (ValueType.MutReceiverResult(_), _) | (_, ValueType.MutReceiverResult(_)) => false,
            (ValueType.ReadProduct(_), _) | (_, ValueType.ReadProduct(_)) => false,
            (ValueType.ReadByteProduct(a), ValueType.ReadByteProduct(b)) => a.is(b),
            (ValueType.ReadByteProduct(_), _) | (_, ValueType.ReadByteProduct(_)) => false,
            (ValueType.RawBytePointer(_, _), _) | (_, ValueType.RawBytePointer(_, _)) => false,
            (ValueType.Enumeration(a), ValueType.Enumeration(b)) => a.is(b),
            (ValueType.Outcome(a), ValueType.Outcome(b)) => a.is(b),
            (ValueType.Optional(a), ValueType.Optional(b)) => a.value_type().is(b.value_type()),
            (ValueType.Optional(_), _) | (_, ValueType.Optional(_)) => false,
            (ValueType.Outcome(_), _) | (_, ValueType.Outcome(_)) => false,
            (ValueType.StaticBytes, ValueType.StaticBytes) => true,
            (ValueType.BorrowedBytes, ValueType.BorrowedBytes) => true,
            (ValueType.MutableBytes(a), ValueType.MutableBytes(b)) => a.is(b),
            (ValueType.MutableBytes(_), _) | (_, ValueType.MutableBytes(_)) => false,
            (ValueType.StaticText, ValueType.StaticText) | (ValueType.BorrowedText, ValueType.BorrowedText) => true,
            (ValueType.NamedText(left), ValueType.NamedText(right)) => left == right,
            (ValueType.StaticText | ValueType.BorrowedText | ValueType.NamedText(_), _) | (_, ValueType.StaticText | ValueType.BorrowedText | ValueType.NamedText(_)) => false,
            (ValueType.BorrowedProducts(a), ValueType.BorrowedProducts(b)) => a.is(b),
            (ValueType.ByteArray(a), ValueType.ByteArray(b)) => a == b,
            (ValueType.ConstantArray(a), ValueType.ConstantArray(b)) => a == b,
            (ValueType.ConstantArray(_), _) | (_, ValueType.ConstantArray(_)) => false,
            (ValueType.Array(a), ValueType.Array(b)) => a.is(b),
            (ValueType.Array(_), _) | (_, ValueType.Array(_)) => false,
            (ValueType.Callable(a), ValueType.Callable(b)) => a == b,
            (ValueType.Callable(_), _) | (_, ValueType.Callable(_)) => false,
            (ValueType.Pointer(a), ValueType.Pointer(b)) => a.is(b),
            (ValueType.AtomicPlace(a), ValueType.AtomicPlace(b)) => a.is(b),
            (ValueType.AtomicOrdering, ValueType.AtomicOrdering) => true,
            (ValueType.AtomicPlace(_) | ValueType.AtomicOrdering, _) | (_, ValueType.AtomicPlace(_) | ValueType.AtomicOrdering) => false,
            (ValueType.ByteSlicePointer(a), ValueType.ByteSlicePointer(b)) => a as u32 == b as u32,
            (ValueType.Pointer(_) | ValueType.ByteSlicePointer(_), _) | (_, ValueType.Pointer(_) | ValueType.ByteSlicePointer(_)) => false,
            (ValueType.StaticBytes, _) | (_, ValueType.StaticBytes) => false,
            (ValueType.BorrowedBytes, _) | (_, ValueType.BorrowedBytes) => false,
            (ValueType.BorrowedProducts(_), _) | (_, ValueType.BorrowedProducts(_)) => false,
            (ValueType.ByteArray(_), _) | (_, ValueType.ByteArray(_)) => false,
            (ValueType.Product(_), _) | (_, ValueType.Product(_)) => false,
            (ValueType.Enumeration(_), _) | (_, ValueType.Enumeration(_)) => false,
            (ValueType.Integer(a), ValueType.Integer(b)) => {
                var a_root = self.root_of(a)
                var b_root = self.root_of(b)
                if a_root == b_root { return true }
                if self.entries[a_root].size < self.entries[b_root].size {
                    let swap = a_root
                    a_root = b_root
                    b_root = swap
                }
                let a_type = self.entries[a_root].scalar
                let b_type = self.entries[b_root].scalar
                if let present(a_scalar) = a_type, let present(b_scalar) = b_type, !a_scalar.is(b_scalar) {
                    return false
                }
                self.entries[b_root].parent = a_root
                let size = self.entries[b_root].size
                self.entries[a_root].size += size
                if a_type.is_none() { self.entries[a_root].scalar = b_type }
                true
            }
        }
    }
}

type Context<region r> {
    source: read SourceFile from r
    sources: read List<SourceModule> from r
    owner: FunctionId
    declarations: read List<Declarations> from r
    layouts: read List<List<ProductState>> from r
    constants: read List<Constant> from r
    mounts: read Map<List<u8>, usize> from r
    package_mounts: read List<Map<List<u8>, usize>> from r
    libraries: read Map<List<u8>, usize> from r
    type_arguments: read [GenericArgument] from r
    tuples: read Map<List<(usize, usize, usize)>, ProductId> from r
}

extend<region r> Context<region r> {
    fn owns_value(value: ValueType?): bool {
        match value {
            present(ValueType.Product(id)) => !self.declarations[id.module_index].products[id.index].copyable,
            present(ValueType.Enumeration(id)) => !self.declarations[id.module_index].enumerations[id.index].copyable,
            present(ValueType.Optional(payload)) => self.owns_value(present(ValueType.from_data(payload.value_type()))),
            present(ValueType.Outcome(outcome)) =>
                self.owns_value(present(ValueType.from_data(outcome.ok.value_type()))) ||
                self.owns_value(present(ValueType.from_data(outcome.err.value_type()))),
            _ => false
        }
    }

    fn format_parameter(binding: Binding): bool {
        if let Binding.Parameter(index) = binding {
            let function = read self.declarations[self.owner.module_index].functions[self.owner.index]
            for slot in function.format_parameters.as_slice() {
                if slot == index { return true }
            }
        }
        false
    }

    fn resolve(read body: Body, read spelling: List<u8>): Local? {
        if body.required_constant { return none }
        if let present(symbol) = body.symbols.get(spelling) {
            let visible = body.visible[*symbol]
            if visible != 0usize { return present(body.bindings[visible - 1usize]) }
        }
        let scope = read self.declarations[self.owner.module_index]
        let origin = scope.parameter_owners[self.owner.index]
        let present(index) = scope.parameters[origin].get(spelling) else { return none }
        let index = *index
        if !self.type_arguments.is_empty() {
            let header = read scope.function_headers[origin]
            if let GenericType.DirectCallback(slot, _) = header.generics.as_view().or_panic().parameters[index],
                let GenericArgument.DirectCallback(target) = self.type_arguments[slot] {
                return present(Local(none, Binding.DirectCallbackParameter(target), false))
            }
        }
        let parameters = read scope.functions[self.owner.index].parameters
        if index >= parameters.len() { return none }
        let parameter = parameters[index]
        if let DataType.ReadOptionalCell(payload) = parameter {
            return present(Local(none, Binding.OptionalCellParameter(index, payload), false))
        }
        let exclusive_descriptor = if let DataType.ExclusiveByteDescriptor(_, _) = parameter { true } else { false }
        present(Local(present(ValueType.from_data(parameter)), Binding.Parameter(index),
            parameter.is(DataType.MutableBytes(SliceBacking.Anonymous)) || exclusive_descriptor ||
                (parameter.stored_type().is_present() && !parameter.is_read_place())))
    }
}

fn unsupported(span: Span): CheckError {
    CheckError(CheckPhase.Feature, span, "native semantic checking does not support this construct yet")
}

fn node(read parsed: Parsed, id: NodeId): SyntaxNode {
    parsed.nodes[id.index as usize]
}

fn child(read parsed: Parsed, parent: SyntaxNode, index: u32): NodeId {
    parsed.children[(parent.children.begin + index) as usize]
}

fn name(read bytes: [u8], read parsed: Parsed, item: SyntaxNode): List<u8> throws CheckError {
    let present(identifier) = parsed.tokens[item.tokens.begin as usize].identifier(bytes) else {
        throw unsupported(item.span)
    }
    identifier
}

fn root_node(read parsed: Parsed): SyntaxNode throws CheckError {
    let present(root_id) = parsed.root else { throw unsupported(Span(0, 0, 0)) }
    let root = node(parsed, root_id)
    if parsed.diagnostics.error_count != 0 { throw unsupported(root.span) }
    root
}

pub fn active_items(read bytes: [u8], read parsed: Parsed, read features: List<String>,
    debug_assertions: bool = true, body: NodeId? = none): List<ActiveItem> throws CheckError {
    let root = if let present(id) = body { node(parsed, id) } else { try root_node(parsed) }
    var items = List<ActiveItem>()
    for index in root.children.begin..root.children.end {
        let id = parsed.children[index as usize]
        let item = node(parsed, id)
        let count = item.children.end - item.children.begin
        var offset = 0u32
        var active = true
        var unsupported_attribute: Span? = none
        var tracking: Span? = none
        while offset < count {
            let attribute = node(parsed, child(parsed, item, offset))
            if !attribute.kind.is(NodeKind.Attribute) { break }
            let identifier = node(parsed, child(parsed, attribute, 0))
            let spelling = read bytes[identifier.span.begin as usize..identifier.span.end as usize]
            if spelling == b"track_caller" {
                if tracking.is_none() { tracking = present(attribute.span) }
                offset += 1u32
                continue
            }
            if item.kind.is(NodeKind.Function) &&
                (spelling == b"test" || spelling == b"bench" || spelling == b"ignore" || spelling == b"should_panic" ||
                 spelling == b"inline") {
                offset += 1u32
                continue
            }
            if (item.kind.is(NodeKind.Product) || item.kind.is(NodeKind.Enumeration)) && spelling == b"layout" {
                offset += 1u32
                continue
            }
            if item.kind.is(NodeKind.Extension) && spelling == b"fallback" {
                offset += 1u32
                continue
            }
            if spelling != b"cfg" {
                if unsupported_attribute.is_none() { unsupported_attribute = present(attribute.span) }
                offset += 1u32
                continue
            }
            let included = try cfg_attribute(bytes, parsed, attribute, features, debug_assertions)
            active = active && included
            offset += 1u32
        }
        if active {
            if let present(span) = unsupported_attribute { throw unsupported(span) }
            if let present(span) = tracking {
                if item.kind.is(NodeKind.Foreign) { throw tracking_requires_native(span) }
                if !item.kind.is(NodeKind.Function) {
                    throw CheckError(CheckPhase.Feature, span, "attribute 'track_caller' requires its implementation")
                }
                for position in offset..count {
                    let part = node(parsed, child(parsed, item, position))
                    if part.kind.is(NodeKind.Visibility) { continue }
                    if !part.kind.is(NodeKind.Modifier) { break }
                    let token = parsed.tokens[part.tokens.begin as usize].span
                    if read bytes[token.begin as usize..token.end as usize] == b"async" {
                        throw tracking_requires_native(span)
                    }
                }
            }
            items.push(ActiveItem(id, offset, false))
        }
    }
    items
}

fn test_attribute_text(read bytes: [u8], read parsed: Parsed, attribute: SyntaxNode,
    panic_attribute: bool): List<u8> throws CheckError {
    if attribute.children.end - attribute.children.begin == 1u32 { return List<u8>() }
    let arguments = node(parsed, child(parsed, attribute, 1u32))
    var text: Span? = none
    for index in (arguments.tokens.begin + 1u32)..(arguments.tokens.end - 1u32) {
        let token = parsed.tokens[index as usize]
        if token.kind.is(Kind.Space) || token.kind.is(Kind.Comment) || token.kind.is(Kind.Newline) { continue }
        if text.is_present() || !token.kind.is(Kind.Text) || token.span.end - token.span.begin < 2u32 {
            if panic_attribute {
                throw CheckError(CheckPhase.Attribute, attribute.span, "attribute '@should_panic' takes at most one constant text argument")
            }
            throw CheckError(CheckPhase.Attribute, attribute.span, "attribute '@ignore' takes at most one constant text argument")
        }
        text = present(token.span)
    }
    if let present(span) = text {
        return bytes[span.begin as usize + 1usize..span.end as usize - 1usize].to_vec()
    }
    List<u8>()
}

pub fn prepare_test_functions(mut sources: List<SourceModule>, package_index: usize,
    original_entry_end: u32? = none): List<TestFunction> throws CheckError {
    let replace_main = original_entry_end.is_none()
    let cutoff = original_entry_end.or(0u32)
    var module_names = Map<usize, List<u8>>()
    for owner in 0usize..sources.len() {
        if sources[owner].package_index != package_index { continue }
        var names = sources[owner].modules.keys()
        while let present(spelling) = names.next() {
            let link = sources[owner].modules.get(spelling).or_panic()
            let _ = module_names.insert(link.index, spelling.as_slice().to_vec())
        }
    }
    var selected = List<(usize, List<ActiveItem>)>()
    var tests = List<TestFunction>()
    var test_modules = Set<usize>()
    for owner in 0usize..sources.len() {
        if sources[owner].package_index != package_index { continue }
        let source = source_file(sources, owner)
        let bytes = source.bytes.as_slice()
        let parsed = read source.syntax
        let root = sources[owner].parent.is_none()
        let original = read sources[owner].items
        var items = with_capacity<ActiveItem>(original.len())
        for declaration in original.as_slice() {
            let item = node(parsed, declaration.id)
            if !item.kind.is(NodeKind.Function) || (!root && declaration.offset == 0u32) {
                items.push(declaration)
                continue
            }
            var marker: bool? = none
            var ignored: List<u8>? = none
            var should_panic: List<u8>? = none
            for index in 0u32..declaration.offset {
                let attribute = node(parsed, child(parsed, item, index))
                let identifier = node(parsed, child(parsed, attribute, 0u32)).span
                let spelling = read bytes[identifier.begin as usize..identifier.end as usize]
                if spelling == b"test" || spelling == b"bench" {
                    if marker.is_present() {
                        throw CheckError(CheckPhase.Attribute, attribute.span, "a function is either '@test' or '@bench', once")
                    }
                    marker = present(spelling == b"bench")
                } else if spelling == b"ignore" {
                    ignored = present(try test_attribute_text(bytes, parsed, attribute, false))
                } else if spelling == b"should_panic" {
                    should_panic = present(try test_attribute_text(bytes, parsed, attribute, true))
                }
            }
            var offset = declaration.offset
            while true {
                let part = node(parsed, child(parsed, item, offset))
                if !part.kind.is(NodeKind.Visibility) && !part.kind.is(NodeKind.Modifier) { break }
                offset += 1u32
            }
            let identifier = node(parsed, child(parsed, item, offset))
            let spelling = try name(bytes, parsed, identifier)
            let active = if let present(bench) = marker {
                let parameters = node(parsed, child(parsed, item, offset + 1u32))
                let next = node(parsed, child(parsed, item, offset + 2u32))
                let unit = next.kind.is(NodeKind.Block) || next.kind.is(NodeKind.TypeEffect) ||
                    (next.kind.is(NodeKind.TypeName) && read bytes[next.span.begin as usize..next.span.end as usize] == b"Unit") ||
                    (next.kind.is(NodeKind.TypeTuple) && next.children.begin == next.children.end)
                if !parameters.kind.is(NodeKind.Parameters) || parameters.children.begin != parameters.children.end || (!unit && !bench) {
                    throw CheckError(CheckPhase.Attribute, item.span,
                        "'@test' and '@bench' functions are plain functions without parameters or generics; a '@test' function has no result other than Unit")
                }
                if bench && should_panic.is_present() {
                    throw CheckError(CheckPhase.Attribute, item.span, "'@should_panic' applies to '@test' functions")
                }
                var fallible = false
                for position in (item.children.begin + offset + 2u32)..item.children.end {
                    if node(parsed, parsed.children[position as usize]).kind.is(NodeKind.TypeEffect) { fallible = true; break }
                }
                var path = List<List<u8>>()
                path.push(spelling.as_slice().to_vec())
                var scope = owner
                while let present(parent) = sources[scope].parent {
                    path.push(module_names.get(scope).or_panic().as_slice().to_vec())
                    let _ = test_modules.insert(scope)
                    scope = parent
                }
                path.reverse()
                let ignored_flag = ignored.is_present()
                let panic_flag = should_panic.is_present()
                tests.push(TestFunction(take path, item.span, bench, ignored_flag, panic_flag, fallible,
                    (take ignored).or(List<u8>()), (take should_panic).or(List<u8>())))
                ActiveItem(declaration.id, declaration.offset, true)
            } else {
                if ignored.is_present() || should_panic.is_present() {
                    throw CheckError(CheckPhase.Attribute, item.span, "'@ignore' and '@should_panic' need '@test' or '@bench' on the same function")
                }
                declaration
            }
            if root && spelling.as_slice() == b"main" && (replace_main || item.span.begin < cutoff) { continue }
            items.push(active)
        }
        selected.push((owner, take items))
    }
    for scope in 0usize..sources.len() {
        if !test_modules.contains(scope) { continue }
        let parent_link = sources[scope].parent
        let parent = parent_link.or_panic()
        let spelling = module_names.remove(scope).or_panic()
        let _ = sources[parent].modules.insert(take spelling, ModuleLink(scope, ModuleVisibility.Internal))
    }
    for entry in take selected {
        let (owner, items) = take entry
        sources[owner].items = take items
    }
    tests
}

fn cfg_attribute(read bytes: [u8], read parsed: Parsed, attribute: SyntaxNode,
    read features: List<String>, debug_assertions: bool): bool throws CheckError {
    if attribute.children.end - attribute.children.begin != 2u32 {
        throw CheckError(CheckPhase.Attribute, attribute.span, "cfg requires one predicate")
    }
    let arguments = node(parsed, child(parsed, attribute, 1))
    if !arguments.kind.is(NodeKind.TokenTree) {
        throw CheckError(CheckPhase.Attribute, attribute.span, "cfg requires one predicate")
    }
    let tokens = read parsed.tokens.as_slice()[arguments.tokens.begin as usize..arguments.tokens.end as usize]
    try cfg.included(bytes, tokens, features, debug_assertions, attribute.span)
}

fn module_declaration(read source: SourceFile, item: SyntaxNode, offset: u32): ModuleDeclaration throws CheckError {
    let bytes = source.bytes.as_slice()
    let parsed = read source.syntax
    let first = node(parsed, child(parsed, item, offset))
    let has_visibility = first.kind.is(NodeKind.Visibility)
    let visibility = if !has_visibility { ModuleVisibility.Private } else {
        let token = parsed.tokens[first.tokens.begin as usize]
        if read bytes[token.span.begin as usize..token.span.end as usize] == b"internal" { ModuleVisibility.Internal }
        else if read bytes[first.span.begin as usize..first.span.end as usize] == b"pub" { ModuleVisibility.Public }
        else { ModuleVisibility.Parent }
    }
    let name_offset = offset + if has_visibility { 1u32 } else { 0u32 }
    let count = item.children.end - item.children.begin
    let body = if count == name_offset + 2u32 {
        let id = child(parsed, item, name_offset + 1u32)
        if !node(parsed, id).kind.is(NodeKind.ModuleBody) { throw unsupported(item.span) }
        present(id)
    } else {
        if count != name_offset + 1u32 { throw unsupported(item.span) }
        none
    }
    let identifier = node(parsed, child(parsed, item, name_offset))
    if !identifier.kind.is(NodeKind.Name) { throw unsupported(item.span) }
    ModuleDeclaration(try name(bytes, parsed, identifier), item.span, visibility, body)
}

pub fn module_declarations(read sources: List<SourceModule>, owner: usize): List<ModuleDeclaration> throws CheckError {
    let source = source_file(sources, owner)
    var result = List<ModuleDeclaration>()
    for declaration in sources[owner].items.as_slice() {
        let item = node(source.syntax, declaration.id)
        if item.kind.is(NodeKind.ModuleDeclaration) {
            let nested = try module_declaration(source, item, declaration.offset)
            if let ModuleVisibility.Parent = nested.visibility, sources[owner].parent.is_none() {
                throw CheckError(CheckPhase.Name, nested.span, "'pub parent' needs a parent module; the package root has none")
            }
            result.push(take nested)
        }
    }
    result
}

pub fn refresh_inline_items(mut sources: List<SourceModule>, file: usize, read features: List<String>,
    debug_assertions: bool): Unit throws CheckError {
    var pending = List<usize>()
    let root = file
    pending.push(root)
    while let present(owner) = pending.pop() {
        let declarations = try module_declarations(sources, owner)
        for declaration in take declarations {
            let present(body) = declaration.body else { continue }
            let present(link) = declared_module(sources, owner, declaration.name) else { throw unsupported(declaration.span) }
            if sources[link.index].file != file { throw unsupported(declaration.span) }
            let source = source_file(sources, file)
            let items = try active_items(source.bytes.as_slice(), source.syntax, features, debug_assertions, present(body))
            sources[link.index].items = take items
            pending.push(link.index)
        }
    }
}

pub fn library_references(read source: SourceFile, read items: List<ActiveItem>): List<(LibraryRoot, Span)> {
    let bytes = source.bytes.as_slice()
    let parsed = read source.syntax
    var references = List<(LibraryRoot, Span)>()
    var seen = 0u32
    for declaration in items.as_slice() {
        let item = node(parsed, declaration.id)
        if item.kind.is(NodeKind.MacroDefinition) || item.kind.is(NodeKind.ModuleDeclaration) { continue }
        if item.kind.is(NodeKind.Import) {
            let first = node(parsed, child(parsed, item, declaration.offset))
            let offset = declaration.offset + if first.kind.is(NodeKind.Visibility) { 1u32 } else { 0u32 }
            let path = node(parsed, child(parsed, item, offset))
            if !path.kind.is(NodeKind.ImportPath) { continue }
            let head = node(parsed, child(parsed, path, 0))
            let token = parsed.tokens[head.tokens.begin as usize]
            if let present(root) = token_library_root(bytes, token.kind, token.span) {
                let bit = 1u32 << (root as u32)
                if (seen & bit) == 0u32 { references.push((root, head.span)); seen |= bit }
            }
            continue
        }
        let start = if declaration.offset == 0u32 { item.tokens.begin }
            else { node(parsed, child(parsed, item, declaration.offset - 1u32)).tokens.end }
        var previous: LibraryRoot? = none
        var previous_span = item.span
        var dotted = false
        for index in start..item.tokens.end {
            let token = parsed.tokens[index as usize]
            if token.kind.is(Kind.Space) || token.kind.is(Kind.Comment) || token.kind.is(Kind.Newline) { continue }
            let dot = token.kind.is(Kind.Symbol) && read bytes[token.span.begin as usize..token.span.end as usize] == b"."
            if dot {
                if let present(root) = previous {
                    let bit = 1u32 << (root as u32)
                    if (seen & bit) == 0u32 { references.push((root, previous_span)); seen |= bit }
                }
            }
            previous = if dotted { none } else { token_library_root(bytes, token.kind, token.span) }
            previous_span = token.span
            dotted = dot
        }
    }
    references
}

fn token_library_root(read bytes: [u8], kind: Kind, span: Span): LibraryRoot? {
    if kind.is(Kind.Word) {
        library_root(read bytes[span.begin as usize..span.end as usize])
    } else if kind.is(Kind.QuotedWord) {
        library_root(read bytes[span.begin as usize + 1usize..span.end as usize - 1usize])
    } else { none }
}

fn scalar_type(read bytes: [u8], annotation: SyntaxNode): Scalar throws CheckError {
    if !annotation.kind.is(NodeKind.TypeName) || annotation.children.end - annotation.children.begin != 1u32 {
        throw unsupported(annotation.span)
    }
    try scalar_spelling(bytes, annotation.span)
}

fn scalar_spelling(read bytes: [u8], span: Span): Scalar throws CheckError {
    let present(scalar) = primitive_scalar(read bytes[span.begin as usize..span.end as usize]) else {
        throw unsupported(span)
    }
    scalar
}

fn primitive_scalar(read spelling: [u8]): Scalar? {
    if read spelling == b"bool" { present(Scalar.Bool) }
    else if read spelling == b"char" { present(Scalar.Char) }
    else if read spelling == b"Unit" { present(Scalar.Unit) }
    else if read spelling == b"f32" { present(Scalar.F32) }
    else if read spelling == b"f64" { present(Scalar.F64) }
    else { integer_type(spelling) }
}

fn floating_literal(read spelling: [u8], expected: ValueType?, span: Span): (Scalar, u64) throws CheckError {
    var end = spelling.len()
    var suffix: Scalar? = none
    if end >= 3usize && spelling[end - 3usize] == b'f' {
        if spelling[end - 2usize] == b'3' && spelling[end - 1usize] == b'2' {
            suffix = present(Scalar.F32)
            end -= 3usize
        } else if spelling[end - 2usize] == b'6' && spelling[end - 1usize] == b'4' {
            suffix = present(Scalar.F64)
            end -= 3usize
        }
    }
    let scalar = if let present(explicit) = suffix { explicit }
        else if let present(ValueType.Concrete(Scalar.F32)) = expected { Scalar.F32 }
        else { Scalar.F64 }
    var clean = with_capacity<u8>(end)
    for index in 0usize..end {
        let byte = spelling[index]
        if byte == b'_' { continue }
        clean.push(byte)
    }
    let text = unsafe { from_utf8_unchecked(clean.as_slice()) }
    if scalar.is(Scalar.F32) {
        let success(value) = capture f32.(FromStr).from_str(text) else {
            throw CheckError(CheckPhase.Lex, span, "invalid floating-point literal")
        }
        (Scalar.F32, value.to_bits() as u64)
    } else {
        let success(value) = capture f64.(FromStr).from_str(text) else {
            throw CheckError(CheckPhase.Lex, span, "invalid floating-point literal")
        }
        (Scalar.F64, value.to_bits())
    }
}

fn atomic_name(read sources: List<SourceModule>, read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, annotation: SyntaxNode, read member: [u8]): bool throws CheckError {
    if !annotation.kind.is(NodeKind.TypeName) || annotation.children.end - annotation.children.begin != 4u32 { return false }
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let root = try name(bytes, parsed, node(parsed, child(parsed, annotation, 0u32)))
    if root.as_slice() != b"core" || mounts.contains_key(root) || shadows_library(sources, owner, root) ||
        !libraries.contains_key(root) { return false }
    (try name(bytes, parsed, node(parsed, child(parsed, annotation, 1u32)))).as_slice() == b"sync" &&
        (try name(bytes, parsed, node(parsed, child(parsed, annotation, 2u32)))).as_slice() == b"atomic" &&
        (try name(bytes, parsed, node(parsed, child(parsed, annotation, 3u32)))).as_slice() == member
}

fn atomic_scalar(read bytes: [u8], read parsed: Parsed, arguments: SyntaxNode): Scalar throws CheckError {
    if arguments.children.end - arguments.children.begin != 1u32 { throw unsupported(arguments.span) }
    let ty = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
    if !ty.kind.is(NodeKind.TypeName) || ty.children.end - ty.children.begin != 1u32 { throw unsupported(ty.span) }
    let present(scalar) = primitive_scalar(read bytes[ty.span.begin as usize..ty.span.end as usize]) else {
        throw unsupported(ty.span)
    }
    if !scalar.has_scalar_storage() { throw unsupported(ty.span) }
    scalar
}

fn atomic_annotation(read sources: List<SourceModule>, read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, annotation: SyntaxNode): Scalar? throws CheckError {
    if !annotation.kind.is(NodeKind.TypeApply) { return none }
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let base = node(parsed, child(parsed, annotation, 0u32))
    if !(try atomic_name(sources, mounts, libraries, owner, base, b"AtomicPtr")) { return none }
    present(try atomic_scalar(source.bytes.as_slice(), parsed, node(parsed, child(parsed, annotation, 1u32))))
}

fn optional_cell_annotation(read sources: List<SourceModule>, read mounts: Map<List<u8>, usize>,
    read libraries: Map<List<u8>, usize>, owner: usize, annotation: SyntaxNode): NodeId? throws CheckError {
    if !annotation.kind.is(NodeKind.TypeApply) { return none }
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let base = node(parsed, child(parsed, annotation, 0u32))
    let bytes = source.bytes.as_slice()
    let core_name = b"core".to_vec()
    if !base.kind.is(NodeKind.TypeName) || base.children.end - base.children.begin != 3u32 ||
        mounts.contains_key(core_name) || shadows_library(sources, owner, core_name) || !libraries.contains_key(core_name) { return none }
    if (try name(bytes, parsed, node(parsed, child(parsed, base, 0u32)))).as_slice() != b"core" ||
        (try name(bytes, parsed, node(parsed, child(parsed, base, 1u32)))).as_slice() != b"cell" ||
        (try name(bytes, parsed, node(parsed, child(parsed, base, 2u32)))).as_slice() != b"UnsafeCell" { return none }
    let arguments = node(parsed, child(parsed, annotation, 1u32))
    if arguments.children.end - arguments.children.begin != 1u32 { throw unsupported(arguments.span) }
    let optional = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
    if !optional.kind.is(NodeKind.TypeOptional) { throw unsupported(optional.span) }
    present(child(parsed, optional, 0u32))
}

fn ref_cell_application(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, annotation: SyntaxNode): (usize, SyntaxNode)? throws CheckError {
    if !annotation.kind.is(NodeKind.TypeApply) { return none }
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let base = node(parsed, child(parsed, annotation, 0u32))
    if !base.kind.is(NodeKind.TypeName) || base.children.end - base.children.begin != 3u32 { return none }
    let root = try name(bytes, parsed, node(parsed, child(parsed, base, 0u32)))
    if root.as_slice() != b"core" || mounts.contains_key(root) || shadows_library(sources, owner, root) ||
        imported_module(declarations, owner, root).is_present() { return none }
    let present(core) = libraries.get(root) else { return none }
    if (try name(bytes, parsed, node(parsed, child(parsed, base, 1u32)))).as_slice() != b"cell" ||
        (try name(bytes, parsed, node(parsed, child(parsed, base, 2u32)))).as_slice() != b"RefCell" { return none }
    let arguments = node(parsed, child(parsed, annotation, 1u32))
    if arguments.children.end - arguments.children.begin != 1u32 {
        throw CheckError(CheckPhase.Type, arguments.span, "storage type requires one payload type")
    }
    present((*core, try generic_type_argument(parsed, child(parsed, arguments, 0u32))))
}

fn product_pointee(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    from: usize, self_type: ProductId?, annotation: SyntaxNode): Pointee throws CheckError {
    if annotation.kind.is(NodeKind.TypeApply) || annotation.kind.is(NodeKind.TypeTuple) {
        if let present(id) = declarations[from].product_applications.get(annotation.span.begin) {
            return Pointee.Product(*id)
        }
        if let present(id) = declarations[from].enum_applications.get(annotation.span.begin) {
            return Pointee.Enumeration(*id)
        }
        throw unsupported(annotation.span)
    }
    let source = source_file(sources, from)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    if annotation.kind.is(NodeKind.TypeProjection) {
        return Pointee.Scalar(try declarations[from].interfaces.scalar_annotation(bytes, parsed, annotation))
    }
    if !annotation.kind.is(NodeKind.TypeName) { throw unsupported(annotation.span) }
    let end = annotation.children.end - 1u32
    if end == annotation.children.begin {
        let spelling = read bytes[annotation.span.begin as usize..annotation.span.end as usize]
        if let present(scalar) = primitive_scalar(spelling) { return Pointee.Scalar(scalar) }
        if spelling == b"Self", let present(owner) = self_type { return Pointee.Product(owner) }
    }
    let present(target) = try annotation_nominal(sources, declarations, mounts, libraries, from, annotation) else {
        throw unsupported(annotation.span)
    }
    if let NominalType.Alias(id) = target {
        let AliasState.Resolved(pointee) = declarations[id.module_index].aliases[id.index].state else {
            panic("type alias was not resolved")
        }
        return pointee
    }
    try concrete_nominal(declarations, target, annotation.span)
}

fn concrete_nominal(read declarations: List<Declarations>, target: NominalType, span: Span): Pointee throws CheckError {
    if let NominalType.Product(id) = target, !declarations[id.module_index].products[id.index].parameters.is_empty() {
        throw unsupported(span)
    }
    if let NominalType.Enumeration(id) = target {
        let item = read declarations[id.module_index].enumerations[id.index]
        if !item.parameters.is_empty() || !item.regions.is_empty() { throw unsupported(span) }
    }
    try target.pointee(span)
}

fn annotation_nominal(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    from: usize, annotation: SyntaxNode): NominalType? throws CheckError {
    let source = source_file(sources, from)
    let parsed = read source.syntax
    let end = annotation.children.end - 1u32
    let present(scope) = try import_scope(sources, declarations, mounts, libraries, from, annotation, end) else {
        throw CheckError(CheckPhase.Name, annotation.span, "unresolved or inaccessible type namespace")
    }
    let identifier = node(parsed, parsed.children[end as usize])
    let spelling = try name(source.bytes.as_slice(), parsed, identifier)
    let accessible = inside_module(sources, from, scope)
    if let present(target) = declarations[scope].type_names.get(spelling) {
        if !visible_at(sources, scope, from, target.visibility(declarations)) {
            throw CheckError(CheckPhase.Name, annotation.span, "type is private")
        }
        return present(*target)
    }
    if let present(imported) = declarations[scope].imports.get(spelling) {
        let binding = *imported
        if let present(target) = binding.nominal {
            if !accessible && !binding.nominal_exported {
                throw CheckError(CheckPhase.Name, annotation.span, "type import is private")
            }
            return present(target)
        }
    }
    none
}

fn byte_slice_annotation(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode): bool {
    if !annotation.kind.is(NodeKind.TypeSlice) || annotation.children.end - annotation.children.begin != 1u32 { return false }
    let element = node(parsed, child(parsed, annotation, 0u32)).span
    read bytes[element.begin as usize..element.end as usize] == b"u8"
}

fn byte_slice_parameter(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode, read access: [u8]): DataType? {
    if !byte_slice_annotation(bytes, parsed, annotation) { return none }
    if read access == b"read" { return present(DataType.BorrowedBytes) }
    if read access == b"mut" { return present(DataType.MutableBytes(SliceBacking.Anonymous)) }
    none
}

fn sourced_borrow(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode,
    read mode: [u8]): (SyntaxNode, SyntaxNode)? throws CheckError {
    if !annotation.kind.is(NodeKind.TypeSources) || annotation.children.end - annotation.children.begin != 2u32 { return none }
    let view = node(parsed, child(parsed, annotation, 0u32))
    if !view.kind.is(NodeKind.TypeBorrow) || view.children.end - view.children.begin != 1u32 { return none }
    let access = try operator_span(parsed, view)
    if read bytes[access.begin as usize..access.end as usize] != mode { return none }
    present((node(parsed, child(parsed, view, 0u32)), node(parsed, child(parsed, annotation, 1u32))))
}

fn static_read_pointee(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode): SyntaxNode? throws CheckError {
    let present((pointee, origin)) = try sourced_borrow(bytes, parsed, annotation, b"read") else { return none }
    if read bytes[origin.span.begin as usize..origin.span.end as usize] == b"static" { present(pointee) } else { none }
}

fn field_effect_payload(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    from: usize, self_type: ProductId?, annotation: SyntaxNode): EffectPayload throws CheckError {
    let parsed = read source_file(sources, from).syntax
    if annotation.kind.is(NodeKind.TypeOptional) {
        let inner = node(parsed, child(parsed, annotation, 0u32))
        return match try product_pointee(sources, declarations, mounts, libraries, from, self_type, inner) {
            Pointee.Scalar(Scalar.Never) => { throw unsupported(inner.span) },
            Pointee.Scalar(scalar) => EffectPayload.OptionalScalar(scalar),
            Pointee.Product(target) => EffectPayload.OptionalProduct(target),
            Pointee.Enumeration(target) => EffectPayload.OptionalEnumeration(target)
        }
    }
    match try product_pointee(sources, declarations, mounts, libraries, from, self_type, annotation) {
        Pointee.Scalar(Scalar.Never) => { throw unsupported(annotation.span) },
        Pointee.Scalar(scalar) => EffectPayload.Scalar(scalar),
        Pointee.Product(target) => EffectPayload.Product(target),
        Pointee.Enumeration(target) => EffectPayload.Enumeration(target)
    }
}

fn product_field_type(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    from: usize, self_type: ProductId?, annotation: SyntaxNode): FieldType throws CheckError {
    let source = source_file(sources, from)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    if byte_slice_annotation(bytes, parsed, annotation) { return FieldType.ByteTail }
    if annotation.kind.is(NodeKind.TypeArray) {
        return FieldType.Array(try scalar_array_annotation(bytes, parsed, annotation))
    }
    if annotation.kind.is(NodeKind.TypeCallable) {
        let present(id) = declarations[from].callable_types.get(annotation.span.begin) else { throw unsupported(annotation.span) }
        return FieldType.Callable(*id)
    }
    if annotation.kind.is(NodeKind.TypeOutcome) {
        let arguments = node(parsed, child(parsed, annotation, 1u32))
        if arguments.children.end - arguments.children.begin != 2u32 { throw unsupported(annotation.span) }
        let ok_node = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
        let err_node = try generic_type_argument(parsed, child(parsed, arguments, 1u32))
        let ok = try field_effect_payload(sources, declarations, mounts, libraries, from, self_type, ok_node)
        let err = try field_effect_payload(sources, declarations, mounts, libraries, from, self_type, err_node)
        return FieldType.Outcome(OutcomeType(ok, err))
    }
    if annotation.kind.is(NodeKind.TypeOptional) {
        let inner = node(parsed, child(parsed, annotation, 0u32))
        let payload = match try product_pointee(sources, declarations, mounts, libraries, from, self_type, inner) {
            Pointee.Scalar(Scalar.Never) => { throw unsupported(inner.span) },
            Pointee.Scalar(scalar) => mettle_types.CopyPayload.Scalar(scalar),
            Pointee.Product(target) => {
                let header = read declarations[target.module_index].products[target.index]
                if !header.copyable { throw CheckError(CheckPhase.Type, inner.span, "Optional field payload is not Copy") }
                if header.c_layout { throw unsupported(inner.span) }
                mettle_types.CopyPayload.Product(target)
            },
            Pointee.Enumeration(target) => {
                let header = read declarations[target.module_index].enumerations[target.index]
                if !header.copyable { throw CheckError(CheckPhase.Type, inner.span, "Optional field payload is not Copy") }
                if header.representation.tag().is_none() || header.has_payloads { throw unsupported(inner.span) }
                mettle_types.CopyPayload.Enumeration(target)
            }
        }
        return FieldType.Optional(payload)
    }
    if let present((pointee, origin)) = try sourced_borrow(bytes, parsed, annotation, b"mut") {
        let present(owner) = self_type else { throw unsupported(annotation.span) }
        let header = read declarations[owner.module_index].products[owner.index]
        if !byte_slice_annotation(bytes, parsed, pointee) || header.regions.len() != 1usize {
            throw unsupported(annotation.span)
        }
        if !header.regions.contains_key(try name(bytes, parsed, origin)) {
            throw CheckError(CheckPhase.Region, origin.span, "unknown region or view source")
        }
        if header.copyable {
            throw CheckError(CheckPhase.Type, annotation.span, "a Copy product cannot store an exclusive view")
        }
        if header.c_layout || header.members.children.end - header.members.children.begin != 1u32 {
            throw unsupported(annotation.span)
        }
        return FieldType.MutableRegionBytes
    }
    if let present((pointee, origin)) = try sourced_borrow(bytes, parsed, annotation, b"read") {
        if read bytes[origin.span.begin as usize..origin.span.end as usize] == b"static" {
            if byte_slice_annotation(bytes, parsed, pointee) { return FieldType.StaticBytes }
            if pointee.kind.is(NodeKind.TypeName),
                let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts, libraries, from, pointee) {
                return FieldType.StaticText
            }
        } else if let present(owner) = self_type, pointee.kind.is(NodeKind.TypeSlice) {
            let header = read declarations[owner.module_index].products[owner.index]
            let region_name = try name(bytes, parsed, origin)
            let present(binder) = header.regions.get(region_name) else {
                throw CheckError(CheckPhase.Region, annotation.span, "unknown region or view source")
            }
            let element = node(parsed, child(parsed, pointee, 0u32))
            return FieldType.RegionSlice(try product_pointee(sources, declarations, mounts, libraries, from, self_type, element), *binder)
        }
    }
    if !annotation.kind.is(NodeKind.TypePointer) {
        return match try product_pointee(sources, declarations, mounts, libraries, from, self_type, annotation) {
            Pointee.Scalar(scalar) => FieldType.Scalar(scalar),
            Pointee.Product(target) => FieldType.Product(target),
            Pointee.Enumeration(target) => FieldType.Enumeration(target)
        }
    }
    let present(index) = annotation.operation else { throw unsupported(annotation.span) }
    let operation = parsed.tokens[index as usize]
    let access = if read bytes[operation.span.begin as usize..operation.span.end as usize] == b"mut" {
        PointerAccess.Mut
    } else { PointerAccess.Read }
    let pointee = node(parsed, child(parsed, annotation, 0u32))
    FieldType.ThinPointer(access, try product_pointee(sources, declarations, mounts, libraries, from, self_type, pointee))
}

fn layout_representation(read bytes: [u8], read parsed: Parsed, item: SyntaxNode, end: u32): Span? throws CheckError {
    var representation: Span? = none
    for index in 0u32..end {
        let attribute = node(parsed, child(parsed, item, index))
        let identifier = node(parsed, child(parsed, attribute, 0u32))
        if read bytes[identifier.span.begin as usize..identifier.span.end as usize] != b"layout" { continue }
        if representation.is_present() {
            throw CheckError(CheckPhase.Attribute, attribute.span, "duplicate singleton attribute 'layout'")
        }
        if attribute.children.end - attribute.children.begin != 2u32 {
            throw CheckError(CheckPhase.Attribute, attribute.span, "layout requires comma-separated representations")
        }
        let arguments = node(parsed, child(parsed, attribute, 1u32))
        if !arguments.kind.is(NodeKind.TokenTree) { throw unsupported(attribute.span) }
        for token_index in arguments.tokens.begin + 1u32..arguments.tokens.end - 1u32 {
            let token = parsed.tokens[token_index as usize]
            if token.kind.is(Kind.Space) || token.kind.is(Kind.Comment) || token.kind.is(Kind.Newline) { continue }
            if representation.is_present() { throw unsupported(token.span) }
            representation = present(token.span)
        }
        if representation.is_none() {
            throw CheckError(CheckPhase.Attribute, attribute.span, "layout requires comma-separated representations")
        }
    }
    representation
}

fn nominal_header(read bytes: [u8], read parsed: Parsed, item: SyntaxNode, start: u32,
    has_parent: bool): (u32, ModuleVisibility, bool) throws CheckError {
    let first = node(parsed, child(parsed, item, start))
    let visibility = try item_visibility(bytes, parsed, first, has_parent, item.span)
    var offset = start + (first.kind.is(NodeKind.Visibility) as u32)
    let modifier = node(parsed, child(parsed, item, offset))
    let copyable = modifier.kind.is(NodeKind.Modifier) &&
        read bytes[modifier.span.begin as usize..modifier.span.end as usize] == b"copy"
    if copyable { offset += 1u32 }
    (offset, visibility, copyable)
}

fn product_header(read bytes: [u8], read parsed: Parsed, declaration: ActiveItem, has_parent: bool): ProductHeader throws CheckError {
    let item = node(parsed, declaration.id)
    let c_layout = if let present(span) = try layout_representation(bytes, parsed, item, declaration.offset) {
        if read bytes[span.begin as usize..span.end as usize] != b"C" { throw unsupported(span) }
        true
    } else { false }
    let (offset, visibility, copyable) = try nominal_header(bytes, parsed, item, declaration.offset, has_parent)
    let identifier = node(parsed, child(parsed, item, offset))
    if !identifier.kind.is(NodeKind.Name) { throw unsupported(item.span) }
    var regions = Map<List<u8>, usize>()
    var type_parameters = List<ProductParameter>()
    var member_index = offset + 1u32
    if item.children.end - item.children.begin > member_index {
        let parameters = node(parsed, child(parsed, item, member_index))
        if parameters.kind.is(NodeKind.GenericParameters) {
            if c_layout { throw unsupported(parameters.span) }
            for position in parameters.children.begin..parameters.children.end {
                let parameter = node(parsed, parsed.children[position as usize])
                let spelling = try name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32)))
                if parameter.operation.is_present() {
                    let operation = try operator_span(parsed, parameter)
                    let word = read bytes[operation.begin as usize..operation.end as usize]
                    if word == b"region" {
                        if !type_parameters.is_empty() || parameter.children.end - parameter.children.begin != 1u32 {
                            throw unsupported(parameter.span)
                        }
                        let index = regions.len()
                        if regions.insert(take spelling, index).is_present() {
                            throw CheckError(CheckPhase.Region, parameter.span, "duplicate region parameter")
                        }
                    } else if word == b"const" {
                        let count = parameter.children.end - parameter.children.begin
                        if count < 2u32 || count > 3u32 { throw unsupported(parameter.span) }
                        let _ = try scalar_type(bytes, node(parsed, child(parsed, parameter, 1u32)))
                    } else { throw unsupported(parameter.span) }
                } else {
                    for prior in type_parameters.as_slice() {
                        if prior.name.as_slice() == spelling.as_slice() {
                            throw CheckError(CheckPhase.Name, parameter.span, "duplicate type parameter")
                        }
                    }
                    var bound: SyntaxNode? = none
                    var default_type: SyntaxNode? = none
                    for child_index in parameter.children.begin + 1u32..parameter.children.end {
                        let part = node(parsed, parsed.children[child_index as usize])
                        if part.kind.is(NodeKind.Bounds) { bound = present(part) }
                        else if part.kind.is(NodeKind.DefaultType) { default_type = present(node(parsed, child(parsed, part, 0u32))) }
                        else { throw unsupported(part.span) }
                    }
                    var unsized = false
                    if let present(bounds) = bound {
                        for at in bounds.children.begin..bounds.children.end {
                            let span = node(parsed, parsed.children[at as usize]).span
                            if read bytes[span.begin as usize..span.end as usize] == b"unsized" { unsized = true }
                        }
                    }
                    type_parameters.push(ProductParameter(take spelling, bound, default_type, unsized))
                }
            }
            member_index += 1u32
        }
    }
    if item.children.end - item.children.begin != member_index + 1u32 { throw unsupported(item.span) }
    let members = node(parsed, child(parsed, item, member_index))
    if !members.kind.is(NodeKind.Members) { throw unsupported(members.span) }
    var destructor: NodeId? = none
    for index in members.children.begin..members.children.end {
        let id = parsed.children[index as usize]
        let member = node(parsed, id)
        if !member.kind.is(NodeKind.Destructor) { continue }
        if copyable { throw CheckError(CheckPhase.Type, member.span, "a type with a destructor cannot be Copy") }
        if destructor.is_present() { throw CheckError(CheckPhase.Name, member.span, "duplicate destructor") }
        destructor = present(id)
    }
    ProductHeader(declaration.id, try name(bytes, parsed, identifier), members, take regions, take type_parameters,
        destructor, none, c_layout, copyable, visibility, none, none, 0u8)
}

fn product_member(read bytes: [u8], read parsed: Parsed, field: SyntaxNode): (List<u8>, SyntaxNode, bool) throws CheckError {
    if !field.kind.is(NodeKind.FieldDeclaration) { throw unsupported(field.span) }
    let first = node(parsed, child(parsed, field, 0u32))
    let exported = first.kind.is(NodeKind.Visibility)
    if exported && read bytes[first.span.begin as usize..first.span.end as usize] != b"pub" { throw unsupported(first.span) }
    let name_index = if exported { 1u32 } else { 0u32 }
    let identifier = node(parsed, child(parsed, field, name_index))
    if !identifier.kind.is(NodeKind.Name) || field.children.end - field.children.begin != name_index + 2u32 {
        throw unsupported(field.span)
    }
    (try name(bytes, parsed, identifier), node(parsed, child(parsed, field, name_index + 1u32)), exported)
}

fn check_template_field(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, owner: ProductId,
    annotation: SyntaxNode): Unit throws CheckError {
    let source = source_file(sources, owner.module_index)
    let parsed = read source.syntax
    if annotation.kind.is(NodeKind.TypePointer) {
        let pointee = node(parsed, child(parsed, annotation, 0u32))
        if pointee.kind.is(NodeKind.TypeApply) { throw unsupported(pointee.span) }
        try check_template_field(sources, declarations, mounts, libraries, owner, pointee)
    } else if annotation.kind.is(NodeKind.TypeApply) {
        let base = node(parsed, child(parsed, annotation, 0u32))
        let present(NominalType.Product(_)) = try annotation_nominal(sources, declarations, mounts, libraries,
            owner.module_index, base) else { throw unsupported(base.span) }
        let actuals = node(parsed, child(parsed, annotation, 1u32))
        for position in actuals.children.begin..actuals.children.end {
            let actual = try generic_type_argument(parsed, parsed.children[position as usize])
            try check_template_field(sources, declarations, mounts, libraries, owner, actual)
        }
    } else {
        if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32 {
            let spelling = try name(source.bytes.as_slice(), parsed, node(parsed, child(parsed, annotation, 0u32)))
            for parameter in declarations[owner.module_index].products[owner.index].parameters.as_slice() {
                if parameter.name.as_slice() == spelling.as_slice() { return }
            }
        }
        let _ = try product_pointee(sources, declarations, mounts, libraries, owner.module_index, none, annotation)
    }
}

fn product_fields(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: ProductId): List<ProductField> throws CheckError {
    let source = source_file(sources, owner.module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let header = read declarations[owner.module_index].products[owner.index]
    let members = header.members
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
        if field.kind.is(NodeKind.Destructor) {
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
                if !pointee.kind.is(NodeKind.TypeName) { throw unsupported(pointee.span) }
                try check_template_field(sources, declarations, mounts, libraries, owner, pointee)
                continue
            }
            try check_template_field(sources, declarations, mounts, libraries, owner, annotation)
            continue
        }
        let field_type = try product_field_type(sources, declarations, mounts, libraries, owner.module_index, present(owner), annotation)
        if let FieldType.Optional(_) | FieldType.Callable(_) = field_type {
            let header = read declarations[owner.module_index].products[owner.index]
            if !header.copyable || header.c_layout { throw unsupported(annotation.span) }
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

type ProductApplications {
    indices: Map<(usize, usize, List<(usize, usize, usize)>), ProductId>
    pending: List<List<ProductHeader>>
    tuples: Map<List<(usize, usize, usize)>, ProductId>
    fields: List<(ProductId, usize)>
    enum_indices: Map<(usize, usize, List<(usize, usize, usize)>), EnumId>
    enum_pending: List<List<Enumeration>>
    enum_variants: List<(EnumId, usize)>
}

fn intern_enum_application(read declarations: List<Declarations>, mut applications: ProductApplications,
    origin: EnumId, take arguments: List<TypeIdentity>, span: Span, depth: usize): EnumId {
    var keys = with_capacity<(usize, usize, usize)>(arguments.len())
    for argument in arguments.as_slice() { keys.push(argument.key()) }
    let key = (origin.module_index, origin.index, take keys)
    if let present(existing) = applications.enum_indices.get(key) { return *existing }
    let owner = origin.module_index
    let slot = applications.enum_pending[owner].len()
    let id = EnumId(owner, declarations[owner].enumerations.len() + slot)
    let stored = id
    let _ = applications.enum_indices.insert(take key, take stored)
    let template = read declarations[owner].enumerations[origin.index]
    var variants = with_capacity<EnumVariant>(template.variants.len())
    for variant in template.variants.as_slice() {
        variants.push(EnumVariant(variant.name.as_slice().to_vec(), variant.discriminant_bits, variant.fields, List<DataType>()))
    }
    var variant_indices = Map<List<u8>, usize>()
    for ordinal in 0usize..variants.len() {
        let _ = variant_indices.insert(variants[ordinal].name.as_slice().to_vec(), ordinal)
    }
    applications.enum_pending[owner].push(Enumeration(template.declaration, template.name.as_slice().to_vec(),
        take variants, template.representation, template.copyable, template.visibility, take variant_indices,
        template.has_payloads, none, !template.has_payloads && template.copyable && !template.variants.is_empty(),
        Map<List<u8>, usize>(), none, List<ProductParameter>(),
        present(EnumApplication(origin, take arguments, span))))
    let queued = id
    applications.enum_variants.push((queued, depth))
    id
}

fn resolve_enum_application_variants(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, mut applications: ProductApplications,
    id: EnumId, depth: usize): Unit throws CheckError {
    let owner = id.module_index
    let slot = id.index - declarations[owner].enumerations.len()
    var substitutions = Map<List<u8>, TypeIdentity>()
    let definition = source_file(sources, owner)
    let parsed = read definition.syntax
    let origin = {
        let application = applications.enum_pending[owner][slot].application.as_view().or_panic()
        let template = read declarations[owner].enumerations[application.origin.index]
        for index in 0usize..template.parameters.len() {
            let argument = application.arguments[index]
            let _ = substitutions.insert(template.parameters[index].name.as_slice().to_vec(), take argument)
        }
        application.origin
    }
    let variant_count = declarations[owner].enumerations[origin.index].variants.len()
    var copyable = declarations[owner].enumerations[origin.index].copyable
    for ordinal in 0usize..variant_count {
        let range = declarations[owner].enumerations[origin.index].variants[ordinal].fields
        var types = with_capacity<DataType>((range.end - range.begin) as usize)
        for field_pos in range.begin..range.end {
            let annotation = node(parsed, parsed.children[field_pos as usize])
            let ty = if annotation.kind.is(NodeKind.TypePointer) {
                let operator = try operator_span(parsed, annotation)
                let access = if read definition.bytes[operator.begin as usize..operator.end as usize] == b"mut" {
                    PointerAccess.Mut
                } else { PointerAccess.Read }
                let target = node(parsed, child(parsed, annotation, 0u32))
                let pointee = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut applications,
                    substitutions, TypeWork.Target(owner, target, TypeBindings.Outer, depth + 1usize, false))
                DataType.Pointer(mettle_types.ThinPointer(access, pointee))
            } else {
                match try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut applications,
                    substitutions, TypeWork.Target(owner, annotation, TypeBindings.Outer, depth + 1usize, false)) {
                    Pointee.Scalar(Scalar.Never) => { throw unsupported(annotation.span) },
                    Pointee.Scalar(scalar) => DataType.Scalar(scalar),
                    Pointee.Product(product) => {
                        let base = declarations[product.module_index].products.len()
                        let p_copy = if product.index < base { declarations[product.module_index].products[product.index].copyable }
                            else { applications.pending[product.module_index][product.index - base].copyable }
                        copyable = copyable && p_copy
                        DataType.Product(product)
                    },
                    Pointee.Enumeration(enumeration) => {
                        let base = declarations[enumeration.module_index].enumerations.len()
                        let e_copy = if enumeration.index < base { declarations[enumeration.module_index].enumerations[enumeration.index].copyable }
                            else { applications.enum_pending[enumeration.module_index][enumeration.index - base].copyable }
                        copyable = copyable && e_copy
                        DataType.Enumeration(enumeration)
                    }
                }
            }
            types.push(ty)
        }
        applications.enum_pending[owner][slot].variants[ordinal].types = take types
    }
    applications.enum_pending[owner][slot].copyable = copyable
}

fn ref_cell_header(read sources: List<SourceModule>, core: usize, payload: Pointee): ProductHeader {
    let parsed = read source_file(sources, core).syntax
    let root = parsed.root
    let declaration = root.or_panic()
    let fields = alloc.vec.from_array([
        ProductField(List<u8>(), FieldType.Scalar(Scalar.Isize), 0u64, false, declaration),
        ProductField(List<u8>(), match payload {
            Pointee.Scalar(scalar) => FieldType.Scalar(scalar),
            Pointee.Product(product) => FieldType.Product(product),
            Pointee.Enumeration(enumeration) => FieldType.Enumeration(enumeration)
        }, 0u64, false, declaration)
    ])
    ProductHeader(declaration, b"core.cell.RefCell".to_vec(), node(parsed, declaration), Map<List<u8>, usize>(),
        List<ProductParameter>(), none, none, false, false, ModuleVisibility.Public, none, present(take fields), 0u8)
}

fn intern_ref_cell(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut applications: ProductApplications, core: usize, payload: Pointee): ProductId {
    let key = payload.identity_key()
    if let present(existing) = declarations[core].ref_cells.get(key) { return *existing }
    let id = ProductId(core, declarations[core].products.len() + applications.pending[core].len())
    let entry = id
    let _ = declarations[core].ref_cells.insert(take key, entry)
    applications.pending[core].push(ref_cell_header(sources, core, payload))
    id
}

fn intern_product_application(read declarations: List<Declarations>, mut applications: ProductApplications,
    origin: ProductId, take arguments: List<TypeIdentity>, span: Span, depth: usize): ProductId {
    var keys = with_capacity<(usize, usize, usize)>(arguments.len())
    for argument in arguments.as_slice() { keys.push(argument.key()) }
    let key = (origin.module_index, origin.index, take keys)
    if let present(existing) = applications.indices.get(key) { return *existing }
    let owner = origin.module_index
    let slot = applications.pending[owner].len()
    let id = ProductId(owner, declarations[owner].products.len() + slot)
    let unchanged_id = id
    let _ = applications.indices.insert(take key, take unchanged_id)
    applications.pending[owner].push(product_application_header(declarations[owner].products[origin.index],
        ProductApplication(origin, take arguments, List<ProductField>(), span, none)))
    let queued = id
    let task = (queued, depth)
    applications.fields.push(take task)
    id
}

fn product_application_header(read template: ProductHeader, take application: ProductApplication): ProductHeader {
    ProductHeader(template.declaration, template.name.as_slice().to_vec(), template.members,
        Map<List<u8>, usize>(), List<ProductParameter>(), template.destructor, none, false, template.copyable, template.visibility,
        present(take application), none, 0u8)
}

fn binary_product_key(origin: ProductId, first: Pointee, second: Pointee): BinaryProductKey {
    (origin.index, first.identity_key(), second.identity_key())
}

fn resolve_application_fields(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, mut applications: ProductApplications,
    id: ProductId, depth: usize): Unit throws CheckError {
    let owner = id.module_index
    let slot = id.index - declarations[owner].products.len()
    var substitutions = Map<List<u8>, TypeIdentity>()
    let definition = source_file(sources, owner)
    let members = {
        let application = applications.pending[owner][slot].application.as_view().or_panic()
        let header = read declarations[owner].products[application.origin.index]
        for index in 0usize..header.parameters.len() {
            let argument = application.arguments[index]
            let _ = substitutions.insert(header.parameters[index].name.as_slice().to_vec(), take argument)
        }
        header.members
    }
    var fields = List<ProductField>()
    for position in members.children.begin..members.children.end {
        let field_id = definition.syntax.children[position as usize]
        let field = node(definition.syntax, field_id)
        if field.kind.is(NodeKind.Destructor) { continue }
        let (spelling, annotation, exported) = try product_member(definition.bytes.as_slice(), definition.syntax, field)
        let ty = if annotation.kind.is(NodeKind.TypePointer) {
            let operator = try operator_span(definition.syntax, annotation)
            let access = if read definition.bytes[operator.begin as usize..operator.end as usize] == b"mut" {
                PointerAccess.Mut
            } else { PointerAccess.Read }
            let target = node(definition.syntax, child(definition.syntax, annotation, 0u32))
            let spelling = read definition.bytes[target.span.begin as usize..target.span.end as usize]
            if let present(argument) = substitutions.get(spelling.to_vec()),
                let TypeIdentity.Slice(Pointee.Scalar(byte)) = *argument, byte.is(Scalar.U8) {
                FieldType.ByteSlicePointer(access)
            } else {
                let pointee = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut applications,
                    substitutions, TypeWork.Target(owner, target, TypeBindings.Outer, depth + 1usize, false))
                FieldType.ThinPointer(access, pointee)
            }
        } else {
            match try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut applications,
                substitutions, TypeWork.Target(owner, annotation, TypeBindings.Outer, depth + 1usize, false)) {
                Pointee.Scalar(scalar) => FieldType.Scalar(scalar),
                Pointee.Product(product) => FieldType.Product(product),
                Pointee.Enumeration(enumeration) => FieldType.Enumeration(enumeration)
            }
        }
        fields.push(ProductField(take spelling, ty, 0u64, exported, field_id))
    }
    let application = core.mem.replace(mut applications.pending[owner][slot].application, none).or_panic()
    let header = read declarations[owner].products[application.origin.index]
    let destructor_body = if let present(destructor) = header.destructor {
        try specialized_destructor_body(definition.bytes.as_slice(), definition.syntax, destructor, header.parameters)
    } else { none }
    applications.pending[owner][slot].application = present(ProductApplication(application.origin,
        take application.arguments, take fields, application.span, destructor_body))
}

fn collect_application_roots(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, mut applications: ProductApplications,
    owner: usize, take roots: List<SyntaxNode>): (Map<u32, ProductId>, Map<u32, EnumId>) throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let module_mounts = read mounts[sources[owner].package_index]
    let empty = Map<List<u8>, TypeIdentity>()
    var uses = Map<u32, ProductId>()
    var enum_uses = Map<u32, EnumId>()
    var work = take roots
    work.reverse()
    while let present(annotation) = work.pop() {
        if annotation.kind.is(NodeKind.TypeTuple) {
            let Pointee.Product(id) = try resolve_concrete_type(sources, mut declarations, mounts, libraries,
                mut applications, empty, TypeWork.Target(owner, annotation, TypeBindings.Empty, 0usize, true)) else {
                panic("tuple must resolve to a product")
            }
            let _ = uses.insert(annotation.span.begin, id)
            continue
        }
        if annotation.kind.is(NodeKind.TypeApply) {
            if (try ref_cell_application(sources, declarations, module_mounts, libraries, owner, annotation)).is_present() {
                let Pointee.Product(id) = try resolve_concrete_type(sources, mut declarations, mounts, libraries,
                    mut applications, empty, TypeWork.Target(owner, annotation, TypeBindings.Empty, 0usize, false)) else {
                    panic("cell application must resolve to a product")
                }
                let _ = uses.insert(annotation.span.begin, id)
                continue
            }
            let base = node(parsed, child(parsed, annotation, 0u32))
            if imported_module(declarations, owner, b"core".to_vec()).is_none() {
                if try atomic_name(sources, module_mounts, libraries, owner, base, b"AtomicPtr") { continue }
                if let present(payload) = try optional_cell_annotation(sources, module_mounts, libraries, owner, annotation) {
                    work.push(node(parsed, payload))
                    continue
                }
            }
            if base.kind.is(NodeKind.TypeName),
                let present(target) = try annotation_nominal(sources, declarations, module_mounts,
                    libraries, owner, base) {
                if let NominalType.Product(origin) = target,
                    !declarations[origin.module_index].products[origin.index].parameters.is_empty() {
                    let Pointee.Product(id) = try resolve_concrete_type(sources, mut declarations, mounts, libraries,
                        mut applications, empty, TypeWork.Target(owner, annotation, TypeBindings.Empty, 0usize, false)) else {
                        panic("application must resolve to a product")
                    }
                    let _ = uses.insert(annotation.span.begin, id)
                    continue
                }
                if let NominalType.Enumeration(origin) = target,
                    !declarations[origin.module_index].enumerations[origin.index].parameters.is_empty() {
                    let Pointee.Enumeration(id) = try resolve_concrete_type(sources, mut declarations, mounts, libraries,
                        mut applications, empty, TypeWork.Target(owner, annotation, TypeBindings.Empty, 0usize, false)) else {
                        panic("enum application must resolve to an enumeration")
                    }
                    let _ = enum_uses.insert(annotation.span.begin, id)
                    continue
                }
            }
        }
        for position in annotation.children.begin..annotation.children.end {
            work.push(node(parsed, parsed.children[position as usize]))
        }
    }
    (take uses, take enum_uses)
}

fn collect_product_applications(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    read constants: List<Constant>): ProductApplications throws CheckError {
    var applications = ProductApplications(Map<(usize, usize, List<(usize, usize, usize)>), ProductId>(),
        List<List<ProductHeader>>(), Map<List<(usize, usize, usize)>, ProductId>(), List<(ProductId, usize)>(),
        Map<(usize, usize, List<(usize, usize, usize)>), EnumId>(), List<List<Enumeration>>(), List<(EnumId, usize)>())
    for _ in 0usize..sources.len() {
        applications.pending.push(List<ProductHeader>())
        applications.enum_pending.push(List<Enumeration>())
    }
    let empty = Map<List<u8>, TypeIdentity>()
    for owner in 0usize..declarations.len() {
        for index in 0usize..declarations[owner].aliases.len() {
            if let AliasState.Unseen = declarations[owner].aliases[index].state {
                let _ = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut applications,
                    empty, TypeWork.EnterAlias(AliasId(owner, index), 0usize))
            }
        }
    }
    var static_payloads = with_capacity<List<SyntaxNode>>(sources.len())
    for _ in 0usize..sources.len() { static_payloads.push(List<SyntaxNode>()) }
    for item in constants.as_slice() {
        if let ConstantType.StaticOptionalCell(payload, _) = item.ty {
            static_payloads[item.module_index].push(node(source_file(sources, item.module_index).syntax, payload))
        }
    }
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let scope = read declarations[owner]
        var roots = core.mem.replace(mut static_payloads[owner], List<SyntaxNode>())
        for header in scope.products.as_slice() {
            if !header.parameters.is_empty() { continue }
            for position in header.members.children.begin..header.members.children.end {
                let member = node(parsed, parsed.children[position as usize])
                if !member.kind.is(NodeKind.FieldDeclaration) { continue }
                roots.push(node(parsed, child(parsed, member, member.children.end - member.children.begin - 1u32)))
            }
        }
        for enumeration in scope.enumerations.as_slice() {
            if !enumeration.parameters.is_empty() { continue }
            for variant in enumeration.variants.as_slice() {
                for position in variant.fields.begin..variant.fields.end {
                    roots.push(node(parsed, parsed.children[position as usize]))
                }
            }
        }
        for extension in scope.nominal_implementations.as_slice() {
            let item = node(parsed, extension.id)
            if !item.kind.is(NodeKind.Extension) { continue }
            let members = node(parsed, child(parsed, item, item.children.end - item.children.begin - 1u32))
            for position in members.children.begin..members.children.end {
                let member = node(parsed, parsed.children[position as usize])
                if !member.kind.is(NodeKind.AssociatedType) || member.children.end - member.children.begin != 3u32 ||
                    !node(parsed, child(parsed, member, 1u32)).kind.is(NodeKind.GenericParameters) { continue }
                let value = node(parsed, child(parsed, member, 2u32))
                if !value.kind.is(NodeKind.DefaultType) { continue }
                roots.push(node(parsed, child(parsed, value, 0u32)))
            }
        }
        var bodies = List<NodeId>()
        for header in scope.function_headers.as_slice() {
            let result = node(parsed, header.result)
            if let present(generic) = header.generics.as_view() {
                if let GenericType.TupleResult(_) = generic.result {
                    for position in result.children.begin..result.children.end {
                        let component = node(parsed, parsed.children[position as usize])
                        if !(try contains_generic_parameter(source.bytes.as_slice(), parsed, component, generic.names)) {
                            roots.push(component)
                        }
                    }
                } else if result.kind.is(NodeKind.TypeTuple) { roots.push(result) }
                continue
            }
            if header.c_symbol.is_none() || header.body.index != header.declaration.index { bodies.push(header.body) }
            roots.push(result)
            if let present(error) = header.error { roots.push(node(parsed, error)) }
            for id in header.parameters.as_slice() {
                let parameter = node(parsed, id)
                roots.push(node(parsed, child(parsed, parameter, parameter_annotation(parsed, parameter))))
            }
        }
        while let present(id) = bodies.pop() {
            let item = node(parsed, id)
            if item.kind.is(NodeKind.TypeApply),
                (try ref_cell_application(sources, declarations, mounts[sources[owner].package_index], libraries, owner, item)).is_present() {
                roots.push(item)
                continue
            }
            if item.kind.is(NodeKind.Binding) {
                let count = item.children.end - item.children.begin
                let has_else = count >= 3u32 && node(parsed, child(parsed, item, count - 1u32)).kind.is(NodeKind.LetElse)
                if (!has_else && count == 3u32) || (has_else && count == 4u32) {
                    roots.push(node(parsed, child(parsed, item, 1u32)))
                }
                bodies.push(child(parsed, item, count - 1u32))
                if has_else { bodies.push(child(parsed, item, count - 2u32)) }
                continue
            }
            for position in item.children.begin..item.children.end {
                let nested = parsed.children[position as usize]
                bodies.push(nested)
            }
        }
        let (uses, enum_uses) = try collect_application_roots(sources, mut declarations, mounts, libraries, mut applications, owner, take roots)
        declarations[owner].product_applications = take uses
        declarations[owner].enum_applications = take enum_uses
    }
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let package_mounts = read mounts[sources[owner].package_index]
        for extension in declarations[owner].nominal_implementations.as_slice() {
            let item = node(parsed, extension.id)
            if item.kind.is(NodeKind.NegativeExtension) { continue }
            let offset = extension.offset + (interfaces.unsafe_extension(source.bytes.as_slice(), parsed, extension) as u32)
            let contract = node(parsed, child(parsed, item, offset + 1u32))
            if !contract.kind.is(NodeKind.TypeName) { continue }
            let present(NominalType.Interface(bound)) = try annotation_nominal(
                sources, declarations, package_mounts, libraries, owner, contract) else { continue }
            let methods = declarations[bound.module_index].interfaces.consuming_methods(bound.index)
            if methods.is_empty() { continue }
            let annotation = node(parsed, child(parsed, item, offset))
            let Pointee.Product(receiver_type) = try product_pointee(
                sources, declarations, package_mounts, libraries, owner, none, annotation) else { throw unsupported(annotation.span) }
            let definition = source_file(sources, bound.module_index)
            var entries = methods.values()
            while let present(method) = entries.next() {
                let shape = try interfaces.method_shape(definition.bytes.as_slice(), definition.syntax, node(definition.syntax, *method))
                let result = node(definition.syntax, shape.result)
                if result.kind.is(NodeKind.TypeName) { continue }
                let origin = try consuming_result_origin(sources, declarations, mounts, libraries, bound.module_index, shape)
                let _ = intern_product_application(declarations, mut applications, origin,
                    alloc.vec.from_array([TypeIdentity.Named(Pointee.Product(receiver_type))]), result.span, 0usize)
            }
        }
    }
    while !applications.fields.is_empty() || !applications.enum_variants.is_empty() {
        while let present((id, depth)) = applications.fields.pop() {
            try resolve_application_fields(sources, mut declarations, mounts, libraries, mut applications, id, depth)
        }
        while let present((id, depth)) = applications.enum_variants.pop() {
            try resolve_enum_application_variants(sources, mut declarations, mounts, libraries, mut applications, id, depth)
        }
    }
    for owner in 0usize..applications.pending.len() {
        let pending = core.mem.replace(mut applications.pending[owner], List<ProductHeader>())
        for header in take pending {
            if let present(application) = header.application.as_view() {
                let id = ProductId(owner, declarations[owner].products.len())
                if application.arguments.len() == 1usize {
                    let _ = declarations[owner].unary_product_instances.insert(
                        (application.origin.index, application.arguments[0usize].key()), id)
                } else if application.arguments.len() == 2usize {
                    if let TypeIdentity.Named(first) = application.arguments[0usize],
                        let TypeIdentity.Named(second) = application.arguments[1usize] {
                        let _ = declarations[owner].binary_product_instances.insert(
                            binary_product_key(application.origin, first, second), id)
                    }
                }
            }
            declarations[owner].products.push(take header)
        }
        let enum_pending = core.mem.replace(mut applications.enum_pending[owner], List<Enumeration>())
        for item in take enum_pending {
            declarations[owner].enumerations.push(take item)
        }
    }
    take applications
}

fn function_attributes(read bytes: [u8], read parsed: Parsed, item: SyntaxNode, end: u32): (InlineHint, bool) throws CheckError {
    var hint: InlineHint? = none
    var tracking = false
    for index in 0u32..end {
        let attribute = node(parsed, child(parsed, item, index))
        let identifier = node(parsed, child(parsed, attribute, 0u32))
        let spelling = read bytes[identifier.span.begin as usize..identifier.span.end as usize]
        if spelling == b"track_caller" {
            if tracking { throw CheckError(CheckPhase.Attribute, attribute.span, "duplicate singleton attribute 'track_caller'") }
            if attribute.children.end - attribute.children.begin == 2u32 {
                let arguments = node(parsed, child(parsed, attribute, 1u32))
                for token_index in arguments.tokens.begin + 1u32..arguments.tokens.end - 1u32 {
                    let token = parsed.tokens[token_index as usize]
                    if token.kind.is(Kind.Space) || token.kind.is(Kind.Comment) || token.kind.is(Kind.Newline) { continue }
                    throw CheckError(CheckPhase.Attribute, attribute.span, "track_caller accepts no arguments")
                }
            }
            tracking = true
            continue
        }
        if spelling != b"inline" { continue }
        if hint.is_present() {
            throw CheckError(CheckPhase.Attribute, attribute.span, "duplicate singleton attribute 'inline'")
        }
        var value = InlineHint.Hint
        if attribute.children.end - attribute.children.begin == 2u32 {
            let arguments = node(parsed, child(parsed, attribute, 1u32))
            var seen = false
            for token_index in arguments.tokens.begin + 1u32..arguments.tokens.end - 1u32 {
                let token = parsed.tokens[token_index as usize]
                if token.kind.is(Kind.Space) || token.kind.is(Kind.Comment) || token.kind.is(Kind.Newline) { continue }
                let spelling = read bytes[token.span.begin as usize..token.span.end as usize]
                if seen || (spelling != b"always" && spelling != b"never") {
                    throw CheckError(CheckPhase.Attribute, attribute.span, "inline accepts no argument, 'always' or 'never'")
                }
                seen = true
                value = if spelling == b"always" { InlineHint.Always } else { InlineHint.Never }
            }
        }
        hint = present(value)
    }
    (hint.or(InlineHint.Default), tracking)
}

fn tracking_requires_native(span: Span): CheckError {
    CheckError(CheckPhase.Feature, span, "track_caller requires a synchronous native function")
}

fn enum_discriminant(read bytes: [u8], read parsed: Parsed, expression: SyntaxNode,
    tag: Scalar, maximum: u128, mask: u128): u128 throws CheckError {
    var literal = expression
    var negative = false
    while true {
        if literal.kind.is(NodeKind.Group) {
            literal = node(parsed, child(parsed, literal, 0u32))
        } else if literal.kind.is(NodeKind.Unary) && !negative {
            let operation = try operator_span(parsed, literal)
            if read bytes[operation.begin as usize..operation.end as usize] != b"-" { throw unsupported(expression.span) }
            negative = true
            literal = node(parsed, child(parsed, literal, 0u32))
        } else { break }
    }
    if !literal.kind.is(NodeKind.Integer) { throw unsupported(expression.span) }
    let spelling = read bytes[literal.span.begin as usize..literal.span.end as usize]
    let (end, magnitude) = try integer_magnitude(spelling, literal.span)
    if end != spelling.len() {
        let present(suffix) = integer_type(read spelling[end..]) else {
            throw CheckError(CheckPhase.Lex, literal.span, "malformed integer literal")
        }
        if !suffix.is(tag) {
            throw CheckError(CheckPhase.Type, literal.span, "discriminant suffix does not match the enum representation")
        }
    }
    if negative && magnitude != 0u128 {
        if !tag.is_signed() || magnitude > maximum + 1u128 {
            throw CheckError(CheckPhase.Type, expression.span, "enum discriminant is outside its representation")
        }
        return mask - magnitude + 1u128
    }
    if magnitude > maximum {
        throw CheckError(CheckPhase.Type, expression.span, "enum discriminant is outside its representation")
    }
    magnitude
}

fn enumeration(read bytes: [u8], read parsed: Parsed, declaration: ActiveItem, has_parent: bool): Enumeration throws CheckError {
    let item = node(parsed, declaration.id)
    let explicit = try layout_representation(bytes, parsed, item, declaration.offset)
    let tag = if let present(span) = explicit {
        let present(tag) = integer_type(read bytes[span.begin as usize..span.end as usize]) else { throw unsupported(span) }
        tag
    } else { Scalar.I32 }
    let (offset, visibility, copyable) = try nominal_header(bytes, parsed, item, declaration.offset, has_parent)
    let identifier = node(parsed, child(parsed, item, offset))
    if !identifier.kind.is(NodeKind.Name) { throw unsupported(identifier.span) }
    var first = item.children.begin + offset + 1u32
    var regions = Map<List<u8>, usize>()
    var type_parameter: SyntaxNode? = none
    var type_parameters = List<ProductParameter>()
    if first < item.children.end {
        let parameters = node(parsed, parsed.children[first as usize])
        if parameters.kind.is(NodeKind.GenericParameters) {
            if explicit.is_present() { throw unsupported(parameters.span) }
            for position in parameters.children.begin..parameters.children.end {
                let parameter = node(parsed, parsed.children[position as usize])
                if let present(operation) = parameter.operation {
                    let operation = parsed.tokens[operation as usize].span
                    if !type_parameters.is_empty() || read bytes[operation.begin as usize..operation.end as usize] != b"region" ||
                        parameter.children.end - parameter.children.begin != 1u32 { throw unsupported(parameter.span) }
                    let spelling = try name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32)))
                    let index = regions.len()
                    if regions.insert(take spelling, index).is_present() {
                        throw CheckError(CheckPhase.Region, parameter.span, "duplicate region parameter")
                    }
                    continue
                }
                let spelling = try name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32)))
                for prior in type_parameters.as_slice() {
                    if prior.name.as_slice() == spelling.as_slice() {
                        throw CheckError(CheckPhase.Name, parameter.span, "duplicate generic type parameter")
                    }
                }
                var bound: SyntaxNode? = none
                var default_type: SyntaxNode? = none
                var unsized = false
                for index in (parameter.children.begin + 1u32)..parameter.children.end {
                    let part = node(parsed, parsed.children[index as usize])
                    if part.kind.is(NodeKind.Bounds) {
                        bound = present(part)
                        for at in part.children.begin..part.children.end {
                            let item = node(parsed, parsed.children[at as usize])
                            if read bytes[item.span.begin as usize..item.span.end as usize] == b"unsized" { unsized = true }
                        }
                    } else if part.kind.is(NodeKind.DefaultType) {
                        default_type = present(node(parsed, child(parsed, part, 0u32)))
                    } else { throw unsupported(part.span) }
                }
                if type_parameters.is_empty() { type_parameter = present(parameter) }
                else { type_parameter = none }
                type_parameters.push(ProductParameter(take spelling, bound, default_type, unsized))
            }
            first += 1u32
        }
    }
    let empty = first == item.children.end
    if empty && explicit.is_present() {
        throw CheckError(CheckPhase.Attribute, item.span, "an uninhabited enum cannot specify a tag representation")
    }
    let representation = if empty { EnumRepresentation.Uninhabited }
        else if explicit.is_present() { EnumRepresentation.Integer(tag) }
        else { EnumRepresentation.Native }
    let mask = tag.integer_mask()
    let maximum = if tag.is_signed() { mask >> 1u32 } else { mask }
    var variant_indices = Map<List<u8>, usize>()
    var discriminants = Set<u128>()
    var variants = List<EnumVariant>()
    var has_payloads = false
    var explicit_discriminant: Span? = none
    var next: u128? = present(0u128)
    for index in first..item.children.end {
        let variant = node(parsed, parsed.children[index as usize])
        if !variant.kind.is(NodeKind.VariantDeclaration) { throw unsupported(variant.span) }
        let identifier = node(parsed, child(parsed, variant, 0u32))
        if !identifier.kind.is(NodeKind.Name) { throw unsupported(identifier.span) }
        let name = try name(bytes, parsed, identifier)
        if variant_indices.insert(name.as_slice().to_vec(), variants.len()).is_present() {
            throw CheckError(CheckPhase.Name, identifier.span, "duplicate enum variant")
        }
        let begin = variant.children.begin + 1u32
        var end = variant.children.end
        let last = node(parsed, parsed.children[(end - 1u32) as usize])
        let discriminant = last.kind.is(NodeKind.DefaultValue)
        if discriminant {
            end -= 1u32
            explicit_discriminant = present(last.span)
        }
        if begin < end {
            if explicit.is_present() || discriminant {
                throw unsupported(node(parsed, parsed.children[begin as usize]).span)
            }
            has_payloads = true
        }
        let bits = if !discriminant {
            let present(bits) = next else {
                throw CheckError(CheckPhase.Type, variant.span, "enum discriminant is outside its representation")
            }
            bits
        } else { try enum_discriminant(bytes, parsed, node(parsed, child(parsed, last, 0u32)), tag, maximum, mask) }
        let key = bits
        if !discriminants.insert(take key) {
            throw CheckError(CheckPhase.Type, variant.span, "duplicate enum discriminant")
        }
        variants.push(EnumVariant(take name, bits, IndexRange(begin, end), List<DataType>()))
        next = if bits == maximum { none } else { present(if bits == mask { 0u128 } else { bits + 1u128 }) }
    }
    if has_payloads, let present(span) = explicit_discriminant { throw unsupported(span) }
    let single_template = if type_parameters.len() == 1usize && !regions.is_empty() && !copyable { type_parameter } else { none }
    Enumeration(declaration.id, try name(bytes, parsed, identifier), take variants, representation,
        copyable, visibility, take variant_indices, has_payloads, none,
        copyable && !has_payloads && !empty && regions.is_empty() && type_parameters.is_empty(),
        take regions, single_template, take type_parameters, none)
}

fn item_visibility(read bytes: [u8], read parsed: Parsed, marker: SyntaxNode,
    has_parent: bool, span: Span): ModuleVisibility throws CheckError {
    if !marker.kind.is(NodeKind.Visibility) { return ModuleVisibility.Private }
    let first = parsed.tokens[marker.tokens.begin as usize].span
    if read bytes[first.begin as usize..first.end as usize] == b"internal" { return ModuleVisibility.Internal }
    if read bytes[marker.span.begin as usize..marker.span.end as usize] == b"pub" { return ModuleVisibility.Public }
    if !has_parent {
        throw CheckError(CheckPhase.Name, span, "'pub parent' needs a parent module; the package root has none")
    }
    ModuleVisibility.Parent
}

fn signature_header(read bytes: [u8], read parsed: Parsed,
    declaration: ActiveItem, has_parent: bool, owner: InherentOwner? = none): (List<u8>, FunctionHeader, Map<List<u8>, usize>) throws CheckError {
    let item = node(parsed, declaration.id)
    if !item.kind.is(NodeKind.Function) { throw unsupported(item.span) }
    let (hint, tracking) = try function_attributes(bytes, parsed, item, declaration.offset)
    let first = node(parsed, child(parsed, item, declaration.offset))
    let visibility = if declaration.test_entry { ModuleVisibility.Internal }
        else { try item_visibility(bytes, parsed, first, has_parent, item.span) }
    var offset = declaration.offset + (first.kind.is(NodeKind.Visibility) as u32)
    var unsafe_call = false
    var const_function = false
    var static_method = false
    var mutable_method = false
    var taking_method = false
    let inherent = owner.is_present()
    while offset < item.children.end - item.children.begin {
        let modifier = node(parsed, child(parsed, item, offset))
        if !modifier.kind.is(NodeKind.Modifier) { break }
        let spelling = read bytes[modifier.span.begin as usize..modifier.span.end as usize]
        if spelling == b"unsafe" && !unsafe_call { unsafe_call = true }
        else if spelling == b"const" && !const_function { const_function = true }
        else if inherent && spelling == b"static" && !static_method && !mutable_method && !taking_method { static_method = true }
        else if inherent && spelling == b"mut" && !mutable_method && !static_method && !taking_method { mutable_method = true }
        else if inherent && spelling == b"take" && !taking_method && !static_method && !mutable_method { taking_method = true }
        else { break }
        offset += 1u32
    }
    let count = item.children.end - item.children.begin
    if count < offset + 3u32 { throw unsupported(item.span) }
    let generic = node(parsed, child(parsed, item, offset + 1u32)).kind.is(NodeKind.GenericParameters)
    let extra = if generic { 1u32 } else { 0u32 }
    if count < offset + 3u32 + extra { throw unsupported(item.span) }
    let result_slot = offset + 2u32 + extra
    let result_candidate = node(parsed, child(parsed, item, result_slot))
    let omitted_result = result_candidate.kind.is(NodeKind.Block) || result_candidate.kind.is(NodeKind.TypeEffect) ||
        result_candidate.kind.is(NodeKind.Constraints)
    let tail = result_slot + if omitted_result { 0u32 } else { 1u32 }
    if count < tail + 1u32 || (inherent && generic && !static_method) { throw unsupported(item.span) }
    let effect = node(parsed, child(parsed, item, tail))
    let error = if effect.kind.is(NodeKind.TypeEffect) {
        present(child(parsed, effect, 0u32))
    } else { none }
    let after_effect = tail + if error.is_present() { 1u32 } else { 0u32 }
    let constraints = if after_effect < count && node(parsed, child(parsed, item, after_effect)).kind.is(NodeKind.Constraints) {
        present(child(parsed, item, after_effect))
    } else { none }
    let body_offset = after_effect + if constraints.is_present() { 1u32 } else { 0u32 }
    if count != body_offset + 1u32 { throw unsupported(item.span) }
    let body = child(parsed, item, body_offset)
    if !node(parsed, body).kind.is(NodeKind.Block) { throw unsupported(item.span) }
    let list = node(parsed, child(parsed, item, offset + 1u32 + extra))
    var receiver_access = if mutable_method { interfaces.Receiver.Mut }
        else if taking_method { interfaces.Receiver.Take }
        else { interfaces.Receiver.Read }
    let explicit = if inherent {
        if let present((annotation, access)) = try explicit_receiver(bytes, parsed, list, static_method || mutable_method || taking_method) {
            receiver_access = access
            present(annotation)
        } else { none }
    } else { none }
    let method_receiver = if let present(nominal) = owner {
        if static_method { none }
        else { present(MethodReceiver(nominal, explicit, receiver_access)) }
    } else { none }
    let (identifier, parsed_result, parameters, locals) = try signature_syntax(bytes, parsed, item, offset, extra,
        method_receiver.is_present(), explicit.is_present())
    let result = if omitted_result { body } else { parsed_result }
    var defaulted = false
    for id in parameters.as_slice() {
        let parameter = node(parsed, id)
        let annotation = parameter_annotation(parsed, parameter)
        if parameter.children.end - parameter.children.begin > annotation + 1u32 {
            if inherent || unsafe_call || tracking || annotation == 2u32 {
                throw unsupported(node(parsed, child(parsed, parameter, annotation + 1u32)).span)
            }
            defaulted = true
        } else if defaulted {
            throw CheckError(CheckPhase.Type, parameter.span, "required parameters cannot follow defaulted parameters")
        }
    }
    var region_binder: NodeId? = none
    let generics = if generic {
        let generics = node(parsed, child(parsed, item, offset + 1u32))
        let parameter = node(parsed, child(parsed, generics, 0u32))
        if generics.children.end - generics.children.begin == 1u32,
            let present(token) = parameter.operation,
            let marker = parsed.tokens[token as usize].span,
            read bytes[marker.begin as usize..marker.end as usize] == b"region" {
            if inherent || parameter.children.end - parameter.children.begin != 1u32 { throw unsupported(generics.span) }
            region_binder = present(child(parsed, parameter, 0u32))
            none
        } else {
            if (inherent && unsafe_call) || tracking { throw unsupported(generics.span) }
            for id in parameters.as_slice() {
                let parameter = node(parsed, id)
                let annotation = parameter_annotation(parsed, parameter)
                if annotation == 2u32 && (inherent || const_function) { throw unsupported(parameter.span) }
                if parameter.children.end - parameter.children.begin > annotation + 1u32 {
                    throw unsupported(node(parsed, child(parsed, parameter, annotation + 1u32)).span)
                }
            }
            present(try generic_signature(bytes, parsed, generics, parameters, result, error, const_function, constraints))
        }
    } else { none }
    (take identifier, FunctionHeader(declaration.id, body, result, take parameters, visibility, hint, unsafe_call,
        tracking, none, take generics, error, method_receiver, region_binder, none), take locals)
}

fn constructor_header(read bytes: [u8], read parsed: Parsed, id: NodeId, has_parent: bool,
    product: ProductId): (FunctionHeader, Map<List<u8>, usize>) throws CheckError {
    let item = node(parsed, id)
    let first = node(parsed, child(parsed, item, 0u32))
    let visibility = try item_visibility(bytes, parsed, first, has_parent, item.span)
    let offset = first.kind.is(NodeKind.Visibility) as u32
    if item.children.end - item.children.begin != offset + 3u32 { throw unsupported(item.span) }
    let (_, body, parameters, locals) = try signature_syntax(bytes, parsed, item, offset)
    if !node(parsed, body).kind.is(NodeKind.Block) { throw unsupported(item.span) }
    if locals.contains_key(b"self".to_vec()) {
        throw CheckError(CheckPhase.Name, item.span, "a constructor parameter cannot shadow 'self'")
    }
    for parameter in parameters.as_slice() {
        let syntax = node(parsed, parameter)
        if syntax.operation.is_present() || syntax.children.end - syntax.children.begin != 2u32 {
            throw unsupported(syntax.span)
        }
    }
    (FunctionHeader(id, body, body, take parameters, visibility, InlineHint.Default, false,
        false, none, none, none, none, none, present(product)), take locals)
}

fn generic_annotation(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode,
    read names: List<List<u8>>): GenericType throws CheckError {
    if !annotation.kind.is(NodeKind.TypeName) || annotation.children.end - annotation.children.begin != 1u32 {
        throw unsupported(annotation.span)
    }
    if let present(index) = try generic_parameter(bytes, parsed, annotation, names) {
        return GenericType.Parameter(index)
    }
    GenericType.Scalar(try scalar_type(bytes, annotation))
}

fn generic_parameter(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode, read names: List<List<u8>>): usize? throws CheckError {
    if !annotation.kind.is(NodeKind.TypeName) || annotation.children.end - annotation.children.begin != 1u32 { return none }
    let identifier = try name(bytes, parsed, node(parsed, child(parsed, annotation, 0u32)))
    for index in 0usize..names.len() {
        if names[index].as_slice() == identifier.as_slice() { return present(index) }
    }
    none
}

fn contains_generic_parameter(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode,
    read names: List<List<u8>>): bool throws CheckError {
    var pending = List<SyntaxNode>()
    pending.push(annotation)
    while let present(current) = pending.pop() {
        if (try generic_parameter(bytes, parsed, current, names)).is_present() { return true }
        for position in current.children.begin..current.children.end {
            pending.push(node(parsed, parsed.children[position as usize]))
        }
    }
    false
}

fn thin_pointer_access(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode): PointerAccess throws CheckError {
    let operation = try operator_span(parsed, annotation)
    if read bytes[operation.begin as usize..operation.end as usize] == b"mut" { PointerAccess.Mut }
    else { PointerAccess.Read }
}

fn dependent_pointer(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode,
    read names: List<List<u8>>): GenericType? throws CheckError {
    if !annotation.kind.is(NodeKind.TypePointer) { return none }
    let pointee = node(parsed, child(parsed, annotation, 0u32))
    let present(slot) = try generic_parameter(bytes, parsed, pointee, names) else { return none }
    present(GenericType.PointerParameter(try thin_pointer_access(bytes, parsed, annotation), slot))
}

fn generic_signature(read bytes: [u8], read parsed: Parsed, generics: SyntaxNode,
    read parameters: List<NodeId>, result: NodeId, error: NodeId?, constant: bool,
    constraints: NodeId? = none): GenericSignature throws CheckError {
    var regions = List<List<u8>>()
    var names = List<List<u8>>()
    var bounds = List<GenericBounds>()
    for at in generics.children.begin..generics.children.end {
        let parameter = node(parsed, parsed.children[at as usize])
        let count = parameter.children.end - parameter.children.begin
        let identifier = try name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32)))
        if let present(operation) = parameter.operation {
            let marker = parsed.tokens[operation as usize].span
            let word = read bytes[marker.begin as usize..marker.end as usize]
            if word == b"region" {
                if count != 1u32 { throw unsupported(parameter.span) }
                for existing in regions.as_slice() {
                    if existing.as_slice() == identifier.as_slice() {
                        throw CheckError(CheckPhase.Name, parameter.span, "duplicate region parameter")
                    }
                }
                regions.push(take identifier)
                continue
            } else if word == b"const" {
                if count < 2u32 || count > 3u32 { throw unsupported(parameter.span) }
                let _ = try scalar_type(bytes, node(parsed, child(parsed, parameter, 1u32)))
                continue
            } else { throw unsupported(parameter.span) }
        }
        if count > 2u32 { throw unsupported(parameter.span) }
        for existing in names.as_slice() {
            if existing.as_slice() == identifier.as_slice() {
                throw CheckError(CheckPhase.Name, parameter.span, "duplicate type parameter")
            }
        }
        names.push(take identifier)
        var static_bound: NodeId? = none
        var unsized = false
        var nominal = List<NodeId>()
        var callback: CallbackBound? = none
        if count == 2u32 {
            let list = node(parsed, child(parsed, parameter, 1u32))
            if !list.kind.is(NodeKind.Bounds) { throw unsupported(list.span) }
            for position in list.children.begin..list.children.end {
                let id = parsed.children[position as usize]
                let bound = node(parsed, id)
                if bound.kind.is(NodeKind.TypeCallable) {
                    let arity = bound.children.end - bound.children.begin
                    if callback.is_present() || arity < 2u32 || arity > 3u32 { throw unsupported(bound.span) }
                    var taking = false
                    var mutable = false
                    if arity == 3u32 {
                        let mode = node(parsed, child(parsed, bound, 0u32)).span
                        let word = read bytes[mode.begin as usize..mode.end as usize]
                        if word == b"take" { taking = true }
                        else if word == b"mut" { mutable = true }
                        else { throw unsupported(mode) }
                    }
                    let inputs_id = child(parsed, bound, arity - 2u32)
                    let inputs = node(parsed, inputs_id)
                    let output_id = child(parsed, bound, arity - 1u32)
                    let output = node(parsed, output_id)
                    if !inputs.kind.is(NodeKind.TypeParameters) {
                        throw unsupported(bound.span)
                    }
                    let result = if let present(slot) = try generic_parameter(bytes, parsed, output, names) {
                        if slot >= bounds.len() || bounds[slot].callback.is_present() || bounds[slot].unsized {
                            throw unsupported(output.span)
                        }
                        CallbackOutput.Parameter(slot)
                    } else if let present(scalar) = primitive_scalar(read bytes[output.span.begin as usize..output.span.end as usize]) {
                        CallbackOutput.Scalar(scalar)
                    } else {
                        CallbackOutput.Deferred(output_id)
                    }
                    callback = present(CallbackBound(inputs_id, result, taking, mutable))
                    continue
                }
                if !bound.kind.is(NodeKind.TypeName) && !bound.kind.is(NodeKind.TypeApply) {
                    throw unsupported(bound.span)
                }
                let spelling = read bytes[bound.span.begin as usize..bound.span.end as usize]
                if spelling == b"Static" { static_bound = present(id) }
                else if spelling == b"unsized" { unsized = true }
                else { nominal.push(id) }
            }
        }
        if callback.is_present() && (static_bound.is_present() || unsized || !nominal.is_empty()) {
            throw unsupported(parameter.span)
        }
        bounds.push(GenericBounds(static_bound, unsized, GenericObligations.Unresolved(take nominal), callback))
    }
    if names.is_empty() { throw unsupported(generics.span) }
    if let present(where_id) = constraints {
        let clause = node(parsed, where_id)
        for at in clause.children.begin..clause.children.end {
            let entry = node(parsed, parsed.children[at as usize])
            if !entry.kind.is(NodeKind.Constraint) || entry.children.end - entry.children.begin != 2u32 {
                throw unsupported(entry.span)
            }
            let subject = node(parsed, child(parsed, entry, 0u32))
            if subject.kind.is(NodeKind.Modifier) { continue }
            let list = node(parsed, child(parsed, entry, 1u32))
            if !list.kind.is(NodeKind.Bounds) { continue }
            if let present(slot) = try generic_parameter(bytes, parsed, subject, names) {
                for position in list.children.begin..list.children.end {
                    let id = parsed.children[position as usize]
                    let bound = node(parsed, id)
                    let spelling = read bytes[bound.span.begin as usize..bound.span.end as usize]
                    if spelling == b"Static" { bounds[slot].static_bound = present(id) }
                    else if spelling == b"unsized" { bounds[slot].unsized = true }
                    else {
                        let existing = core.mem.replace(mut bounds[slot].nominal, GenericObligations.Unresolved(List<NodeId>()))
                        bounds[slot].nominal = match take existing {
                            GenericObligations.Unresolved(nominal) => {
                                var list = take nominal
                                list.push(id)
                                GenericObligations.Unresolved(take list)
                            },
                            other => take other
                        }
                    }
                }
            }
        }
    }
    var types = with_capacity<GenericType>(parameters.len())
    var takes = with_capacity<bool>(parameters.len())
    for id in parameters.as_slice() {
        let parameter = node(parsed, id)
        let offset = parameter_annotation(parsed, parameter)
        let annotation_id = child(parsed, parameter, offset)
        let annotation = node(parsed, annotation_id)
        if offset == 2u32 {
            types.push(GenericType.DeferredFormatParameter(annotation_id, node(parsed, child(parsed, parameter, 0u32)).span))
            takes.push(false)
            continue
        }
        if annotation.kind.is(NodeKind.TypeSources) && annotation.children.end - annotation.children.begin == 2u32,
            let present(mode) = parameter.operation {
            let access = parsed.tokens[mode as usize].span
            let view = node(parsed, child(parsed, annotation, 0u32))
            if read bytes[access.begin as usize..access.end as usize] == b"read" &&
                view.kind.is(NodeKind.TypeSlice) && view.children.end - view.children.begin == 1u32 {
                let element = node(parsed, child(parsed, view, 0u32))
                let present(slot) = try generic_parameter(bytes, parsed, element, names) else { throw unsupported(element.span) }
                if bounds[slot].unsized {
                    throw CheckError(CheckPhase.Type, element.span, "slice element requires a sized type")
                }
                let origin = node(parsed, child(parsed, annotation, 1u32))
                let region_slot = try generic_region(bytes, parsed, origin, regions)
                types.push(GenericType.ReadSliceParameter(slot, region_slot))
                takes.push(false)
                continue
            }
        }
        if let present(mode) = parameter.operation, byte_slice_annotation(bytes, parsed, annotation) {
            let access = parsed.tokens[mode as usize].span
            if read bytes[access.begin as usize..access.end as usize] == b"read" {
                types.push(GenericType.Bytes)
                takes.push(false)
                continue
            }
        }
        var ty = if annotation.kind.is(NodeKind.TypeOutcome) {
            let arguments = node(parsed, child(parsed, annotation, 1u32))
            if arguments.children.end - arguments.children.begin != 2u32 { throw unsupported(annotation.span) }
            let ok = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
            let present(slot) = try generic_parameter(bytes, parsed, ok, names) else { throw unsupported(ok.span) }
            if bounds[slot].unsized {
                throw CheckError(CheckPhase.Type, ok.span, "Outcome payload requires a sized type")
            }
            let err_argument = child(parsed, arguments, 1u32)
            let err = try generic_type_argument(parsed, err_argument)
            if (try generic_parameter(bytes, parsed, err, names)).is_present() { throw unsupported(err.span) }
            GenericType.DeferredOutcome(slot, child(parsed, node(parsed, err_argument), 0u32))
        } else if let present(slot) = try generic_parameter(bytes, parsed, annotation, names) {
            GenericType.Parameter(slot)
        } else if let present(pointer) = try dependent_pointer(bytes, parsed, annotation, names) {
            pointer
        } else if let present(scalar) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]) {
            GenericType.Scalar(scalar)
        } else if annotation.kind.is(NodeKind.TypeName) || annotation.kind.is(NodeKind.TypePointer) ||
            annotation.kind.is(NodeKind.TypeApply) || annotation.kind.is(NodeKind.TypeOptional) ||
            annotation.kind.is(NodeKind.TypeTuple) || annotation.kind.is(NodeKind.TypeSources) ||
            annotation.kind.is(NodeKind.TypeErased) || annotation.kind.is(NodeKind.TypePinned) ||
            annotation.kind.is(NodeKind.TypeSlice) || annotation.kind.is(NodeKind.TypeArray) {
            GenericType.DeferredParameter(annotation_id, false)
        } else { throw unsupported(annotation.span) }
        var owned = false
        if let present(mode) = parameter.operation {
            let span = parsed.tokens[mode as usize].span
            let access = read bytes[span.begin as usize..span.end as usize]
            owned = access == b"take"
            if access == b"read" {
                ty = match ty {
                    GenericType.Parameter(index) => GenericType.ReadParameter(index),
                    GenericType.DeferredParameter(annotation, _) => GenericType.DeferredParameter(annotation, true),
                    _ => { throw unsupported(span) }
                }
            }
            else if access == b"mut" && (annotation.kind.is(NodeKind.TypeName) || annotation.kind.is(NodeKind.TypeApply) ||
                annotation.kind.is(NodeKind.TypeSources) || annotation.kind.is(NodeKind.TypeErased) ||
                annotation.kind.is(NodeKind.TypePinned) || annotation.kind.is(NodeKind.TypeSlice)) {
                ty = match ty {
                    GenericType.Parameter(index) => GenericType.MutParameter(index),
                    GenericType.Scalar(scalar) => {
                        if !scalar.has_scalar_storage() { throw unsupported(span) }
                        GenericType.MutScalar(scalar)
                    },
                    GenericType.DeferredParameter(id, _) => GenericType.DeferredMutParameter(id),
                    _ => { throw unsupported(span) }
                }
            }
            else if !owned { throw unsupported(span) }
        }
        if let GenericType.Parameter(index) = ty, bounds[index].unsized {
            throw CheckError(CheckPhase.Type, annotation.span, "by-value parameter requires a sized type")
        }
        if let present(slot) = try generic_parameter(bytes, parsed, annotation, names),
            let present(callback) = bounds[slot].callback {
            if !owned || constant { throw unsupported(annotation.span) }
            ty = GenericType.DirectCallback(slot, callback)
        }
        if let GenericType.DeferredOutcome(_, _) = ty, !owned { throw unsupported(annotation.span) }
        types.push(ty)
        takes.push(owned)
    }
    let annotation = node(parsed, result)
    let result_type = if annotation.kind.is(NodeKind.Block) {
        GenericType.Scalar(Scalar.Unit)
    } else if let present(index) = try generic_parameter(bytes, parsed, annotation, names) {
        if bounds[index].callback.is_present() { throw unsupported(annotation.span) }
        if bounds[index].unsized {
            throw CheckError(CheckPhase.Type, annotation.span, "function result requires a sized type")
        }
        GenericType.Parameter(index)
    } else if let present(pointer) = try dependent_pointer(bytes, parsed, annotation, names) {
        pointer
    } else if let present(scalar) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]) {
        GenericType.Scalar(scalar)
    } else if annotation.kind.is(NodeKind.TypeTuple) {
        if try contains_generic_parameter(bytes, parsed, annotation, names) { GenericType.TupleResult(result) }
        else { GenericType.DeferredResult(result) }
    } else if annotation.kind.is(NodeKind.TypeName) || annotation.kind.is(NodeKind.TypePointer) ||
        annotation.kind.is(NodeKind.TypeApply) || annotation.kind.is(NodeKind.TypeOptional) ||
        annotation.kind.is(NodeKind.TypeOutcome) || annotation.kind.is(NodeKind.TypeSources) ||
        annotation.kind.is(NodeKind.TypeErased) || annotation.kind.is(NodeKind.TypePinned) ||
        annotation.kind.is(NodeKind.TypeArray) ||
        (try single_read_payload(bytes, parsed, annotation)).is_present() {
        GenericType.DeferredResult(result)
    }
    else { throw unsupported(annotation.span) }
    let error_type = if let present(id) = error {
        let annotation = node(parsed, id)
        if let present(index) = try generic_parameter(bytes, parsed, annotation, names) {
            if bounds[index].callback.is_present() { throw unsupported(annotation.span) }
            if bounds[index].unsized {
                throw CheckError(CheckPhase.Type, annotation.span, "function failure requires a sized type")
            }
            present(GenericType.Parameter(index))
        } else if let present(scalar) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]) {
            present(GenericType.Scalar(scalar))
        } else if annotation.kind.is(NodeKind.TypeName) || annotation.kind.is(NodeKind.TypeApply) {
            present(GenericType.DeferredResult(id))
        } else { throw unsupported(annotation.span) }
    } else { none }
    GenericSignature(false, constant, take regions, take names, take bounds, take types, take takes, result_type, error_type)
}

fn dependent_product_parts(value: GenericType): (ProductId, usize)? {
    match value {
        GenericType.DependentProduct(origin, slot) => present((origin, slot)),
        GenericType.CopyProductParameter(origin, slot) => present((origin, slot)),
        _ => none,
    }
}

fn same_generic_type(lhs: GenericType, rhs: GenericType): bool {
    match (lhs, rhs) {
        (GenericType.ReadSliceParameter(a, r), GenericType.ReadSliceParameter(b, s)) => a == b && r == s,
        (GenericType.RefCell(a), GenericType.RefCell(b)) => a == b,
        (GenericType.ReadRefCell(a, r), GenericType.ReadRefCell(b, s)) => a == b && r == s,
        (GenericType.Scalar(left), GenericType.Scalar(right)) => left.is(right),
        (GenericType.Parameter(left), GenericType.Parameter(right)) => left == right,
        (GenericType.Pointer(left), GenericType.Pointer(right)) => left.is(right),
        (GenericType.ByteSlicePointer(left), GenericType.ByteSlicePointer(right)) => left as u32 == right as u32,
        (GenericType.PointerParameter(a, left), GenericType.PointerParameter(b, right)) =>
            a as u32 == b as u32 && left == right,
        (GenericType.Product(left), GenericType.Product(right)) => left.is(right),
        (GenericType.TupleResult(left), GenericType.TupleResult(right)) => left.index == right.index,
        (GenericType.DependentProduct(left, a), GenericType.DependentProduct(right, b)) => left.is(right) && a == b,
        (GenericType.CopyProductParameter(left, a), GenericType.CopyProductParameter(right, b)) => left.is(right) && a == b,
        (GenericType.ReadProduct(left), GenericType.ReadProduct(right)) => left.is(right),
        (GenericType.ReadByteProduct(left), GenericType.ReadByteProduct(right)) => left.is(right),
        (GenericType.Enumeration(left), GenericType.Enumeration(right)) => left.is(right),
        (GenericType.Outcome(a, left), GenericType.Outcome(b, right)) =>
            a == b && left.value_type().is(right.value_type()),
        (GenericType.CapturedOutcome(a, b), GenericType.CapturedOutcome(x, y)) => a.is(x) && b.is(y),
        (GenericType.Outcome(slot, err), GenericType.CapturedOutcome(ok, problem)) =>
            ok.is(GenericPayload.Parameter(slot)) && problem.is(GenericPayload.Concrete(err)),
        (GenericType.CapturedOutcome(ok, problem), GenericType.Outcome(slot, err)) =>
            ok.is(GenericPayload.Parameter(slot)) && problem.is(GenericPayload.Concrete(err)),
        (GenericType.StaticText, GenericType.StaticText) => true,
        (GenericType.Bytes, GenericType.Bytes) => true,
        _ => false
    }
}

fn require_generic_type(actual: GenericType, expected: GenericType, span: Span): Unit throws CheckError {
    if let GenericType.Scalar(Scalar.Never) = actual { return }
    if let GenericType.ReadSliceParameter(element, region_slot) = actual,
        let GenericType.ReadSliceParameter(required, required_region) = expected,
        element == required && region_slot != required_region {
        throw CheckError(CheckPhase.Region, span, "slice does not originate from the required region")
    }
    if let GenericType.ReadRefCell(_, source) = actual, let GenericType.ReadRefCell(_, required) = expected,
        source != required {
        throw CheckError(CheckPhase.Region, span, "returned cell payload must come from the declared input source")
    }
    if !same_generic_type(actual, expected) {
        throw CheckError(CheckPhase.Type, span, "expression does not match the generic signature")
    }
}

fn require_call_safety(unsafe_call: bool, unsafe_context: bool, span: Span): Unit throws CheckError {
    if unsafe_call && !unsafe_context {
        throw CheckError(CheckPhase.Unsafe, span, "operation requires an unsafe block or unsafe function")
    }
}

fn dependent_constructor_field<region r>(read context: Context<region r>, origin: ProductId, slot: usize,
    annotation: SyntaxNode): GenericType throws CheckError {
    let definition = source_file(context.sources, origin.module_index)
    let bytes = definition.bytes.as_slice()
    let pointer = annotation.kind.is(NodeKind.TypePointer)
    let target = if pointer { node(definition.syntax, child(definition.syntax, annotation, 0u32)) } else { annotation }
    let template = read context.declarations[origin.module_index].products[origin.index]
    if target.kind.is(NodeKind.TypeName) &&
        read bytes[target.span.begin as usize..target.span.end as usize] == template.parameters[0usize].name.as_slice() {
        if !pointer { throw unsupported(target.span) }
        return GenericType.PointerParameter(try thin_pointer_access(bytes, definition.syntax, annotation), slot)
    }
    let mounts = read context.package_mounts[context.sources[origin.module_index].package_index]
    match try product_field_type(context.sources, context.declarations, mounts, context.libraries, origin.module_index, none, annotation) {
        FieldType.Scalar(scalar) => GenericType.Scalar(scalar),
        FieldType.Product(product) => {
            if !context.layouts[product.module_index][product.index].value_eligible { throw unsupported(annotation.span) }
            GenericType.Product(product)
        },
        FieldType.ThinPointer(access, Pointee.Scalar(Scalar.U8)) =>
            GenericType.Pointer(mettle_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))),
        FieldType.ThinPointer(access, Pointee.Product(product)) => {
            let target = Pointee.Product(product)
            if !thin_pointee(target, context.layouts) { throw unsupported(annotation.span) }
            GenericType.Pointer(mettle_types.ThinPointer(access, target))
        },
        _ => { throw unsupported(annotation.span) }
    }
}

fn generic_type_argument(read parsed: Parsed, id: NodeId): SyntaxNode throws CheckError {
    let argument = node(parsed, id)
    if !argument.kind.is(NodeKind.TypeArgument) || argument.operation.is_present() ||
        argument.children.end - argument.children.begin != 1u32 { throw unsupported(argument.span) }
    node(parsed, child(parsed, argument, 0u32))
}

fn generic_region(read bytes: [u8], read parsed: Parsed, region_name: SyntaxNode,
    read regions: List<List<u8>>): usize throws CheckError {
    let spelling = try name(bytes, parsed, region_name)
    for slot in 0usize..regions.len() {
        if spelling.as_slice() == regions[slot].as_slice() { return slot }
    }
    throw CheckError(CheckPhase.Region, region_name.span, "unknown generic region")
}

fn check_generic_value<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, id: NodeId,
    tail: bool, taking: bool, expected: Scalar? = none, projecting: bool = false,
    capturing: Span? = none): GenericType throws CheckError {
    let source = context.source
    let bytes = source.bytes.as_slice()
    let parsed = read source.syntax
    let item = node(parsed, id)
    match item.kind {
        NodeKind.Block => {
            let mark = moved.locals.len()
            var result = GenericType.Scalar(Scalar.Unit)
            for position in item.children.begin..item.children.end {
                let statement = parsed.children[position as usize]
                let syntax = node(parsed, statement)
                let last = position + 1u32 == item.children.end
                let returns = syntax.kind.is(NodeKind.Return)
                let produces = last && !syntax.semicolon
                let actual = try check_generic_value(context, signature, parameters, mut moved, statement,
                    tail && (produces || returns), false, if produces || returns { expected } else { none })
                if let GenericType.Scalar(Scalar.Never) = actual {
                    if !last { throw unsupported(node(parsed, parsed.children[(position + 1u32) as usize]).span) }
                    result = actual
                } else if produces { result = actual }
            }
            moved.restore(mark)
            result
        },
        NodeKind.Binding => {
            let op = try operator_span(parsed, item)
            if read bytes[op.begin as usize..op.end as usize] != b"let" ||
                item.children.end - item.children.begin != 2u32 { throw unsupported(item.span) }
            let pattern_id = child(parsed, item, 0u32)
            let pattern = node(parsed, pattern_id)
            let initial = child(parsed, item, 1u32)
            if node(parsed, initial).kind.is(NodeKind.LetElse) { throw unsupported(node(parsed, initial).span) }
            let actual = try check_generic_value(context, signature, parameters, mut moved, initial, false, false)
            if pattern.kind.is(NodeKind.PatternTuple) {
                if let GenericType.Scalar(Scalar.Never) = actual { return actual }
                try bind_generic_pattern(context, mut moved, pattern_id, actual)
                return GenericType.Scalar(Scalar.Unit)
            }
            if !pattern.kind.is(NodeKind.Name) { throw unsupported(pattern.span) }
            match actual {
                GenericType.Scalar(Scalar.Never) => { return actual },
                GenericType.Product(product) => {
                    if !context.layouts[product.module_index][product.index].value_eligible {
                        throw unsupported(node(parsed, initial).span)
                    }
                },
                GenericType.Scalar(_) | GenericType.Parameter(_) | GenericType.Enumeration(_) | GenericType.RefCell(_) => {},
                GenericType.Outcome(_, _) | GenericType.CapturedOutcome(_, _) => {},
                _ => { throw unsupported(node(parsed, initial).span) }
            }
            moved.bind(try name(bytes, parsed, pattern), actual)
            GenericType.Scalar(Scalar.Unit)
        },
        NodeKind.Capture => {
            let operand = ungroup(parsed, child(parsed, item, 0u32))
            let call = node(parsed, operand)
            if signature.implicit_read || signature.constant || !call.kind.is(NodeKind.Call) { throw unsupported(item.span) }
            let callee = node(parsed, child(parsed, call, 0u32))
            if callee.kind.is(NodeKind.GenericApply) || callee.kind.is(NodeKind.Field) {
                return try check_generic_value(context, signature, parameters, mut moved, operand, false, false,
                    none, false, present(item.span))
            }
            if !callee.kind.is(NodeKind.Name) || macro_reference_scope(source, callee.span.begin).is_present() {
                throw unsupported(callee.span)
            }
            let spelling = try name(bytes, parsed, callee)
            if moved.find_local(spelling.as_slice()).is_present() || parameters.contains_key(spelling) {
                throw unsupported(callee.span)
            }
            let target = try function_target(context, context.owner.module_index, spelling, callee.span)
            let owner = read context.declarations[target.module_index]
            let present(index) = owner.definition_ids[target.index] else { throw unsupported(callee.span) }
            let function = read owner.functions[index]
            try require_call_safety(function.unsafe_call, moved.unsafe_context, call.span)
            let present(error) = function.error else {
                throw CheckError(CheckPhase.Effects, item.span, "try/capture requires a typed throwing expression")
            }
            let present(ok) = function.result.effect_payload() else { throw unsupported(call.span) }
            let present(err) = error.effect_payload() else { throw unsupported(call.span) }
            if let EffectPayload.Product(product) = ok, !context.layouts[product.module_index][product.index].value_eligible {
                throw unsupported(call.span)
            }
            if let EffectPayload.Product(product) = err, !context.layouts[product.module_index][product.index].value_eligible {
                throw unsupported(call.span)
            }
            let args = node(parsed, child(parsed, call, 1u32))
            if args.children.end - args.children.begin != function.parameters.len() as u32 {
                throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
            }
            var completes = true
            for position in 0usize..function.parameters.len() {
                let argument = child(parsed, args, position as u32)
                let span = node(parsed, argument).span
                let parameter = match function.parameters[position] {
                    DataType.Scalar(scalar) => GenericType.Scalar(scalar),
                    DataType.Product(product) => {
                        if !context.layouts[product.module_index][product.index].value_eligible { throw unsupported(span) }
                        GenericType.Product(product)
                    },
                    DataType.Enumeration(id) => GenericType.Enumeration(id),
                    _ => { throw unsupported(span) }
                }
                let scalar = if let GenericType.Scalar(value) = parameter { present(value) } else { none }
                let actual = try check_generic_value(context, signature, parameters, mut moved, argument, false, false, scalar)
                try require_generic_type(actual, parameter, span)
                if let GenericType.Scalar(Scalar.Never) = actual {
                    if position + 1usize != function.parameters.len() { throw unsupported(span) }
                    completes = false
                }
            }
            if completes { GenericType.CapturedOutcome(GenericPayload.Concrete(ok), GenericPayload.Concrete(err)) }
            else { GenericType.Scalar(Scalar.Never) }
        },
        NodeKind.Unsafe => {
            let outer = moved.unsafe_context
            moved.unsafe_context = true
            let actual = try check_generic_value(context, signature, parameters, mut moved,
                child(parsed, item, 0u32), tail, taking, expected, projecting)
            moved.unsafe_context = outer
            actual
        },
        NodeKind.Group => try check_generic_value(context, signature, parameters, mut moved,
            child(parsed, item, 0u32), tail, taking, expected, projecting),
        NodeKind.Conditions => {
            if item.children.end - item.children.begin != 1u32 { throw unsupported(item.span) }
            try check_generic_value(context, signature, parameters, mut moved, child(parsed, item, 0u32), false,
                false, present(Scalar.Bool))
        },
        NodeKind.Boolean => GenericType.Scalar(Scalar.Bool),
        NodeKind.Unit => GenericType.Scalar(Scalar.Unit),
        NodeKind.Text => {
            if parsed.tokens[item.tokens.begin as usize].kind.is(Kind.PrefixedText) { throw unsupported(item.span) }
            GenericType.StaticText
        },
        NodeKind.Field => {
            let base = node(parsed, child(parsed, item, 0u32))
            if signature.implicit_read && base.kind.is(NodeKind.Name),
                let present(slot) = parameters.get(try name(bytes, parsed, base)),
                let GenericType.ReadInterface(_) = signature.parameters[*slot] {
                throw CheckError(CheckPhase.Type, item.span, "field access requires a product value")
            }
            if !signature.implicit_read { throw unsupported(item.span) }
            let actual = try check_generic_value(context, signature, parameters, mut moved,
                child(parsed, item, 0u32), false, false, none, true)
            let (product, borrowed) = match take actual {
                GenericType.ReadProduct(product) => (product, true),
                GenericType.Product(product) => (product, false),
                _ => { throw CheckError(CheckPhase.Type, item.span, "field access requires a product value") }
            }
            let (_, field) = try product_field(context, product, item)
            if borrowed && has_byte_tail(context.layouts[product.module_index][product.index]) {
                if !projecting { throw unsupported(item.span) }
                return GenericType.Bytes
            }
            if borrowed { try require_borrow_field(field, item.span) }
            match field {
                ValueType.Concrete(scalar) => GenericType.Scalar(scalar),
                ValueType.Product(product) => GenericType.Product(product),
                _ => { throw unsupported(item.span) }
            }
        },
        NodeKind.Index => {
            if !signature.implicit_read { throw unsupported(item.span) }
            let base = try check_generic_value(context, signature, parameters, mut moved, child(parsed, item, 0u32),
                false, false, none, true)
            let GenericType.Bytes = base else { throw unsupported(item.span) }
            let operand = child(parsed, item, 1u32)
            let index = try check_generic_value(context, signature, parameters, mut moved, operand, false, false, present(Scalar.I32))
            if !same_generic_type(index, GenericType.Scalar(Scalar.Usize)) {
                try require_generic_type(index, GenericType.Scalar(Scalar.I32), node(parsed, operand).span)
            }
            GenericType.Scalar(Scalar.U8)
        },
        NodeKind.Integer => {
            let span = item.span
            let (suffix, magnitude) = try integer(read bytes[span.begin as usize..span.end as usize], span)
            let scalar = if let present(scalar) = suffix { scalar }
                else if let present(scalar) = expected, scalar.integer_width() != 0u32 { scalar }
                else { Scalar.I32 }
            let width = scalar.integer_width() - (scalar.is_signed() as u32)
            if width < 128u32 && magnitude >= (1u128 << width) {
                throw CheckError(CheckPhase.Type, span, "integer literal is outside its type's range")
            }
            GenericType.Scalar(scalar)
        },
        NodeKind.Binary => {
            let op = try operator_span(parsed, item)
            let spelling = read bytes[op.begin as usize..op.end as usize]
            if spelling != b"+" && spelling != b"-" && spelling != b"*" && spelling != b"/" && spelling != b"%" {
                throw unsupported(op)
            }
            let lhs = child(parsed, item, 0u32)
            let rhs = child(parsed, item, 1u32)
            let left = try check_generic_value(context, signature, parameters, mut moved, lhs, false, false, expected)
            let GenericType.Scalar(scalar) = left else { throw unsupported(op) }
            if scalar.integer_width() == 0u32 {
                throw CheckError(CheckPhase.Type, op, "arithmetic operands must be integers of the same type")
            }
            let right = try check_generic_value(context, signature, parameters, mut moved, rhs, false, false, present(scalar))
            try require_generic_type(right, left, node(parsed, rhs).span)
            left
        },
        NodeKind.Name => {
            let spelling = try name(bytes, parsed, item)
            if let present(index) = moved.find_local(spelling.as_slice()) {
                let value = moved.locals[index].value
                let slot = signature.parameters.len() + index
                return try use_generic_binding(mut moved.slots, slot, value, true, taking, item.span)
            }
            let present(slot) = parameters.get(spelling) else {
                throw CheckError(CheckPhase.Name, item.span, "unresolved value in generic function")
            }
            let slot = *slot
            let value_type = signature.parameters[slot]
            if let GenericType.FormatMessage(_) = value_type {
                throw CheckError(CheckPhase.Type, item.span, "a 'format' parameter can only be forwarded to another 'format' parameter or used as a method receiver")
            }
            if let GenericType.MutScalar(scalar) = value_type {
                if taking { throw CheckError(CheckPhase.Ownership, item.span, "cannot move out of a viewed place") }
                return GenericType.Scalar(scalar)
            }
            if let GenericType.ReadInterface(_) | GenericType.MutProduct(_) | GenericType.MutParameter(_) = value_type {
                throw unsupported(item.span)
            }
            try use_generic_binding(mut moved.slots, slot, value_type, signature.takes[slot], taking, item.span)
        },
        NodeKind.Unary => {
            let op = try operator_span(parsed, item)
            if read bytes[op.begin as usize..op.end as usize] == b"read" {
                let operand = child(parsed, item, 0u32)
                let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, false)
                if let GenericType.ReadRefCell(_, _) = actual { return actual }
                throw unsupported(item.span)
            }
            if signature.implicit_read || read bytes[op.begin as usize..op.end as usize] != b"take" {
                throw unsupported(item.span)
            }
            try check_generic_value(context, signature, parameters, mut moved, child(parsed, item, 0u32), false, true)
        },
        NodeKind.Assign => {
            let lhs = child(parsed, item, 0u32)
            let target = node(parsed, ungroup(parsed, lhs))
            let op = try operator_span(parsed, item)
            let spelling = read bytes[op.begin as usize..op.end as usize]
            if target.kind.is(NodeKind.Name) {
                let binding = try name(bytes, parsed, target)
                if moved.find_local(binding.as_slice()).is_none(), let present(slot) = parameters.get(binding),
                    let GenericType.MutScalar(scalar) = signature.parameters[*slot] {
                    if spelling != b"=" {
                        if spelling != b"+=" && spelling != b"-=" && spelling != b"*=" &&
                            spelling != b"/=" && spelling != b"%=" { throw unsupported(op) }
                        if scalar.integer_width() == 0u32 {
                            throw CheckError(CheckPhase.Type, item.span, "operator is not available for this scalar type")
                        }
                    }
                    let rhs = child(parsed, item, 1u32)
                    let actual = try check_generic_value(context, signature, parameters, mut moved, rhs, false, false, present(scalar))
                    try require_generic_type(actual, GenericType.Scalar(scalar), node(parsed, rhs).span)
                    if let GenericType.Scalar(Scalar.Never) = actual { return actual }
                    return GenericType.Scalar(Scalar.Unit)
                }
            }
            let present((_, slot)) = try generic_cell_deref(context, signature, parameters, moved, lhs,
                moved.unsafe_context) else { throw unsupported(item.span) }
            if spelling != b"=" { throw unsupported(op) }
            let rhs = node(parsed, ungroup(parsed, child(parsed, item, 1u32)))
            if rhs.kind.is(NodeKind.Present) {
                let operand = child(parsed, rhs, 0u32)
                let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, true)
                try require_generic_type(actual, GenericType.RefCell(slot), node(parsed, operand).span)
                if let GenericType.Scalar(Scalar.Never) = actual { return actual }
            } else if !rhs.kind.is(NodeKind.None) { throw unsupported(rhs.span) }
            GenericType.Scalar(Scalar.Unit)
        },
        NodeKind.Return => {
            if !tail {
                let GenericType.ReadRefCell(_, _) = signature.result else { throw unsupported(item.span) }
            }
            if item.children.end - item.children.begin != 1u32 { throw unsupported(item.span) }
            let actual = try check_generic_value(context, signature, parameters, mut moved,
                child(parsed, item, 0u32), true, false, expected)
            try require_generic_type(actual, signature.result, item.span)
            GenericType.Scalar(Scalar.Never)
        },
        NodeKind.Throw => {
            let present(error) = signature.error else {
                throw CheckError(CheckPhase.Effects, item.span, "throw requires a typed failure result")
            }
            let scalar = if let GenericType.Scalar(value) = error { present(value) } else { none }
            let operand = child(parsed, item, 0u32)
            let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, false, scalar)
            try require_generic_type(actual, error, node(parsed, operand).span)
            GenericType.Scalar(Scalar.Never)
        },
        NodeKind.If => {
            if item.children.end - item.children.begin != 3u32 { throw unsupported(item.span) }
            let condition = child(parsed, item, 0u32)
            let test = try check_generic_value(context, signature, parameters, mut moved, condition, false, false, present(Scalar.Bool))
            try require_generic_type(test, GenericType.Scalar(Scalar.Bool), node(parsed, condition).span)
            let before = moved.slots.as_slice().to_vec()
            let lhs = try check_generic_value(context, signature, parameters, mut moved, child(parsed, item, 1u32), tail, false, expected)
            let consequent = moved.slots.as_slice().to_vec()
            moved.slots = take before
            let rhs = try check_generic_value(context, signature, parameters, mut moved, child(parsed, item, 2u32), tail, false, expected)
            if let GenericType.Scalar(Scalar.Never) = lhs { return rhs }
            if let GenericType.Scalar(Scalar.Never) = rhs {
                moved.slots = take consequent
                return lhs
            }
            try require_generic_type(rhs, lhs, item.span)
            for index in 0usize..moved.slots.len() { moved.slots[index] = moved.slots[index] || consequent[index] }
            lhs
        },
        NodeKind.Match => try check_generic_match(context, signature, parameters, mut moved, item, tail, expected),
        NodeKind.Tuple => {
            if let GenericType.TupleResult(result) = signature.result {
                if !tail || signature.constant { throw unsupported(item.span) }
                let tuple = node(parsed, result)
                let count = tuple.children.end - tuple.children.begin
                if item.children.end - item.children.begin != count {
                    throw CheckError(CheckPhase.Type, item.span, "tuple element count does not match its type")
                }
                for index in 0u32..count {
                    let component = node(parsed, child(parsed, tuple, index))
                    let required = try generic_tuple_component(context, context.owner.module_index, signature, component)
                    let scalar = if let GenericType.Scalar(value) = required { present(value) } else { none }
                    let operand = child(parsed, item, index)
                    let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false,
                        false, scalar)
                    if let GenericType.Scalar(Scalar.Never) = actual {
                        if index + 1u32 != count { throw unsupported(node(parsed, operand).span) }
                        return actual
                    }
                    try require_generic_type(actual, required, node(parsed, operand).span)
                }
                return signature.result
            }
            let GenericType.Product(product) = signature.result else { throw unsupported(item.span) }
            if !tail || signature.constant ||
                !context.declarations[product.module_index].products[product.index].members.kind.is(NodeKind.TypeTuple) {
                throw unsupported(item.span)
            }
            try check_generic_copy_fields(context, signature, parameters, mut moved, product, item, item.span)
            GenericType.Product(product)
        },
        NodeKind.Call => {
            let application = node(parsed, child(parsed, item, 0u32))
            if !signature.constant, let present(root) = take try ref_cell_new_root(context, application),
                moved.find_local(root.as_slice()).is_none(), !parameters.contains_key(root),
                unshadowed_core_module(context, context.owner.module_index, root), context.libraries.contains_key(root) {
                let args = node(parsed, child(parsed, item, 1u32))
                if args.children.end - args.children.begin != 1u32 {
                    throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
                }
                let operand = child(parsed, args, 0u32)
                let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, true)
                if let GenericType.Scalar(Scalar.Never) = actual { return actual }
                let GenericType.Parameter(slot) = actual else { throw unsupported(node(parsed, operand).span) }
                return GenericType.RefCell(slot)
            }
            if let present(root) = take try intrinsic_root(context, application, b"abort", b"intrinsics"),
                moved.find_local(root.as_slice()).is_none(), !parameters.contains_key(root),
                unshadowed_core_module(context, context.owner.module_index, root) {
                let args = node(parsed, child(parsed, item, 1u32))
                if args.children.begin != args.children.end {
                    throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
                }
                return GenericType.Scalar(Scalar.Never)
            }
            if !signature.implicit_read && application.kind.is(NodeKind.Field) {
                let base = node(parsed, child(parsed, application, 0u32))
                if base.kind.is(NodeKind.Name) {
                    let spelling = try name(bytes, parsed, base)
                    if moved.find_local(spelling.as_slice()).is_none(), let present(slot) = parameters.get(spelling) {
                        let method = node(parsed, child(parsed, application, 1u32))
                        let args = node(parsed, child(parsed, item, 1u32))
                        let parameter = signature.parameters[*slot]
                        if let GenericType.ReadSliceParameter(_, _) | GenericType.Bytes = parameter {
                            let member = try name(bytes, parsed, method)
                            if member.as_slice() != b"len" { throw unsupported(method.span) }
                            if args.children.begin != args.children.end {
                                throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
                            }
                            if let present(span) = capturing {
                                throw CheckError(CheckPhase.Effects, span, "try/capture requires a typed throwing expression")
                            }
                            return GenericType.Scalar(Scalar.Usize)
                        }
                        if let GenericType.MutParameter(index) = parameter {
                            return try check_generic_mut_method(context, signature, parameters, mut moved, index, method, args, capturing)
                        }
                    }
                }
            }
            if let present(span) = capturing, !application.kind.is(NodeKind.GenericApply) {
                throw unsupported(span)
            }
            if signature.implicit_read {
                if !application.kind.is(NodeKind.Field) { throw unsupported(application.span) }
                let base = node(parsed, child(parsed, application, 0u32))
                let method = node(parsed, child(parsed, application, 1u32))
                let method_name = try name(bytes, parsed, method)
                let args = node(parsed, child(parsed, item, 1u32))
                if !base.kind.is(NodeKind.Name) {
                    if method_name.as_slice() != b"len" || args.children.begin != args.children.end { throw unsupported(item.span) }
                    let value = try check_generic_value(context, signature, parameters, mut moved,
                        child(parsed, application, 0u32), false, false, none, true)
                    let GenericType.Bytes = value else { throw unsupported(base.span) }
                    return GenericType.Scalar(Scalar.Usize)
                }
                let present(slot) = parameters.get(try name(bytes, parsed, base)) else { throw unsupported(base.span) }
                let GenericType.ReadInterface(bound) = signature.parameters[*slot] else { throw unsupported(base.span) }
                let declared = try inherited_read_contract(context.declarations, bound, method_name, method.span)
                let table = read context.declarations[declared.module_index].interfaces
                let present(contract) = table.read_contract(declared.index, method_name) else {
                    panic("resolved superinterface method is not in its declaring interface")
                }
                let result = try table.read_result(contract, method.span)
                if args.children.end - args.children.begin != contract.parameters.len() as u32 {
                    throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
                }
                for index in 0usize..contract.parameters.len() {
                    let operand = child(parsed, args, index as u32)
                    let interfaces.ContractParameter.Value(scalar) = contract.parameters[index] else {
                        throw unsupported(node(parsed, operand).span)
                    }
                    let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false,
                        false, present(scalar))
                    try require_generic_type(actual, GenericType.Scalar(scalar), node(parsed, operand).span)
                }
                if let DataType.Scalar(scalar) = result { return GenericType.Scalar(scalar) }
                if projecting {
                    match result {
                        DataType.ReadProductPlace(product) | DataType.ReadByteProduct(product) => { return GenericType.ReadProduct(product) },
                        _ => {}
                    }
                }
                throw unsupported(item.span)
            }
            if application.kind.is(NodeKind.Name) {
                let spelling = try name(bytes, parsed, application)
                if moved.find_local(spelling.as_slice()).is_none(), let present(slot) = parameters.get(spelling),
                    let GenericType.DirectCallback(_, callback) = signature.parameters[*slot] {
                    let args = node(parsed, child(parsed, item, 1u32))
                    let expected_inputs = node(parsed, callback.inputs)
                    if args.children.end - args.children.begin != expected_inputs.children.end - expected_inputs.children.begin {
                        throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
                    }
                    if callback.taking {
                        if moved.slots[*slot] {
                            throw CheckError(CheckPhase.Ownership, application.span, "consuming callable may have been moved")
                        }
                        moved.slots[*slot] = true
                    }
                    return match callback.output {
                        CallbackOutput.Parameter(slot) => GenericType.Parameter(slot),
                        CallbackOutput.Scalar(scalar) => GenericType.Scalar(scalar),
                        CallbackOutput.Deferred(output) => GenericType.DeferredResult(output)
                    }
                }
                if moved.find_local(spelling.as_slice()).is_present() || parameters.contains_key(spelling) {
                    throw unsupported(application.span)
                }
                if let present((origin, slot)) = dependent_product_parts(signature.result),
                    let present(target) = try constructor_target(context, context.owner.module_index, spelling, application.span),
                    origin.is(target) {
                    let definition = source_file(context.sources, origin.module_index)
                    let header = read context.declarations[origin.module_index].products[origin.index]
                    let args = node(parsed, child(parsed, item, 1u32))
                    var index = 0u32
                    for position in header.members.children.begin..header.members.children.end {
                        let field = node(definition.syntax, definition.syntax.children[position as usize])
                        if field.kind.is(NodeKind.Destructor) { continue }
                        if index >= args.children.end - args.children.begin {
                            throw CheckError(CheckPhase.Type, item.span, "constructor argument count does not match its fields")
                        }
                        let (_, annotation, exported) = try product_member(definition.bytes.as_slice(), definition.syntax, field)
                        if !exported && !inside_module(context.sources, context.owner.module_index, origin.module_index) {
                            throw CheckError(CheckPhase.Name, application.span, "constructor has a private product field")
                        }
                        let ty = try dependent_constructor_field(context, origin, slot, annotation)
                        let scalar = if let GenericType.Scalar(value) = ty { present(value) } else { none }
                        let operand = child(parsed, args, index)
                        let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, false, scalar)
                        try require_generic_type(actual, ty, node(parsed, operand).span)
                        index += 1u32
                    }
                    if index != args.children.end - args.children.begin {
                        throw CheckError(CheckPhase.Type, item.span, "constructor argument count does not match its fields")
                    }
                    return signature.result
                }
                let target = try constructor_target(context, context.owner.module_index, spelling, application.span)
                let present(product) = try generated_constructor(context, target, application.span) else {
                    let args = node(parsed, child(parsed, item, 1u32))
                    if signature.constant || args.children.end - args.children.begin != 1u32 ||
                        macro_reference_scope(source, application.span.begin).is_present() { throw unsupported(application.span) }
                    let actual = node(parsed, ungroup(parsed, child(parsed, args, 0u32)))
                    if !actual.kind.is(NodeKind.Unary) { throw unsupported(actual.span) }
                    let access = try operator_span(parsed, actual)
                    if read bytes[access.begin as usize..access.end as usize] != b"mut" { throw unsupported(access) }
                    let operand = node(parsed, ungroup(parsed, child(parsed, actual, 0u32)))
                    if !operand.kind.is(NodeKind.Name) { throw unsupported(operand.span) }
                    let binding = try name(bytes, parsed, operand)
                    if moved.find_local(binding.as_slice()).is_present() { throw unsupported(operand.span) }
                    let present(slot) = parameters.get(binding) else { throw unsupported(operand.span) }
                    let GenericType.MutProduct(product) = signature.parameters[*slot] else {
                        throw CheckError(CheckPhase.Ownership, operand.span, "mut view requires a mutable place")
                    }
                    let target = try function_target(context, context.owner.module_index, spelling, application.span)
                    let owner = read context.declarations[target.module_index]
                    let present(index) = owner.definition_ids[target.index] else { throw unsupported(application.span) }
                    let function = read owner.functions[index]
                    try require_call_safety(function.unsafe_call, moved.unsafe_context, item.span)
                    if function.error.is_present() {
                        throw CheckError(CheckPhase.Effects, item.span, "throwing call requires try or capture")
                    }
                    if function.parameters.len() != 1usize ||
                        !function.parameters[0usize].is(DataType.ProductPlace(product)) {
                        throw CheckError(CheckPhase.Type, actual.span, "argument does not match the parameter type")
                    }
                    let DataType.Scalar(result) = function.result else { throw unsupported(item.span) }
                    return GenericType.Scalar(result)
                }
                let args = node(parsed, child(parsed, item, 1u32))
                try check_generic_copy_fields(context, signature, parameters, mut moved, product, args, application.span)
                return GenericType.Product(product)
            }
            if !application.kind.is(NodeKind.GenericApply) { throw unsupported(application.span) }
            let callee = node(parsed, child(parsed, application, 0u32))
            if let present((root, identity)) = take try type_query(context, callee),
                moved.find_local(root.as_slice()).is_none(),
                !parameters.contains_key(root),
                macro_reference_scope(source, callee.span.begin).is_none(),
                unshadowed_core_module(context, context.owner.module_index, root) {
                if let present(at) = capturing {
                    throw CheckError(CheckPhase.Effects, at, "try/capture requires a typed throwing expression")
                }
                let args = node(parsed, child(parsed, item, 1u32))
                let ty = try type_query_annotation(parsed, application, args)
                if (try generic_parameter(bytes, parsed, ty, signature.names)).is_none() {
                    if identity { let _ = try checked_type_identity(context, ty) }
                    else { let _ = try generic_call_argument(context, ty) }
                }
                return if identity { GenericType.Scalar(Scalar.U64) } else { GenericType.StaticText }
            }
            if macro_reference_scope(source, callee.span.begin).is_present() {
                throw unsupported(callee.span)
            }
            let scope = context.owner.module_index
            let target = if callee.kind.is(NodeKind.Field) {
                let owner = node(parsed, child(parsed, callee, 0u32))
                if !owner.kind.is(NodeKind.Name) { throw unsupported(owner.span) }
                let spelling = try name(bytes, parsed, owner)
                if moved.find_local(spelling.as_slice()).is_present() || parameters.contains_key(spelling) {
                    throw unsupported(owner.span)
                }
                for parameter in signature.names.as_slice() {
                    if parameter.as_slice() == spelling.as_slice() { throw unsupported(owner.span) }
                }
                let member = node(parsed, child(parsed, callee, 1u32))
                let present(method) = try static_method_declaration(context, scope, spelling, owner.span, member) else {
                    throw unsupported(callee.span)
                }
                method
            } else {
                if !callee.kind.is(NodeKind.Name) { throw unsupported(callee.span) }
                let spelling = try name(bytes, parsed, callee)
                if moved.find_local(spelling.as_slice()).is_present() || parameters.contains_key(spelling) {
                    throw unsupported(callee.span)
                }
                try function_target(context, scope, spelling, callee.span)
            }
            let header = read context.declarations[target.module_index].function_headers[target.index]
            let present(called) = header.generics.as_view() else {
                throw CheckError(CheckPhase.Type, callee.span, "function does not take type arguments")
            }
            if called.implicit_read { throw unsupported(application.span) }
            try require_call_safety(header.unsafe_call, moved.unsafe_context, item.span)
            if signature.constant && !called.constant {
                throw CheckError(CheckPhase.Type, callee.span, "const function requires a const callee")
            }
            let types = node(parsed, child(parsed, application, 1u32))
            let region_count = called.regions.len()
            var region_arguments = with_capacity<usize>(region_count)
            for position in types.children.begin..types.children.end {
                let argument = node(parsed, parsed.children[position as usize])
                if !argument.kind.is(NodeKind.TypeRegionArgument) { continue }
                if region_arguments.len() == region_count {
                    throw CheckError(CheckPhase.Region, argument.span, "excess explicit region arguments")
                }
                if argument.children.end - argument.children.begin != 1u32 { throw unsupported(argument.span) }
                let region_name = node(parsed, child(parsed, argument, 0u32))
                region_arguments.push(try generic_region(bytes, parsed, region_name, signature.regions))
            }
            if region_arguments.len() != region_count {
                throw CheckError(CheckPhase.Feature, types.span, "native generic region inference is not supported yet")
            }
            if (types.children.end - types.children.begin) as usize - region_count != called.names.len() {
                throw CheckError(CheckPhase.Type, types.span, "generic argument count does not match its type parameters")
            }
            var arguments = with_capacity<GenericType>(called.names.len())
            var unchanged = true
            for position in types.children.begin..types.children.end {
                let id = parsed.children[position as usize]
                if node(parsed, id).kind.is(NodeKind.TypeRegionArgument) { continue }
                let argument = try generic_type_argument(parsed, id)
                let index = arguments.len()
                let bound = read called.bounds[index]
                if bound.callback.is_present() { throw unsupported(argument.span) }
                if let present(slot) = try generic_parameter(bytes, parsed, argument, signature.names) {
                    try require_generic_bounds(bound, signature.bounds[slot].unsized,
                        signature.bounds[slot].static_bound.is_present(), argument.span)
                    unchanged = unchanged && slot == index
                    arguments.push(GenericType.Parameter(slot))
                } else {
                    if !argument.kind.is(NodeKind.TypeName) { throw unsupported(argument.span) }
                    let concrete = try generic_call_argument(context, argument)
                    try require_concrete_bounds(context, bound, concrete, argument.span)
                    let GenericArgument.Named(ty) = concrete else { throw unsupported(argument.span) }
                    arguments.push(match ty {
                        Pointee.Scalar(scalar) => GenericType.Scalar(scalar),
                        Pointee.Product(product) => GenericType.Product(product),
                        Pointee.Enumeration(id) => GenericType.Enumeration(id)
                    })
                    unchanged = false
                }
            }
            for index in 0usize..arguments.len() {
                if let GenericType.Parameter(slot) = arguments[index] {
                    for obligation in generic_obligations(called.bounds[index]) {
                        if !unchanged { throw unsupported(types.span) }
                        try require_abstract_interface(signature.bounds[slot], obligation, region_arguments.as_slice(), types.span)
                    }
                }
            }
            let args = node(parsed, child(parsed, item, 1u32))
            if args.children.end - args.children.begin != called.parameters.len() as u32 {
                throw CheckError(CheckPhase.Type, args.span, "function argument count does not match its parameters")
            }
            var completes = true
            for index in 0usize..called.parameters.len() {
                let operand = child(parsed, args, index as u32)
                let span = node(parsed, operand).span
                let required = try remap_generic_type(called.parameters[index], arguments.as_slice(),
                    region_arguments.as_slice(), unchanged, span)
                let expected = if let GenericType.Scalar(scalar) = required { present(scalar) } else { none }
                let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false,
                    called.takes[index], expected)
                try require_generic_type(actual, required, span)
                if let GenericType.Scalar(Scalar.Never) = actual {
                    if index + 1usize != called.parameters.len() { throw unsupported(span) }
                    completes = false
                }
            }
            let result = try remap_generic_type(called.result, arguments.as_slice(), region_arguments.as_slice(), unchanged, item.span)
            if let present(at) = capturing {
                let present(error) = called.error else {
                    throw CheckError(CheckPhase.Effects, at, "try/capture requires a typed throwing expression")
                }
                let problem = try remap_generic_type(error, arguments.as_slice(), region_arguments.as_slice(), unchanged, item.span)
                let ok = try generic_capture_payload(context, result, item.span)
                let err = try generic_capture_payload(context, problem, item.span)
                if completes { return GenericType.CapturedOutcome(ok, err) }
            } else {
                if called.error.is_present() {
                    throw CheckError(CheckPhase.Effects, item.span, "throwing call requires try or capture")
                }
                if completes { return result }
            }
            GenericType.Scalar(Scalar.Never)
        },
        _ => { throw unsupported(item.span) }
    }
}

fn remap_generic_type(value: GenericType, read arguments: [GenericType], read regions: [usize],
    unchanged: bool, span: Span): GenericType throws CheckError {
    match value {
        GenericType.Parameter(slot) => arguments[slot],
        GenericType.ReadSliceParameter(slot, region_slot) => {
            let GenericType.Parameter(element) = arguments[slot] else { throw unsupported(span) }
            GenericType.ReadSliceParameter(element, regions[region_slot])
        },
        GenericType.Scalar(_) | GenericType.Product(_) | GenericType.Enumeration(_) | GenericType.Pointer(_) | GenericType.StaticText | GenericType.Bytes => value,
        GenericType.TupleResult(_) => { throw unsupported(span) },
        _ => {
            if !unchanged { throw unsupported(span) }
            value
        }
    }
}

fn generic_capture_payload<region r>(read context: Context<region r>, value: GenericType, span: Span): GenericPayload throws CheckError {
    if let GenericType.Parameter(slot) = value { return GenericPayload.Parameter(slot) }
    if let GenericType.Product(product) = value {
        if !context.declarations[product.module_index].products[product.index].copyable ||
            !context.layouts[product.module_index][product.index].value_eligible { throw unsupported(span) }
    } else if let GenericType.Enumeration(id) = value {
        let enumeration = read context.declarations[id.module_index].enumerations[id.index]
        if !enumeration.copyable || !enumeration.value_eligible { throw unsupported(span) }
    }
    let present(ty) = concrete_generic_type(value) else { throw unsupported(span) }
    let present(payload) = ty.effect_payload() else { throw unsupported(span) }
    GenericPayload.Concrete(payload)
}

fn check_generic_copy_fields<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, product: ProductId, arguments: SyntaxNode,
    span: Span): Unit throws CheckError {
    let parsed = read context.source.syntax
    let state = read context.layouts[product.module_index][product.index]
    if !state.value_eligible { throw unsupported(span) }
    if (arguments.children.end - arguments.children.begin) as usize != state.fields.len() {
        let message = if arguments.kind.is(NodeKind.Tuple) { "tuple element count does not match its type" }
            else { "constructor argument count does not match its fields" }
        throw CheckError(CheckPhase.Type, arguments.span, message)
    }
    let accessible = inside_module(context.sources, context.owner.module_index, product.module_index)
    for index in 0usize..state.fields.len() {
        let field = read state.fields[index]
        if !accessible && !field.exported {
            throw CheckError(CheckPhase.Name, span, "constructor has a private product field")
        }
        let operand = child(parsed, arguments, index as u32)
        let span = node(parsed, operand).span
        let (expected, scalar) = match field.field_type {
            FieldType.Scalar(scalar) => (GenericType.Scalar(scalar), present(scalar)),
            FieldType.Product(id) => (GenericType.Product(id), none),
            _ => { throw unsupported(span) }
        }
        let actual = try check_generic_value(context, signature, parameters, mut moved, operand, false, false, scalar)
        try require_generic_type(actual, expected, span)
    }
}

fn use_generic_binding(mut slots: List<bool>, slot: usize, value: GenericType, owned: bool,
    taking: bool, span: Span): GenericType throws CheckError {
    if let GenericType.DirectCallback(_, _) = value { throw unsupported(span) }
    if slots[slot] { throw CheckError(CheckPhase.Ownership, span, "generic binding has already been moved") }
    if taking, let GenericType.ReadProduct(_) | GenericType.ReadByteProduct(_) | GenericType.ReadSliceParameter(_, _) | GenericType.Bytes = value {
        throw CheckError(CheckPhase.Ownership, span, "cannot move from a readonly place")
    }
    if taking, let GenericType.ReadRefCell(_, _) | GenericType.RefCellParameter(_, _) = value {
        throw CheckError(CheckPhase.Ownership, span, "cannot move from a readonly place")
    }
    if let GenericType.RefCell(_) = value, !taking || !owned {
        throw CheckError(CheckPhase.Ownership, span, "an owned place must be moved with take")
    }
    if let GenericType.DependentProduct(_, _) = value, !taking || !owned {
        throw CheckError(CheckPhase.Ownership, span, "dependent product requires an owned value and a consuming use")
    }
    if let GenericType.Parameter(_) | GenericType.Outcome(_, _) | GenericType.CapturedOutcome(_, _) = value, !taking || !owned {
        throw CheckError(CheckPhase.Type, span, "unbounded type parameter requires an owned value and a consuming use")
    }
    if taking { slots[slot] = true }
    value
}

fn generic_payload(payload: EffectPayload, span: Span): GenericType throws CheckError {
    match payload {
        EffectPayload.Scalar(scalar) => GenericType.Scalar(scalar),
        EffectPayload.Product(id) => GenericType.Product(id),
        EffectPayload.Enumeration(id) => GenericType.Enumeration(id),
        EffectPayload.Pointer(pointer) => GenericType.Pointer(pointer),
        _ => { throw unsupported(span) }
    }
}

fn bind_generic_pattern<region r>(read context: Context<region r>, mut moved: GenericMoves, id: NodeId,
    value: GenericType): Unit throws CheckError {
    let parsed = read context.source.syntax
    let pattern = node(parsed, id)
    if pattern.kind.is(NodeKind.Name) {
        moved.bind(try name(context.source.bytes.as_slice(), parsed, pattern), value)
        return
    }
    if !pattern.kind.is(NodeKind.PatternTuple) { throw unsupported(pattern.span) }
    let GenericType.Product(product) = value else {
        if let GenericType.Parameter(_) = value { throw unsupported(pattern.span) }
        throw CheckError(CheckPhase.Type, pattern.span, "tuple pattern requires a tuple value")
    }
    var entries = List<(NodeId, TupleComponent)>()
    var names = Set<List<u8>>()
    try collect_tuple_pattern(context, id, TupleComponent.Pointee(Pointee.Product(product)), mut entries, mut names)
    for (binding, field) in entries.as_slice() {
        let leaf = node(parsed, binding)
        if !leaf.kind.is(NodeKind.Name) { continue }
        let ty = match field {
            TupleComponent.Pointee(Pointee.Scalar(scalar)) => GenericType.Scalar(scalar),
            TupleComponent.Pointee(Pointee.Product(product)) => GenericType.Product(product),
            TupleComponent.Pointee(Pointee.Enumeration(id)) => GenericType.Enumeration(id),
            TupleComponent.Outcome(_) => { throw unsupported(leaf.span) }
        }
        moved.bind(try name(context.source.bytes.as_slice(), parsed, leaf), ty)
    }
}

fn generic_cell_deref<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, read moved: GenericMoves, id: NodeId,
    unsafe_context: bool): (usize, usize)? throws CheckError {
    let parsed = read context.source.syntax
    let present((base, arguments)) = try optional_cell_access(context.source, id) else { return none }
    let spelling = try name(context.source.bytes.as_slice(), parsed, base)
    if moved.find_local(spelling.as_slice()).is_present() { return none }
    let present(index) = parameters.get(spelling) else { return none }
    let GenericType.RefCellParameter(_, slot) = signature.parameters[*index] else { return none }
    try validate_cell_access(node(parsed, id).span, arguments, unsafe_context)
    present((*index, slot))
}

fn check_generic_match<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, item: SyntaxNode,
    tail: bool, expected: Scalar?): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let source = child(parsed, item, 0u32)
    let outcome = if let present(token) = item.operation {
        let access = parsed.tokens[token as usize].span
        if read bytes[access.begin as usize..access.end as usize] != b"take" { throw unsupported(access) }
        let value = try check_generic_value(context, signature, parameters, mut moved, source, false, true)
        if let GenericType.Outcome(_, _) | GenericType.CapturedOutcome(_, _) = value {}
        else { throw unsupported(node(parsed, source).span) }
        value
    } else {
        let present((operand, unsafe_context, discarded)) = try optional_cell_read(context.source, source, moved.unsafe_context) else {
            throw unsupported(item.span)
        }
        let present((parameter, slot)) = try generic_cell_deref(context, signature, parameters, moved, operand, unsafe_context) else {
            throw unsupported(node(parsed, operand).span)
        }
        if discarded { throw CheckError(CheckPhase.Type, node(parsed, source).span, "optional patterns require an optional scrutinee") }
        GenericType.OptionalRefCell(slot, parameter)
    }
    let before = moved.slots.as_slice().to_vec()
    var joined = before.as_slice().to_vec()
    var succeeded = false
    var failed = false
    var result = GenericType.Scalar(Scalar.Never)
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm = node(parsed, parsed.children[position as usize])
        let pattern = node(parsed, child(parsed, arm, 0u32))
        let arity = pattern.children.end - pattern.children.begin
        if arm.children.end - arm.children.begin != 2u32 || !pattern.kind.is(NodeKind.PatternVariant) ||
            arity == 0u32 { throw unsupported(pattern.span) }
        let tag = node(parsed, child(parsed, pattern, 0u32)).span
        let spelling = read bytes[tag.begin as usize..tag.end as usize]
        let alternate = if let GenericType.OptionalRefCell(_, _) = outcome { try optional_pattern(spelling, arity, pattern.span) } else {
            if arity != 2u32 || (spelling != b"success" && spelling != b"failure") { throw unsupported(pattern.span) }
            spelling == b"failure"
        }
        if (alternate && failed) || (!alternate && succeeded) {
            throw CheckError(CheckPhase.Type, arm.span, "unreachable match arm")
        }
        if alternate { failed = true } else { succeeded = true }
        moved.slots = before.as_slice().to_vec()
        let mark = moved.locals.len()
        if arity == 2u32 {
            let binding_id = child(parsed, pattern, 1u32)
            let binding = node(parsed, binding_id)
            if !binding.kind.is(NodeKind.PatternWildcard) {
                let ty = match outcome {
                    GenericType.OptionalRefCell(slot, source) => GenericType.ReadRefCell(slot, source),
                    GenericType.Outcome(slot, err) =>
                        if alternate { try generic_payload(err, binding.span) } else { GenericType.Parameter(slot) },
                    GenericType.CapturedOutcome(ok, err) => match if alternate { err } else { ok } {
                        GenericPayload.Parameter(slot) => GenericType.Parameter(slot),
                        GenericPayload.Concrete(payload) => try generic_payload(payload, binding.span)
                    },
                    _ => { panic("checked match input is not tagged") }
                }
                try bind_generic_pattern(context, mut moved, binding_id, ty)
            }
        }
        let branch = child(parsed, arm, 1u32)
        let actual = try check_generic_value(context, signature, parameters, mut moved, branch, tail, false, expected)
        moved.restore(mark)
        if let GenericType.Scalar(Scalar.Never) = actual { continue }
        if let GenericType.Scalar(Scalar.Never) = result { result = actual }
        else { try require_generic_type(actual, result, node(parsed, branch).span) }
        for index in 0usize..joined.len() { joined[index] = joined[index] || moved.slots[index] }
    }
    if !succeeded || !failed { throw CheckError(CheckPhase.Type, item.span, "nonexhaustive match") }
    moved.slots = take joined
    result
}

fn check_generic_body<region r>(read context: Context<region r>, read header: FunctionHeader, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>): Unit throws CheckError {
    if let GenericType.TupleResult(result) = signature.result {
        let parsed = read context.source.syntax
        let tuple = node(parsed, result)
        for position in tuple.children.begin..tuple.children.end {
            let _ = try generic_tuple_component(context, context.owner.module_index, signature,
                node(parsed, parsed.children[position as usize]))
        }
    }
    var moved = GenericMoves(with_capacity<bool>(signature.parameters.len()), List<GenericLocal>(), header.unsafe_call)
    for _ in 0usize..signature.parameters.len() { moved.slots.push(false) }
    let expected = if let GenericType.Scalar(scalar) = signature.result { present(scalar) } else { none }
    let actual = try check_generic_value(context, signature, parameters, mut moved, header.body, true, false, expected)
    try require_generic_type(actual, signature.result, node(context.source.syntax, header.body).span)
    for index in 0usize..signature.parameters.len() {
        if let GenericType.Parameter(_) = signature.parameters[index], !signature.takes[index] {
            throw unsupported(node(context.source.syntax, header.parameters[index]).span)
        }
    }
}

fn bare_signature(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, read header: FunctionHeader): GenericSignature? throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var found = false
    var parameters = with_capacity<GenericType>(header.parameters.len())
    for id in header.parameters.as_slice() {
        let parameter = node(parsed, id)
        let annotation = node(parsed, child(parsed, parameter, 1u32))
        if annotation.kind.is(NodeKind.TypeName),
            let present(NominalType.Interface(bound)) = try annotation_nominal(sources, declarations,
                mounts, libraries, owner, annotation) {
            try declarations[bound.module_index].interfaces.require_bare(bound.index, annotation.span)
            let present(operation) = parameter.operation else { throw unsupported(parameter.span) }
            let span = parsed.tokens[operation as usize].span
            if read bytes[span.begin as usize..span.end as usize] != b"read" { throw unsupported(span) }
            parameters.push(GenericType.ReadInterface(bound))
            found = true
            continue
        }
        parameters.push(GenericType.Scalar(Scalar.Unit))
    }
    if !found { return none }
    let item = node(parsed, header.declaration)
    if header.unsafe_call || header.track_caller || header.c_symbol.is_present() ||
        header.error.is_present() || header.method_receiver.is_present() { throw unsupported(item.span) }
    var takes = with_capacity<bool>(header.parameters.len())
    for index in 0usize..header.parameters.len() {
        let parameter = node(parsed, header.parameters[index])
        if parameter.children.end - parameter.children.begin != 2u32 { throw unsupported(parameter.span) }
        if let GenericType.Scalar(_) = parameters[index] {
            if parameter.operation.is_present() { throw unsupported(parameter.span) }
            parameters[index] = GenericType.Scalar(try scalar_type(bytes, node(parsed, child(parsed, parameter, 1u32))))
        }
        takes.push(false)
    }
    let result = GenericType.Scalar(try scalar_type(bytes, node(parsed, header.result)))
    present(GenericSignature(true, false, List<List<u8>>(), List<List<u8>>(), List<GenericBounds>(), take parameters,
        take takes, result, none))
}

fn foreign_functions(read bytes: [u8], read parsed: Parsed, declaration: ActiveItem, has_parent: bool,
    mut headers: List<FunctionHeader>, mut parameters: List<Map<List<u8>, usize>>,
    mut names: Map<List<u8>, usize>, read constant_names: Map<List<u8>, usize>): Unit throws CheckError {
    let item = node(parsed, declaration.id)
    let first = node(parsed, child(parsed, item, declaration.offset))
    let visibility = try item_visibility(bytes, parsed, first, has_parent, item.span)
    var offset = declaration.offset + (first.kind.is(NodeKind.Visibility) as u32)
    let modifier = node(parsed, child(parsed, item, offset))
    let unsafe_block = modifier.kind.is(NodeKind.Modifier) &&
        read bytes[modifier.span.begin as usize..modifier.span.end as usize] == b"unsafe"
    if unsafe_block { offset += 1u32 }
    if item.children.end - item.children.begin != offset + 2u32 { throw unsupported(item.span) }
    let abi = node(parsed, child(parsed, item, offset))
    let members = node(parsed, child(parsed, item, offset + 1u32))
    if !abi.kind.is(NodeKind.Text) || read bytes[abi.span.begin as usize..abi.span.end as usize] != b"\"C\"" {
        throw unsupported(item.span)
    }
    if members.kind.is(NodeKind.Function) {
        let id = child(parsed, item, offset + 1u32)
        let (hint, tracking) = try function_attributes(bytes, parsed, item, declaration.offset)
        if tracking { throw tracking_requires_native(item.span) }
        let marker = node(parsed, child(parsed, members, 0u32))
        let unsafe_call = marker.kind.is(NodeKind.Modifier) &&
            read bytes[marker.span.begin as usize..marker.span.end as usize] == b"unsafe"
        let start = unsafe_call as u32
        let count = members.children.end - members.children.begin
        if count != start + 4u32 { throw unsupported(members.span) }
        let body = child(parsed, members, start + 3u32)
        if !node(parsed, body).kind.is(NodeKind.Block) { throw unsupported(members.span) }
        let (identifier, result, ids, locals) = try signature_syntax(bytes, parsed, members, start)
        let name_span = node(parsed, child(parsed, members, start)).span
        if !mettle_types.hosted_c_symbol(identifier.as_slice()) { throw unsupported(name_span) }
        for id in ids.as_slice() {
            let parameter = node(parsed, id)
            if parameter.operation.is_present() || parameter.children.end - parameter.children.begin != 2u32 {
                throw unsupported(parameter.span)
            }
        }
        if constant_names.contains_key(identifier) { throw CheckError(CheckPhase.Name, members.span, "duplicate value") }
        if names.insert(identifier.as_slice().to_vec(), headers.len()).is_present() {
            throw CheckError(CheckPhase.Name, name_span, "duplicate function")
        }
        headers.push(FunctionHeader(declaration.id, body, result, take ids, visibility, hint, unsafe_block || unsafe_call,
            false, present(CSymbol(take identifier, false)), none, none, none, none, none))
        parameters.push(take locals)
        return
    }
    if first.kind.is(NodeKind.Visibility) || !members.kind.is(NodeKind.Members) {
        throw unsupported(item.span)
    }
    for index in members.children.begin..members.children.end {
        let id = parsed.children[index as usize]
        let member = node(parsed, id)
        if !member.kind.is(NodeKind.Function) { throw unsupported(member.span) }
        for position in 0u32..member.children.end - member.children.begin {
            let attribute = node(parsed, child(parsed, member, position))
            if !attribute.kind.is(NodeKind.Attribute) { break }
            let identifier = node(parsed, child(parsed, attribute, 0u32)).span
            if read bytes[identifier.begin as usize..identifier.end as usize] == b"track_caller" {
                throw tracking_requires_native(attribute.span)
            }
        }
        let marker = node(parsed, child(parsed, member, 0u32))
        let visibility = try item_visibility(bytes, parsed, marker, has_parent, member.span)
        var start = marker.kind.is(NodeKind.Visibility) as u32
        let modifier = node(parsed, child(parsed, member, start))
        let unsafe_call = modifier.kind.is(NodeKind.Modifier) &&
            read bytes[modifier.span.begin as usize..modifier.span.end as usize] == b"unsafe"
        if unsafe_call { start += 1u32 }
        if member.children.end - member.children.begin != start + 3u32 { throw unsupported(member.span) }
        let formals = node(parsed, child(parsed, member, start + 1u32))
        let variadic = formals.children.end != formals.children.begin &&
            node(parsed, parsed.children[(formals.children.end - 1u32) as usize]).kind.is(NodeKind.TypeVariadic)
        let (identifier, result, ids, locals) = try signature_syntax(bytes, parsed, member, start, variadic: variadic)
        let name_span = node(parsed, child(parsed, member, start)).span
        if !mettle_types.hosted_c_symbol(identifier.as_slice()) { throw unsupported(name_span) }
        for id in ids.as_slice() {
            let parameter = node(parsed, id)
            if parameter.operation.is_present() || parameter_annotation(parsed, parameter) != 1u32 { throw unsupported(parameter.span) }
        }
        if constant_names.contains_key(identifier) { throw CheckError(CheckPhase.Name, member.span, "duplicate value") }
        if names.insert(identifier.as_slice().to_vec(), headers.len()).is_present() {
            throw CheckError(CheckPhase.Name, name_span, "duplicate function")
        }
        headers.push(FunctionHeader(id, id, result, take ids, visibility, InlineHint.Default, unsafe_block || unsafe_call,
            false, present(CSymbol(take identifier, variadic)), none, none, none, none, none))
        parameters.push(take locals)
    }
}

fn parameter_annotation(read parsed: Parsed, parameter: SyntaxNode): u32 {
    if parameter.children.end - parameter.children.begin >= 3u32 &&
        node(parsed, child(parsed, parameter, 1u32)).kind.is(NodeKind.Modifier) { 2u32 } else { 1u32 }
}

pub fn explicit_receiver(read bytes: [u8], read parsed: Parsed, parameters: SyntaxNode,
    implicit_modifier: bool): (NodeId, interfaces.Receiver)? throws CheckError {
    if parameters.children.begin == parameters.children.end { return none }
    let parameter = node(parsed, child(parsed, parameters, 0u32))
    if parameter.children.end - parameter.children.begin != 3u32 { return none }
    let marker = node(parsed, child(parsed, parameter, 0u32))
    if !marker.kind.is(NodeKind.Modifier) ||
        read bytes[marker.span.begin as usize..marker.span.end as usize] != b"receiver" { return none }
    if implicit_modifier { throw unsupported(parameter.span) }
    let present(operation) = parameter.operation else { throw unsupported(parameter.span) }
    let access = parsed.tokens[operation as usize].span
    let binding = node(parsed, child(parsed, parameter, 1u32)).span
    let spelling = read bytes[access.begin as usize..access.end as usize]
    if read bytes[binding.begin as usize..binding.end as usize] != b"self" { throw unsupported(parameter.span) }
    let mode = if spelling == b"read" { interfaces.Receiver.Read }
        else if spelling == b"mut" { interfaces.Receiver.Mut }
        else if spelling == b"take" { interfaces.Receiver.Take }
        else { throw unsupported(parameter.span) }
    present((child(parsed, parameter, 2u32), mode))
}

fn signature_syntax(read bytes: [u8], read parsed: Parsed, item: SyntaxNode,
    offset: u32, extra: u32 = 0u32, has_receiver: bool = false,
    explicit_receiver: bool = false, variadic: bool = false): (List<u8>, NodeId, List<NodeId>, Map<List<u8>, usize>) throws CheckError {
    let identifier = node(parsed, child(parsed, item, offset))
    let parameters = node(parsed, child(parsed, item, offset + 1u32 + extra))
    if !identifier.kind.is(NodeKind.Name) || !parameters.kind.is(NodeKind.Parameters) {
        throw unsupported(item.span)
    }
    var ids = List<NodeId>()
    var locals = Map<List<u8>, usize>()
    if has_receiver { let _ = locals.insert(b"self".to_vec(), 0usize) }
    let start = parameters.children.begin + if explicit_receiver { 1u32 } else { 0u32 }
    let end = parameters.children.end - (variadic as u32)
    for index in start..end {
        let id = parsed.children[index as usize]
        let parameter = node(parsed, id)
        let count = parameter.children.end - parameter.children.begin
        let annotation = parameter_annotation(parsed, parameter)
        if !parameter.kind.is(NodeKind.Parameter) || (count != annotation + 1u32 &&
            (count != annotation + 2u32 || !node(parsed, child(parsed, parameter, annotation + 1u32)).kind.is(NodeKind.DefaultValue))) {
            throw unsupported(parameter.span)
        }
        if annotation == 2u32 && parameter.operation.is_present() {
            throw CheckError(CheckPhase.Type, parameter.span, "format parameters select their own read access")
        }
        let binding = node(parsed, child(parsed, parameter, 0))
        if !binding.kind.is(NodeKind.Name) { throw unsupported(binding.span) }
        let spelling = try name(bytes, parsed, binding)
        if locals.insert(take spelling, ids.len() + (has_receiver as usize)).is_present() {
            throw CheckError(CheckPhase.Name, binding.span, "duplicate parameter")
        }
        ids.push(id)
    }
    (try name(bytes, parsed, identifier), child(parsed, item, offset + 2u32 + extra), take ids, take locals)
}

fn integer_type(read spelling: [u8]): Scalar? {
    if read spelling == b"i32" { present(Scalar.I32) }
    else if read spelling == b"i8" { present(Scalar.I8) }
    else if read spelling == b"i16" { present(Scalar.I16) }
    else if read spelling == b"i64" { present(Scalar.I64) }
    else if read spelling == b"i128" { present(Scalar.I128) }
    else if read spelling == b"isize" { present(Scalar.Isize) }
    else if read spelling == b"u8" { present(Scalar.U8) }
    else if read spelling == b"u16" { present(Scalar.U16) }
    else if read spelling == b"u32" { present(Scalar.U32) }
    else if read spelling == b"u64" { present(Scalar.U64) }
    else if read spelling == b"u128" { present(Scalar.U128) }
    else if read spelling == b"usize" { present(Scalar.Usize) }
    else { none }
}

fn integer_magnitude(read bytes: [u8], span: Span): (usize, u128) throws CheckError {
    var position = 0usize
    var radix = 10u128
    if bytes.len() >= 2usize && bytes[0] == b'0' {
        radix = match bytes[1] {
            b'x' => 16u128, b'o' => 8u128, b'b' => 2u128, _ => 10u128
        }
        if radix != 10u128 { position = 2usize }
    }
    var magnitude = 0u128
    var needs_digit = true
    var has_digit = false
    let maximum = 340282366920938463463374607431768211455u128
    let limit = maximum / radix
    let last_digit = maximum % radix
    while position < bytes.len() {
        let byte = bytes[position]
        if byte == b'_' {
            if radix == 10u128 && needs_digit {
                throw CheckError(CheckPhase.Lex, span, "numeric separators must occur between digits")
            }
            needs_digit = true
            position += 1usize
            continue
        }
        let digit = if byte >= b'0' && byte <= b'9' { (byte - b'0') as u128 }
            else if radix == 16u128 && byte >= b'a' && byte <= b'f' { (byte - b'a') as u128 + 10u128 }
            else if radix == 16u128 && byte >= b'A' && byte <= b'F' { (byte - b'A') as u128 + 10u128 }
            else { break }
        if digit >= radix { throw CheckError(CheckPhase.Lex, span, "malformed integer literal") }
        if magnitude > limit || (magnitude == limit && digit > last_digit) {
            throw CheckError(CheckPhase.Type, span, "integer literal exceeds 128 bits")
        }
        magnitude = magnitude * radix + digit
        needs_digit = false
        has_digit = true
        position += 1usize
    }
    if radix == 10u128 && needs_digit {
        throw CheckError(CheckPhase.Lex, span, "numeric separators must occur between digits")
    }
    if !has_digit { throw CheckError(CheckPhase.Lex, span, "integer literal requires digits") }
    (position, magnitude)
}

fn integer(read bytes: [u8], span: Span): (Scalar?, u128) throws CheckError {
    let (position, magnitude) = try integer_magnitude(bytes, span)
    if position == bytes.len() { return (none, magnitude) }
    let suffix = read bytes[position..bytes.len()]
    if let present(scalar) = integer_type(suffix) { return (present(scalar), magnitude) }
    if suffix == b"i128" || suffix == b"u128" {
        throw unsupported(span)
    }
    throw CheckError(CheckPhase.Lex, span, "malformed integer literal")
}

fn inside_module(read sources: List<SourceModule>, from: usize, boundary: usize): bool {
    var scope = from
    while scope != boundary {
        let present(parent) = sources[scope].parent else { return false }
        scope = parent
    }
    true
}

fn declared_module(read sources: List<SourceModule>, scope: usize, read spelling: List<u8>): ModuleLink? {
    let present(link) = sources[scope].modules.get(spelling) else { return none }
    present(*link)
}

fn visible_at(read sources: List<SourceModule>, scope: usize, from: usize, visibility: ModuleVisibility): bool {
    match visibility {
        ModuleVisibility.Private => inside_module(sources, from, scope),
        ModuleVisibility.Parent => {
            let parent = sources[scope].parent
            inside_module(sources, from, parent.or_panic())
        },
        ModuleVisibility.Internal => sources[from].package_index == sources[scope].package_index,
        ModuleVisibility.Public => true
    }
}

fn module_step(read sources: List<SourceModule>, scope: usize, from: usize,
    link: ModuleLink?, span: Span): usize throws CheckError {
    let present(link) = link else { throw CheckError(CheckPhase.Name, span, "unresolved module") }
    if !visible_at(sources, scope, from, link.visibility) {
        throw CheckError(CheckPhase.Name, span, "module is private")
    }
    link.index
}

fn parent_scope(read sources: List<SourceModule>, scope: usize, span: Span): usize throws CheckError {
    let present(parent) = sources[scope].parent else {
        throw CheckError(CheckPhase.Name, span, "'super' escapes the package root")
    }
    parent
}

fn imported_module(read declarations: List<Declarations>, scope: usize, read spelling: List<u8>): ModuleLink? {
    let present(imported) = declarations[scope].imports.get(spelling) else { return none }
    let present(index) = imported.namespace else { return none }
    present(ModuleLink(index, if imported.namespace_exported { ModuleVisibility.Public } else { ModuleVisibility.Private }))
}

fn root_module(read sources: List<SourceModule>, from: usize, read spelling: List<u8>): ModuleLink? {
    var root = from
    while let present(parent) = sources[root].parent { root = parent }
    declared_module(sources, root, spelling)
}

pub fn shadows_library(read sources: List<SourceModule>, from: usize, read spelling: List<u8>): bool {
    sources[from].modules.contains_key(spelling) || root_module(sources, from, spelling).is_present()
}

fn mounted_module(read sources: List<SourceModule>, from: usize, read mounts: Map<List<u8>, usize>,
    read libraries: Map<List<u8>, usize>, read spelling: List<u8>): usize? {
    if let present(index) = mounts.get(spelling) { return present(*index) }
    if sources[from].modules.contains_key(spelling) { return none }
    if library_root(spelling.as_slice()).is_present() {
        if let present(link) = root_module(sources, from, spelling) { return present(link.index) }
    }
    if let present(index) = libraries.get(spelling) { return present(*index) }
    none
}

fn implicit_module(read sources: List<SourceModule>, read declarations: List<Declarations>, from: usize,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, read spelling: List<u8>): usize? {
    if imported_module(declarations, from, spelling).is_present() { return none }
    mounted_module(sources, from, mounts, libraries, spelling)
}

fn module_target<region r>(read context: Context<region r>, read body: Body, base: SyntaxNode, span: Span): usize throws CheckError {
    let parsed = read context.source.syntax
    var components = List<SyntaxNode>()
    var head = base
    while head.kind.is(NodeKind.Field) {
        components.push(node(parsed, child(parsed, head, 1)))
        head = node(parsed, child(parsed, head, 0))
    }
    if !head.kind.is(NodeKind.Name) ||
        context.resolve(body, try name(context.source.bytes.as_slice(), parsed, head)).is_present() {
        throw unsupported(span)
    }
    components.push(head)
    components.reverse()
    try module_path_target(context, components.as_slice(), span)
}

fn module_path_target<region r>(read context: Context<region r>, read components: [SyntaxNode],
    span: Span): usize throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let head = components[0usize]
    let spelling = try name(bytes, parsed, head)
    let from = context.owner.module_index
    var scope = from
    var first = 0usize
    let raw = read bytes[head.span.begin as usize..head.span.end as usize]
    var relative = raw == b"self" || raw == b"super"
    if let present(mount) = implicit_module(context.sources, context.declarations, from, context.mounts, context.libraries, spelling) {
        scope = mount
        first = 1usize
        relative = false
    } else if raw == b"self" {
        first = 1usize
    }
    for index in first..components.len() {
        let component = components[index]
        if relative && read bytes[component.span.begin as usize..component.span.end as usize] == b"super" {
            scope = try parent_scope(context.sources, scope, span)
            continue
        }
        relative = false
        let name = try name(bytes, parsed, component)
        let link = if let present(link) = declared_module(context.sources, scope, name) {
            present(link)
        } else {
            imported_module(context.declarations, scope, name)
        }
        scope = try module_step(context.sources, scope, from, link, span)
    }
    scope
}

fn function_target<region r>(read context: Context<region r>, scope: usize,
    read spelling: List<u8>, span: Span): FunctionDeclaration throws CheckError {
    let declarations = read context.declarations[scope]
    let from = context.owner.module_index
    if let present(index) = declarations.names.get(spelling) {
        if !visible_at(context.sources, scope, from, declarations.function_headers[*index].visibility) {
            throw CheckError(CheckPhase.Name, span, "function is private")
        }
        return FunctionDeclaration(scope, *index)
    }
    if let present(imported) = declarations.imports.get(spelling) {
        if let present(target) = imported.function {
            if !imported.function_exported && !inside_module(context.sources, from, scope) {
                throw CheckError(CheckPhase.Name, span, "import is private")
            }
            return target
        }
    }
    throw CheckError(CheckPhase.Name, span, "unresolved function")
}

fn constant_target<region r>(read context: Context<region r>, scope: usize,
    read spelling: List<u8>, span: Span): usize? throws CheckError {
    let declarations = read context.declarations[scope]
    let from = context.owner.module_index
    if let present(index) = declarations.constant_names.get(spelling) {
        if !visible_at(context.sources, scope, from, context.constants[*index].visibility) {
            throw CheckError(CheckPhase.Name, span, "constant is private")
        }
        return present(*index)
    }
    if let present(imported) = declarations.imports.get(spelling), let present(index) = imported.constant {
        if !imported.constant_exported && !inside_module(context.sources, from, scope) {
            throw CheckError(CheckPhase.Name, span, "import is private")
        }
        return present(index)
    }
    none
}

fn operator_span(read parsed: Parsed, item: SyntaxNode): Span throws CheckError {
    let present(operation) = item.operation else { throw unsupported(item.span) }
    parsed.tokens[operation as usize].span
}

fn unshadowed_core<region r>(read context: Context<region r>, read body: Body, read spelling: List<u8>,
    definition_scope: usize? = none): bool {
    let scope = if let present(scope) = definition_scope { scope } else { context.owner.module_index }
    (definition_scope.is_present() || context.resolve(body, spelling).is_none()) &&
        unshadowed_core_module(context, scope, spelling)
}

fn unshadowed_core_module<region r>(read context: Context<region r>, scope: usize, read spelling: List<u8>): bool {
    spelling.as_slice() == b"core" && !context.package_mounts[context.sources[scope].package_index].contains_key(spelling) &&
        !shadows_library(context.sources, scope, spelling) &&
        imported_module(context.declarations, scope, spelling).is_none()
}

fn intrinsic_root<region r>(read context: Context<region r>, callee: SyntaxNode, read expected: [u8],
    read family: [u8]): List<u8>? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    if !callee.kind.is(NodeKind.Field) { return none }
    let base = node(parsed, child(parsed, callee, 0u32))
    if !base.kind.is(NodeKind.Field) { return none }
    let root = node(parsed, child(parsed, base, 0u32))
    if !root.kind.is(NodeKind.Name) { return none }
    let operation = try name(bytes, parsed, node(parsed, child(parsed, callee, 1u32)))
    if operation.as_slice() != expected { return none }
    let namespace = try name(bytes, parsed, node(parsed, child(parsed, base, 1u32)))
    if namespace.as_slice() != family { return none }
    present(try name(bytes, parsed, root))
}

fn intrinsic_path<region r>(read context: Context<region r>, read body: Body, callee: SyntaxNode,
    read expected: [u8], definition_scope: usize? = none, read family: [u8] = b"intrinsics"): bool throws CheckError {
    let present(root) = take try intrinsic_root(context, callee, expected, family) else { return false }
    unshadowed_core(context, body, root, definition_scope)
}

fn atomic_path<region r>(read context: Context<region r>, owner: SyntaxNode, read member: [u8]): List<u8>? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    var path = owner
    for index in 0u32..3u32 {
        if !path.kind.is(NodeKind.Field) { return none }
        let part = node(parsed, child(parsed, path, 1u32))
        let present(spelling) = take parsed.tokens[part.tokens.begin as usize].identifier(bytes) else { return none }
        if !(if index == 0u32 { spelling.as_slice() == member }
            else if index == 1u32 { spelling.as_slice() == b"atomic" }
            else { spelling.as_slice() == b"sync" }) { return none }
        path = node(parsed, child(parsed, path, 0u32))
    }
    if !path.kind.is(NodeKind.Name) { return none }
    let root = try name(bytes, parsed, path)
    if !unshadowed_core_module(context, context.owner.module_index, root) || !context.libraries.contains_key(root) { return none }
    present(take root)
}

fn atomic_null_initializer<region r>(read context: Context<region r>, id: NodeId, expected: Scalar): Unit throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let item = node(parsed, ungroup(parsed, id))
    let invalid = CheckError(CheckPhase.Feature, item.span, "native atomic static initialization requires AtomicPtr.new with typed null_mut")
    if !item.kind.is(NodeKind.Call) { throw invalid }
    let callee = node(parsed, child(parsed, item, 0u32))
    let arguments = node(parsed, child(parsed, item, 1u32))
    if !callee.kind.is(NodeKind.Field) || arguments.children.end - arguments.children.begin != 1u32 ||
        (try name(bytes, parsed, node(parsed, child(parsed, callee, 1u32)))).as_slice() != b"new" { throw invalid }
    let owner = node(parsed, child(parsed, callee, 0u32))
    if !owner.kind.is(NodeKind.GenericApply) ||
        (try atomic_path(context, node(parsed, child(parsed, owner, 0u32)), b"AtomicPtr")).is_none() { throw invalid }
    let pointee = try atomic_scalar(bytes, parsed, node(parsed, child(parsed, owner, 1u32)))
    let arg = node(parsed, ungroup(parsed, child(parsed, arguments, 0u32)))
    if !arg.kind.is(NodeKind.Call) { throw invalid }
    let null = node(parsed, child(parsed, arg, 0u32))
    let args = node(parsed, child(parsed, arg, 1u32))
    if !null.kind.is(NodeKind.GenericApply) || args.children.end != args.children.begin { throw invalid }
    let path = node(parsed, child(parsed, null, 0u32))
    let present(root) = take try intrinsic_root(context, path, b"null_mut", b"ptr") else { throw invalid }
    if !unshadowed_core_module(context, context.owner.module_index, root) { throw invalid }
    let actual = try atomic_scalar(bytes, parsed, node(parsed, child(parsed, null, 1u32)))
    if !actual.is(pointee) || !actual.is(expected) {
        throw CheckError(CheckPhase.Type, arg.span, "atomic pointer initializer does not match the declared pointee")
    }
}

fn empty_cell_initializer<region r>(read context: Context<region r>, id: NodeId): Unit throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let item = node(parsed, ungroup(parsed, id))
    let invalid = CheckError(CheckPhase.Feature, item.span, "native optional cell initialization requires UnsafeCell.new(none)")
    let core_name = b"core".to_vec()
    if !unshadowed_core_module(context, context.owner.module_index, core_name) || !context.libraries.contains_key(core_name) ||
        !item.kind.is(NodeKind.Call) { throw invalid }
    let callee = node(parsed, child(parsed, item, 0u32))
    let arguments = node(parsed, child(parsed, item, 1u32))
    if !callee.kind.is(NodeKind.Field) || read bytes[callee.span.begin as usize..callee.span.end as usize] != b"core.cell.UnsafeCell.new" ||
        arguments.children.end - arguments.children.begin != 1u32 { throw invalid }
    if !node(parsed, ungroup(parsed, child(parsed, arguments, 0u32))).kind.is(NodeKind.None) { throw invalid }
}

fn type_query<region r>(read context: Context<region r>, callee: SyntaxNode): (List<u8>, bool)? throws CheckError {
    let identity = try intrinsic_root(context, callee, b"type_id", b"intrinsics")
    if identity.is_present() { return present(((take identity).or_panic(), true)) }
    let present(root) = take try intrinsic_root(context, callee, b"type_name", b"intrinsics") else { return none }
    present((take root, false))
}

fn macro_reference_scope(read source: SourceFile, offset: u32): usize? {
    let references = read source.macro_references
    let position = references.partition_point(fn(read entry: (u32, usize)): bool { entry.0 < offset })
    if position < references.len() && references[position].0 == offset { present(references[position].1) } else { none }
}

fn caller_location<region r>(read context: Context<region r>, callee: SyntaxNode,
    arguments: SyntaxNode, scope: usize): ProductId throws CheckError {
    let parsed = read context.source.syntax
    let invalid = CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
    let type_argument = CheckError(CheckPhase.Type, callee.span, "primitive operation requires one type argument")
    let generics = node(parsed, child(parsed, callee, 1u32))
    if generics.children.end - generics.children.begin != 1u32 { throw type_argument }
    let argument = node(parsed, child(parsed, generics, 0u32))
    if !argument.kind.is(NodeKind.TypeArgument) || argument.operation.is_present() ||
        argument.children.end - argument.children.begin != 1u32 {
        throw type_argument
    }
    if arguments.children.begin != arguments.children.end { throw invalid }
    let annotation = node(parsed, child(parsed, argument, 0u32))
    let target = try product_pointee(context.sources, context.declarations, context.mounts, context.libraries,
        scope, none, annotation)
    let Pointee.Product(id) = target else { throw invalid }
    let state = read context.layouts[id.module_index][id.index]
    if !state.value_eligible || state.fields.len() != 3usize { throw invalid }
    let FieldType.StaticBytes = state.fields[0usize].field_type else { throw invalid }
    let FieldType.Scalar(Scalar.U64) = state.fields[1usize].field_type else { throw invalid }
    let FieldType.Scalar(Scalar.U64) = state.fields[2usize].field_type else { throw invalid }
    id
}

copy type LayoutValue {
    key: (usize, usize, usize)
    layout: ObjectLayout
    copyable: bool
}

type GenericLayouts {
    indices: Map<(usize, usize, List<(usize, usize, usize)>), usize>
    values: List<LayoutValue?>
}

fn require_product_argument_bounds<region r>(read context: Context<region r>, scope: usize,
    bounds: SyntaxNode, argument: LayoutValue, span: Span): Unit throws CheckError {
    let product = if argument.key.0 == 1usize { present(ProductId(argument.key.1, argument.key.2)) } else { none }
    try require_nominal_argument_bounds(context.sources, context.declarations, context.package_mounts, context.libraries,
        scope, bounds, product, span)
}

fn require_nominal_argument_bounds(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    scope: usize, bounds: SyntaxNode, argument: ProductId?, span: Span): Unit throws CheckError {
    let definition = source_file(sources, scope)
    let parsed = read definition.syntax
    let module_mounts = read mounts[sources[scope].package_index]
    for position in bounds.children.begin..bounds.children.end {
        let bound = node(parsed, parsed.children[position as usize])
        if read definition.bytes[bound.span.begin as usize..bound.span.end as usize] == b"unsized" { continue }
        let present(product) = argument else { throw unsupported(bound.span) }
        let contract = try nominal_bound(sources, declarations, module_mounts, libraries, scope, bound)
        let _ = try declarations[contract.module_index].interfaces.read_instance(contract.index, product, span)
    }
}

fn nominal_bound(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, scope: usize,
    bound: SyntaxNode): interfaces.InterfaceId throws CheckError {
    if !bound.kind.is(NodeKind.TypeName) { throw unsupported(bound.span) }
    let present(NominalType.Interface(contract)) = try annotation_nominal(sources, declarations,
        mounts, libraries, scope, bound) else { throw CheckError(CheckPhase.Name, bound.span, "unresolved interface") }
    try declarations[contract.module_index].interfaces.require_bare(contract.index, bound.span)
    contract
}

fn resolve_generic_obligations(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, scope: usize,
    read bounds: List<GenericBounds>, subject: usize,
    read regions: List<List<u8>>, read names: List<List<u8>>): GenericObligations throws CheckError {
    let source = source_file(sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let unresolved = match read bounds[subject].nominal {
        GenericObligations.Unresolved(ids) => ids.as_slice(),
        GenericObligations.Resolved(_) => panic("generic obligation already resolved")
    }
    var result = with_capacity<InterfaceRequirement>(unresolved.len())
    var stated = Set<(usize, usize, List<usize>)>()
    for id in unresolved {
        let bound = node(parsed, id)
        let applied = bound.kind.is(NodeKind.TypeApply)
        let head = if applied { node(parsed, child(parsed, bound, 0u32)) } else { bound }
        if !head.kind.is(NodeKind.TypeName) { throw unsupported(head.span) }
        let present(NominalType.Interface(contract)) = try annotation_nominal(sources, declarations,
            mounts, libraries, scope, head) else { throw CheckError(CheckPhase.Name, head.span, "unresolved interface") }
        let table = read declarations[contract.module_index].interfaces
        var positional = List<usize>()
        var equalities = Map<usize, Pointee>()
        var read_equalities = Map<usize, RegionalEquality>()
        if applied {
            let arguments = node(parsed, child(parsed, bound, 1u32))
            for position in arguments.children.begin..arguments.children.end {
                let argument = node(parsed, parsed.children[position as usize])
                if argument.kind.is(NodeKind.TypeArgument) && argument.operation.is_none() &&
                    argument.children.end - argument.children.begin == 1u32 {
                    let value = try generic_type_argument(parsed, parsed.children[position as usize])
                    let present(slot) = try generic_parameter(bytes, parsed, value, names) else { throw unsupported(value.span) }
                    positional.push(slot)
                    continue
                }
                let (index, value) = try table.associated_equality(contract.index, bytes, parsed, argument)
                let duplicate = if let present((pointee, origin)) = try sourced_borrow(bytes, parsed, value, b"read") {
                    if !pointee.kind.is(NodeKind.TypeName) { throw unsupported(pointee.span) }
                    let identity = if let present(NominalType.Text) = try annotation_nominal(sources, declarations,
                        mounts, libraries, scope, pointee) {
                        TypeIdentity.Text
                    } else {
                        TypeIdentity.Named(try product_pointee(sources, declarations, mounts, libraries, scope, none, pointee))
                    }
                    let slot = try generic_region(bytes, parsed, origin, regions)
                    equalities.contains_key(index) || read_equalities.insert(index, RegionalEquality(identity, slot)).is_present()
                } else {
                    let scalar = try scalar_type(bytes, value)
                    read_equalities.contains_key(index) || equalities.insert(index, Pointee.Scalar(scalar)).is_present()
                }
                if duplicate {
                    throw CheckError(CheckPhase.Type, argument.span, "duplicate associated type equality")
                }
            }
        }
        try table.complete_bound_arguments(contract.index, subject, mut positional, bound.span)
        for position in 0usize..positional.len() {
            if bounds[positional[position]].unsized && !table.accepts_unsized_argument(contract.index, position) {
                throw CheckError(CheckPhase.Type, bound.span, "interface type argument must be sized")
            }
        }
        if !positional.is_empty() && (!equalities.is_empty() || !read_equalities.is_empty()) { throw unsupported(bound.span) }
        let _ = stated.insert((contract.module_index, contract.index, positional.as_slice().to_vec()))
        result.push(InterfaceRequirement(contract, take positional, take equalities, take read_equalities))
    }
    var pending = 0usize
    while pending < result.len() {
        let current = result[pending].contract
        let table = read declarations[current.module_index].interfaces
        for parent in table.parents(current.index) {
            let contract = parent.contract
            var arguments = with_capacity<usize>(parent.arguments.len())
            for slot in parent.arguments.as_slice() {
                arguments.push(if slot == table.self_slot(current.index) { subject } else { result[pending].positional[slot] })
            }
            if !stated.insert((contract.module_index, contract.index, arguments.as_slice().to_vec())) { continue }
            result.push(InterfaceRequirement(contract, take arguments, Map<usize, Pointee>(), Map<usize, RegionalEquality>()))
        }
        pending += 1usize
    }
    GenericObligations.Resolved(take result)
}

fn dependent_product_type(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, owner: usize,
    read generic: GenericSignature, annotation: SyntaxNode, result: bool): GenericType throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let base = node(parsed, child(parsed, annotation, 0u32))
    let arguments = node(parsed, child(parsed, annotation, 1u32))
    if arguments.children.end - arguments.children.begin != 1u32 { throw unsupported(annotation.span) }
    let argument = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
    let present(slot) = try generic_parameter(source.bytes.as_slice(), parsed, argument, generic.names) else {
        throw unsupported(argument.span)
    }
    let present(NominalType.Product(origin)) = try annotation_nominal(sources, declarations,
        mounts[sources[owner].package_index], libraries, owner, base) else { throw unsupported(base.span) }
    let template = read declarations[origin.module_index].products[origin.index]
    if template.parameters.len() != 1usize || template.c_layout || !template.regions.is_empty() ||
        (!template.copyable && result && template.destructor.is_none()) { throw unsupported(annotation.span) }
    if generic.bounds[slot].unsized && (!template.copyable || !template.parameters[0usize].unsized) {
        let message = if template.copyable { "generic type argument must be sized" }
            else if result { "dependent owned result requires a sized type argument" }
            else { "dependent owned parameter requires a sized type argument" }
        throw CheckError(CheckPhase.Type, argument.span, message)
    }
    if let present(bounds) = template.parameters[0usize].bound {
        let definition = source_file(sources, origin.module_index)
        let product_mounts = read mounts[sources[origin.module_index].package_index]
        for index in bounds.children.begin..bounds.children.end {
            let bound = node(definition.syntax, definition.syntax.children[index as usize])
            if read definition.bytes[bound.span.begin as usize..bound.span.end as usize] == b"unsized" { continue }
            let contract = try nominal_bound(sources, declarations, product_mounts, libraries, origin.module_index, bound)
            let regions = List<usize>()
            try require_abstract_interface(generic.bounds[slot],
                InterfaceRequirement(contract, List<usize>(), Map<usize, Pointee>(), Map<usize, RegionalEquality>()),
                regions.as_slice(), argument.span)
        }
    }
    if template.copyable { GenericType.CopyProductParameter(origin, slot) }
    else { GenericType.DependentProduct(origin, slot) }
}

fn dependent_product_instance(read declarations: List<Declarations>, origin: ProductId, argument: GenericArgument): ProductId? {
    let present(product) = declarations[origin.module_index].unary_product_instances.get((origin.index, argument.key())) else {
        return none
    }
    present(*product)
}

fn dependent_copy_product<region r>(read context: Context<region r>, origin: ProductId,
    argument: GenericArgument, span: Span): ProductId throws CheckError {
    let present(product) = dependent_product_instance(context.declarations, origin, argument) else {
        throw CheckError(CheckPhase.Feature, span, "dependent Copy product requires an existing concrete product application")
    }
    if !context.layouts[product.module_index][product.index].value_eligible { throw unsupported(span) }
    product
}

fn generic_obligations(read bounds: GenericBounds): read [InterfaceRequirement] from bounds {
    match read bounds.nominal {
        GenericObligations.Resolved(obligations) => obligations.as_slice(),
        GenericObligations.Unresolved(_) => panic("unresolved generic interface obligation")
    }
}

fn typed_bound_method(read declarations: List<Declarations>, read bounds: GenericBounds,
    read name: List<u8>, span: Span): (interfaces.InterfaceId, NodeId)? throws CheckError {
    var method: (interfaces.InterfaceId, NodeId)? = none
    for requirement in generic_obligations(bounds) {
        if !requirement.positional.is_empty() || !requirement.equalities.is_empty() ||
            !requirement.read_equalities.is_empty() { continue }
        let bound = requirement.contract
        let table = read declarations[bound.module_index].interfaces
        if table.is_unsafe(bound.index) { continue }
        if let present(methods) = table.typed_methods(bound.index), let present(id) = methods.get(name) {
            if method.is_present() {
                throw CheckError(CheckPhase.Type, span, "receiver method is ambiguous across interfaces")
            }
            method = present((bound, *id))
        }
    }
    method
}

fn check_generic_mut_method<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, index: usize, method: SyntaxNode,
    arguments: SyntaxNode, capturing: Span?): GenericType throws CheckError {
    let parsed = read context.source.syntax
    let spelling = try name(context.source.bytes.as_slice(), parsed, method)
    let present((contract, declaration)) = try typed_bound_method(context.declarations, signature.bounds[index], spelling, method.span) else {
        throw CheckError(CheckPhase.Type, method.span, "method is not declared by this type parameter's bounds")
    }
    let source = source_file(context.sources, contract.module_index)
    let shape = try interfaces.method_shape(source.bytes.as_slice(), source.syntax, node(source.syntax, declaration))
    if let interfaces.Receiver.Mut = shape.receiver_mode {} else { throw unsupported(method.span) }
    try require_call_safety(shape.unsafe_call, moved.unsafe_context, method.span)
    let (inputs, output, error, result_source) = try typed_interface_signature(context.sources, context.declarations,
        context.layouts, context.package_mounts, context.libraries, contract.module_index, none, shape)
    if result_source.is_present() { throw unsupported(method.span) }
    if arguments.children.end - arguments.children.begin != inputs.len() as u32 {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    var completes = true
    for position in 0usize..inputs.len() {
        let argument = child(parsed, arguments, position as u32)
        let span = node(parsed, argument).span
        let (required, scalar) = match inputs[position] {
            DataType.Scalar(scalar) => (GenericType.Scalar(scalar), present(scalar)),
            DataType.BorrowedBytes => (GenericType.Bytes, none),
            _ => { throw unsupported(span) }
        }
        let actual = try check_generic_value(context, signature, parameters, mut moved, argument, false, false, scalar)
        try require_generic_type(actual, required, span)
        if let GenericType.Scalar(Scalar.Never) = actual {
            if position + 1usize != inputs.len() { throw unsupported(span) }
            completes = false
        }
    }
    if let present(span) = capturing {
        let present(problem) = error else {
            throw CheckError(CheckPhase.Effects, span, "try/capture requires a typed throwing expression")
        }
        let present(ok) = output.effect_payload() else { throw unsupported(method.span) }
        let present(err) = problem.effect_payload() else { throw unsupported(method.span) }
        if completes { return GenericType.CapturedOutcome(GenericPayload.Concrete(ok), GenericPayload.Concrete(err)) }
    } else {
        if error.is_present() { throw CheckError(CheckPhase.Effects, method.span, "throwing call requires try or capture") }
        if completes {
            if output.is_scalar(Scalar.Never) { return GenericType.Scalar(Scalar.Never) }
            let present(payload) = output.effect_payload() else { throw unsupported(method.span) }
            return try generic_payload(payload, method.span)
        }
    }
    GenericType.Scalar(Scalar.Never)
}

fn require_abstract_interface(read bounds: GenericBounds, read requirement: InterfaceRequirement,
    read region_arguments: [usize], span: Span): Unit throws CheckError {
    let contract = requirement.contract
    var matched = false
    for provided in generic_obligations(bounds) {
        if contract.module_index != provided.contract.module_index || contract.index != provided.contract.index { continue }
        if requirement.positional.as_slice() != provided.positional.as_slice() { continue }
        matched = true
        var entails = true
        for equality in requirement.equalities {
            if let present(ty) = provided.equalities.get(equality.key), interfaces.same_associated_type(*ty, equality.value) { continue }
            entails = false
            break
        }
        if !entails { continue }
        for equality in requirement.read_equalities {
            let required: RegionalEquality = equality.value
            if let present(value) = provided.read_equalities.get(equality.key) {
                let actual: RegionalEquality = *value
                if region_arguments[required.region_slot] == actual.region_slot {
                    let (kind, owner, index) = required.pointee.key()
                    let (actual_kind, actual_owner, actual_index) = actual.pointee.key()
                    if kind == actual_kind && owner == actual_owner && index == actual_index { continue }
                }
            }
            entails = false
            break
        }
        if entails { return }
    }
    if matched {
        throw CheckError(CheckPhase.Type, span, "generic type argument does not satisfy the required associated type equality")
    }
    throw CheckError(CheckPhase.Type, span, "generic type argument does not satisfy the required interface")
}

fn generic_layout_value<region r>(read context: Context<region r>, mut instances: GenericLayouts, scope: usize,
    read bindings: Map<List<u8>, LayoutValue>, annotation: SyntaxNode, depth: usize): LayoutValue throws CheckError {
    let source = source_file(context.sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let mounts = read context.package_mounts[context.sources[scope].package_index]
    if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32 {
        let spelling = try name(bytes, parsed, node(parsed, child(parsed, annotation, 0u32)))
        if let present(binding) = bindings.get(spelling) { return *binding }
    }
    if annotation.kind.is(NodeKind.TypeApply) {
        let base = node(parsed, child(parsed, annotation, 0u32))
        let present(NominalType.Product(origin)) = try annotation_nominal(context.sources, context.declarations, mounts,
            context.libraries, scope, base) else { throw unsupported(base.span) }
        let actuals = node(parsed, child(parsed, annotation, 1u32))
        let header = read context.declarations[origin.module_index].products[origin.index]
        if header.parameters.is_empty() || !header.regions.is_empty() { throw unsupported(annotation.span) }
        if depth == 128usize {
            throw CheckError(CheckPhase.Limit, annotation.span, "generic type expansion limit exceeded")
        }
        let count = (actuals.children.end - actuals.children.begin) as usize
        if count > header.parameters.len() {
            throw CheckError(CheckPhase.Type, actuals.span, "excess generic type arguments")
        }
        let defined = source_file(context.sources, origin.module_index)
        var substitutions = Map<List<u8>, LayoutValue>()
        var keys = with_capacity<(usize, usize, usize)>(header.parameters.len())
        for index in 0usize..header.parameters.len() {
            let parameter = read header.parameters[index]
            let (argument, span) = if index < count {
                let ty = try generic_type_argument(parsed, child(parsed, actuals, index as u32))
                (try generic_layout_value(context, mut instances, scope, bindings, ty, depth + 1usize), ty.span)
            } else {
                let present(default_type) = parameter.default_type else {
                    throw CheckError(CheckPhase.Type, actuals.span, "missing generic type argument")
                }
                (try generic_layout_value(context, mut instances, origin.module_index, substitutions, default_type, depth + 1usize),
                    annotation.span)
            }
            if let present(bound) = parameter.bound {
                try require_product_argument_bounds(context, origin.module_index, bound, argument, span)
            }
            let argument_key = argument.key
            keys.push(take argument_key)
            let _ = substitutions.insert(parameter.name.as_slice().to_vec(), take argument)
        }
        let key = (origin.module_index, origin.index, take keys)
        if let present(existing) = instances.indices.get(key) {
            let present(layout) = instances.values[*existing] else {
                throw CheckError(CheckPhase.Type, annotation.span, "recursive by-value product has no finite layout")
            }
            return layout
        }
        let index = instances.values.len()
        let slot = index
        let _ = instances.indices.insert(take key, take slot)
        instances.values.push(none)
        let layout = {
            var layout = ProductLayout.new()
            let members = header.members
            for position in members.children.begin..members.children.end {
                let id = defined.syntax.children[position as usize]
                if let present(destructor) = header.destructor, destructor.index == id.index { continue }
                let member = node(defined.syntax, id)
                let (_, field, _) = try product_member(defined.bytes.as_slice(), defined.syntax, member)
                let (size, copyable) = if field.kind.is(NodeKind.TypePointer) {
                    let pointee = node(defined.syntax, child(defined.syntax, field, 0u32))
                    if pointee.kind.is(NodeKind.TypeApply) { throw unsupported(pointee.span) }
                    let _ = try generic_layout_value(context, mut instances, origin.module_index, substitutions, pointee, depth + 1usize)
                    (ObjectLayout(8u64, 8u64), true)
                } else {
                    let value = try generic_layout_value(context, mut instances, origin.module_index, substitutions, field, depth + 1usize)
                    (value.layout, value.copyable)
                }
                if header.copyable && !copyable {
                    throw unsupported(field.span)
                }
                let present(_) = layout.append(size) else {
                    throw CheckError(CheckPhase.Type, field.span, "product size exceeds target address space")
                }
            }
            layout.finish()
        }
        let value = LayoutValue((3usize, index, 0usize), layout, header.copyable)
        instances.values[index] = present(value)
        return value
    }
    let pointee = try product_pointee(context.sources, context.declarations, mounts, context.libraries, scope, none, annotation)
    let (key, field, copyable) = match pointee {
        Pointee.Scalar(scalar) => ((0usize, scalar as usize, 0usize), FieldType.Scalar(scalar), true),
        Pointee.Product(id) => ((1usize, id.module_index, id.index), FieldType.Product(id),
            context.declarations[id.module_index].products[id.index].copyable),
        Pointee.Enumeration(id) => ((2usize, id.module_index, id.index), FieldType.Enumeration(id),
            context.declarations[id.module_index].enumerations[id.index].copyable)
    }
    LayoutValue(key, try field_layout(context.layouts, context.declarations, field, annotation.span), copyable)
}

fn object_layout<region r>(read context: Context<region r>, read body: Body, callee: SyntaxNode,
    arguments: SyntaxNode): u64? throws CheckError {
    let source = read context.source
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let path = node(parsed, child(parsed, callee, 0u32))
    if !path.kind.is(NodeKind.Field) { return none }
    let base = node(parsed, child(parsed, path, 0u32))
    if !base.kind.is(NodeKind.Field) { return none }
    let root = node(parsed, child(parsed, base, 0u32))
    if !root.kind.is(NodeKind.Name) { return none }
    let spelling = try name(bytes, parsed, root)
    if !unshadowed_core(context, body, spelling) {
        return none
    }
    let namespace = try name(bytes, parsed, node(parsed, child(parsed, base, 1u32)))
    if namespace.as_slice() != b"mem" { return none }
    let operation = try name(bytes, parsed, node(parsed, child(parsed, path, 1u32)))
    let size = operation.as_slice() == b"size_of"
    if !size && operation.as_slice() != b"align_of" { return none }
    let generics = node(parsed, child(parsed, callee, 1u32))
    if generics.children.end - generics.children.begin != 1u32 || arguments.children.begin != arguments.children.end {
        throw CheckError(CheckPhase.Type, callee.span, "layout query requires exactly one type argument and no value arguments")
    }
    let argument = node(parsed, child(parsed, generics, 0u32))
    if !argument.kind.is(NodeKind.TypeArgument) || argument.children.end - argument.children.begin != 1u32 {
        throw unsupported(argument.span)
    }
    let annotation = node(parsed, child(parsed, argument, 0u32))
    let field_type = if annotation.kind.is(NodeKind.TypeApply) &&
        (try ref_cell_application(context.sources, context.declarations, context.mounts, context.libraries,
            context.owner.module_index, annotation)).is_none() {
        let callee = node(parsed, child(parsed, annotation, 0u32))
        let arguments = node(parsed, child(parsed, annotation, 1u32))
        if let present(NominalType.Product(id)) = try annotation_nominal(context.sources, context.declarations,
            context.mounts, context.libraries, context.owner.module_index, callee),
            !context.declarations[id.module_index].products[id.index].parameters.is_empty() {
            var instances = GenericLayouts(Map<(usize, usize, List<(usize, usize, usize)>), usize>(), List<LayoutValue?>())
            let bindings = Map<List<u8>, LayoutValue>()
            let value = try generic_layout_value(context, mut instances, context.owner.module_index, bindings, annotation, 0usize)
            return present(if size { value.layout.size } else { value.layout.alignment })
        }
        let Pointee.Product(id) = try product_pointee(context.sources, context.declarations, context.mounts, context.libraries,
            context.owner.module_index, none, callee) else { throw unsupported(annotation.span) }
        let count = context.declarations[id.module_index].products[id.index].regions.len()
        if count == 0usize { throw unsupported(annotation.span) }
        if arguments.children.end - arguments.children.begin != count as u32 {
            throw CheckError(CheckPhase.Type, arguments.span, "generic argument count does not match its region parameters")
        }
        for position in arguments.children.begin..arguments.children.end {
            let actual = node(parsed, parsed.children[position as usize])
            if !actual.kind.is(NodeKind.TypeRegionArgument) || actual.children.end - actual.children.begin != 1u32 {
                throw unsupported(actual.span)
            }
            let source = node(parsed, child(parsed, actual, 0u32)).span
            if read bytes[source.begin as usize..source.end as usize] != b"static" { throw unsupported(source) }
        }
        FieldType.Product(id)
    } else {
        try product_field_type(context.sources, context.declarations, context.mounts, context.libraries,
            context.owner.module_index, none, annotation)
    }
    let layout = try field_layout(context.layouts, context.declarations, field_type, annotation.span)
    present(if size { layout.size } else { layout.alignment })
}

fn field_layout(read layouts: List<List<ProductState>>, read declarations: List<Declarations>,
    field_type: FieldType, span: Span): ObjectLayout throws CheckError {
    match field_type {
        FieldType.Scalar(scalar) => scalar.hosted_layout(),
        FieldType.Array(array) => {
            let present(layout) = array.hosted_layout() else {
                throw CheckError(CheckPhase.Type, span, "array size exceeds target address space")
            }
            layout
        },
        FieldType.ThinPointer(_, pointee) => {
            if let Pointee.Product(target) = pointee, has_byte_tail(layouts[target.module_index][target.index]) {
                throw unsupported(span)
            }
            ObjectLayout(8u64, 8u64)
        },
        FieldType.Callable(_) => ObjectLayout(8u64, 8u64),
        FieldType.StaticBytes | FieldType.StaticText | FieldType.RegionSlice(_, _) | FieldType.MutableRegionBytes | FieldType.ByteSlicePointer(_) =>
            ObjectLayout(16u64, 8u64),
        FieldType.Enumeration(target) => {
            let item = read declarations[target.module_index].enumerations[target.index]
            if !item.has_payloads { item.representation.hosted_layout() }
            else {
                let layout = item.payload_layout
                let present(layout) = layout else { throw unsupported(span) }
                layout
            }
        },
        FieldType.Product(target) => {
            let present(layout) = layouts[target.module_index][target.index].layout else {
                throw CheckError(CheckPhase.Type, span, "unsized product has no static layout")
            }
            layout
        },
        FieldType.ByteTail => { throw CheckError(CheckPhase.Type, span, "unsized byte slice has no static layout") },
        FieldType.Optional(payload) => {
            let data = match payload {
                mettle_types.CopyPayload.Scalar(scalar) => scalar.hosted_layout(),
                mettle_types.CopyPayload.Enumeration(target) =>
                    declarations[target.module_index].enumerations[target.index].representation.hosted_layout(),
                mettle_types.CopyPayload.Product(target) => {
                    let present(layout) = layouts[target.module_index][target.index].layout else {
                        throw CheckError(CheckPhase.Type, span, "optional payload must be sized")
                    }
                    layout
                }
            }
            let present(tagged) = data.tagged_optional() else {
                throw CheckError(CheckPhase.Type, span, "Optional size exceeds target address space")
            }
            tagged
        },
        FieldType.Outcome(outcome) => {
            let ok = try effect_payload_layout(layouts, declarations, outcome.ok, span)
            let err = try effect_payload_layout(layouts, declarations, outcome.err, span)
            let present(tagged) = ok.tagged_outcome(err) else {
                throw CheckError(CheckPhase.Type, span, "Outcome size exceeds target address space")
            }
            tagged
        }
    }
}

fn effect_payload_layout(read layouts: List<List<ProductState>>, read declarations: List<Declarations>,
    payload: EffectPayload, span: Span): ObjectLayout throws CheckError {
    match payload {
        EffectPayload.Scalar(scalar) => scalar.hosted_layout(),
        EffectPayload.Product(target) => {
            let present(layout) = layouts[target.module_index][target.index].layout else {
                throw CheckError(CheckPhase.Type, span, "Outcome payload must be sized")
            }
            layout
        },
        EffectPayload.Enumeration(target) => {
            let item = read declarations[target.module_index].enumerations[target.index]
            if !item.has_payloads { item.representation.hosted_layout() }
            else {
                let present(layout) = item.payload_layout else { throw unsupported(span) }
                layout
            }
        },
        EffectPayload.OptionalScalar(scalar) => {
            let present(tagged) = scalar.hosted_layout().tagged_optional() else {
                throw CheckError(CheckPhase.Type, span, "Optional size exceeds target address space")
            }
            tagged
        },
        EffectPayload.OptionalProduct(target) => {
            let present(layout) = layouts[target.module_index][target.index].layout else {
                throw CheckError(CheckPhase.Type, span, "optional payload must be sized")
            }
            let present(tagged) = layout.tagged_optional() else {
                throw CheckError(CheckPhase.Type, span, "Optional size exceeds target address space")
            }
            tagged
        },
        EffectPayload.OptionalEnumeration(target) => {
            let layout = declarations[target.module_index].enumerations[target.index].representation.hosted_layout()
            let present(tagged) = layout.tagged_optional() else {
                throw CheckError(CheckPhase.Type, span, "Optional size exceeds target address space")
            }
            tagged
        },
        EffectPayload.Pointer(_) => ObjectLayout(8u64, 8u64)
    }
}

fn concrete_generic_type(value: GenericType): DataType? {
    match value {
        GenericType.Scalar(scalar) => present(DataType.Scalar(scalar)),
        GenericType.Product(id) => present(DataType.Product(id)),
        GenericType.ReadProduct(id) => present(DataType.ReadProductPlace(id)),
        GenericType.MutProduct(id) => present(DataType.ProductPlace(id)),
        GenericType.MutScalar(scalar) => present(DataType.ScalarPlace(scalar)),
        GenericType.ReadByteProduct(id) => present(DataType.ReadByteProduct(id)),
        GenericType.Enumeration(id) => present(DataType.Enumeration(id)),
        GenericType.Pointer(pointer) => present(DataType.Pointer(pointer)),
        GenericType.ByteSlicePointer(access) => present(DataType.ByteSlicePointer(access)),
        GenericType.StaticText => present(DataType.StaticText),
        GenericType.Bytes => present(DataType.BorrowedBytes),
        _ => none
    }
}

fn substitute_pointer(access: PointerAccess, argument: GenericArgument,
    read layouts: List<List<ProductState>>): DataType? {
    if let GenericArgument.Slice(Pointee.Scalar(element)) = argument, element.is(Scalar.U8) {
        return present(DataType.ByteSlicePointer(access))
    }
    let GenericArgument.Named(target) = argument else { return none }
    if !thin_pointee(target, layouts) { return none }
    present(DataType.Pointer(mettle_types.ThinPointer(access, target)))
}

fn substitute(value: GenericType, read arguments: [GenericArgument], read layouts: List<List<ProductState>>): DataType? {
    match value {
        GenericType.DirectCallback(_, _) => present(DataType.Scalar(Scalar.Unit)),
        GenericType.Parameter(index) => generic_value_argument(arguments[index]),
        GenericType.MutParameter(index) => mutable_generic_type(arguments[index], layouts),
        GenericType.PointerParameter(access, index) => substitute_pointer(access, arguments[index], layouts),
        GenericType.Outcome(index, error) => {
            let present(value) = generic_value_argument(arguments[index]) else { return none }
            let present(ok) = value.effect_payload() else { return none }
            present(DataType.Outcome(OutcomeType(ok, error)))
        },
        _ => concrete_generic_type(value)
    }
}

fn generic_tuple_component<region r>(read context: Context<region r>, owner: usize,
    read generic: GenericSignature, component: SyntaxNode): GenericType throws CheckError {
    let source = source_file(context.sources, owner)
    if let present(slot) = try generic_parameter(source.bytes.as_slice(), source.syntax, component, generic.names) {
        if generic.bounds[slot].unsized {
            throw CheckError(CheckPhase.Type, component.span, "tuple component requires a sized type")
        }
        if generic.bounds[slot].callback.is_present() { throw unsupported(component.span) }
        return GenericType.Parameter(slot)
    }
    if component.kind.is(NodeKind.TypeOutcome) {
        let parsed = read source.syntax
        let arguments = node(parsed, child(parsed, component, 1u32))
        if arguments.children.end - arguments.children.begin != 2u32 { throw unsupported(component.span) }
        let ok_node = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
        let err_node = try generic_type_argument(parsed, child(parsed, arguments, 1u32))
        if let present(slot) = try generic_parameter(source.bytes.as_slice(), parsed, ok_node, generic.names) {
            let err = try signature_type(context.sources, context.declarations, context.layouts,
                context.package_mounts[context.sources[owner].package_index], context.libraries, owner, err_node, true, false)
            let present(err_payload) = err.effect_payload() else { throw unsupported(err_node.span) }
            return GenericType.Outcome(slot, err_payload)
        }
    }
    match try signature_type(context.sources, context.declarations, context.layouts,
        context.package_mounts[context.sources[owner].package_index], context.libraries, owner, component, true, false) {
        DataType.Scalar(scalar) => GenericType.Scalar(scalar),
        DataType.Product(product) => GenericType.Product(product),
        DataType.Enumeration(id) => GenericType.Enumeration(id),
        _ => { throw unsupported(component.span) }
    }
}

fn specialize_tuple_result<region r>(read context: Context<region r>, mut body: Body, owner: usize,
    read generic: GenericSignature, id: NodeId, read arguments: [GenericArgument]): DataType throws CheckError {
    let parsed = read source_file(context.sources, owner).syntax
    let tuple = node(parsed, id)
    let count = tuple.children.end - tuple.children.begin
    var components = with_capacity<TupleComponent>(count as usize)
    for index in 0u32..count {
        let component = node(parsed, child(parsed, tuple, index))
        let resolved = if component.kind.is(NodeKind.TypeOutcome) &&
            !(try contains_generic_parameter(source_file(context.sources, owner).bytes.as_slice(), parsed, component, generic.names)) {
            present(try signature_type(context.sources, context.declarations, context.layouts,
                context.package_mounts[context.sources[owner].package_index], context.libraries, owner, component, true, false))
        } else {
            let required = try generic_tuple_component(context, owner, generic, component)
            substitute(required, arguments, context.layouts)
        }
        let ty = match resolved {
            present(DataType.Scalar(scalar)) => TupleComponent.Pointee(Pointee.Scalar(scalar)),
            present(DataType.Product(product)) => {
                if !context.layouts[product.module_index][product.index].value_eligible &&
                    !owned_product_value(context.declarations, context.layouts, product) {
                    throw unsupported(component.span)
                }
                TupleComponent.Pointee(Pointee.Product(product))
            },
            present(DataType.Enumeration(id)) => {
                let enumeration = read context.declarations[id.module_index].enumerations[id.index]
                if !enumeration.copyable || !enumeration.value_eligible { throw unsupported(component.span) }
                TupleComponent.Pointee(Pointee.Enumeration(id))
            },
            present(DataType.Outcome(outcome)) => TupleComponent.Outcome(outcome),
            _ => { throw unsupported(component.span) }
        }
        components.push(ty)
    }
    let key = tuple_key(components.as_slice())
    if let present(product) = context.tuples.get(key) { return DataType.Product(*product) }
    body.product_demand = present(ProductDemand.Tuple(owner, id, take components))
    throw unsupported(tuple.span)
}

fn generic_value_argument(argument: GenericArgument): DataType? {
    match argument {
        GenericArgument.Named(Pointee.Scalar(scalar)) => present(DataType.Scalar(scalar)),
        GenericArgument.Named(Pointee.Product(id)) => present(DataType.Product(id)),
        GenericArgument.Named(Pointee.Enumeration(id)) => present(DataType.Enumeration(id)),
        GenericArgument.Optional(ty) => present(DataType.Optional(match ty {
            Pointee.Scalar(scalar) => mettle_types.CopyPayload.Scalar(scalar),
            Pointee.Product(id) => mettle_types.CopyPayload.Product(id),
            Pointee.Enumeration(id) => mettle_types.CopyPayload.Enumeration(id)
        })),
        _ => none
    }
}

fn outcome_success_identity(payload: EffectPayload, span: Span): GenericArgument throws CheckError {
    match payload {
        EffectPayload.Scalar(scalar) => GenericArgument.Named(Pointee.Scalar(scalar)),
        EffectPayload.Product(id) => GenericArgument.Named(Pointee.Product(id)),
        EffectPayload.Enumeration(id) => GenericArgument.Named(Pointee.Enumeration(id)),
        EffectPayload.OptionalScalar(scalar) => GenericArgument.Optional(Pointee.Scalar(scalar)),
        EffectPayload.OptionalProduct(id) => GenericArgument.Optional(Pointee.Product(id)),
        EffectPayload.OptionalEnumeration(id) => GenericArgument.Optional(Pointee.Enumeration(id)),
        EffectPayload.Pointer(_) => throw unsupported(span)
    }
}

fn readonly_generic_type(argument: GenericArgument, read layouts: List<List<ProductState>>): DataType? {
    match argument {
        GenericArgument.Text => present(DataType.BorrowedText),
        GenericArgument.Slice(pointee) => {
            let present(element) = SliceElement.from_pointee(pointee) else { return none }
            present(SliceBacking.Anonymous.view(element))
        },
        GenericArgument.Named(Pointee.Scalar(scalar)) => DataType.Scalar(scalar).as_read_place(),
        GenericArgument.Named(Pointee.Product(id)) => {
            let state = read layouts[id.module_index][id.index]
            if !state.read_eligible && !state.value_eligible && !has_byte_tail(state) { return none }
            present(read_product_type(id, state))
        },
        _ => none
    }
}

fn mutable_generic_type(argument: GenericArgument, read layouts: List<List<ProductState>>): DataType? {
    let GenericArgument.Named(Pointee.Product(id)) = argument else { return none }
    let state = read layouts[id.module_index][id.index]
    if !state.value_eligible || state.region_field.is_present() { return none }
    present(DataType.ProductPlace(id))
}

fn readonly_generic_identity(mut body: Body, value: ValueType): GenericArgument? {
    if value.is_text() { return present(GenericArgument.Text) }
    if let present((element, backing)) = value.slice() {
        if let SliceBacking.Temporary(_) = backing { return none }
        return present(GenericArgument.Slice(match element {
            SliceElement.Byte => Pointee.Scalar(Scalar.U8),
            SliceElement.Product(id) => Pointee.Product(id)
        }))
    }
    match value {
        ValueType.Product(id) | ValueType.ReadProduct(id) | ValueType.ReadByteProduct(id) =>
            present(GenericArgument.Named(Pointee.Product(id))),
        ValueType.Concrete(_) | ValueType.Integer(_) =>
            present(GenericArgument.Named(Pointee.Scalar(body.integers.known(value).or(Scalar.I32)))),
        _ => none
    }
}

fn require_generic_bounds(read bounds: GenericBounds, unsized: bool, is_static: bool, span: Span): Unit throws CheckError {
    if unsized && !bounds.unsized {
        throw CheckError(CheckPhase.Type, span, "generic type argument must be sized")
    }
    if bounds.static_bound.is_present() && !is_static {
        throw CheckError(CheckPhase.Type, span, "generic type argument does not satisfy Static")
    }
}

fn generic_call_argument<region r>(read context: Context<region r>, annotation: SyntaxNode): GenericArgument throws CheckError {
    let owner = context.owner.module_index
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    if !context.type_arguments.is_empty() {
        let scope = read context.declarations[owner]
        let origin = scope.parameter_owners[context.owner.index]
        let signature = scope.function_headers[origin].generics.as_view().or_panic()
        if let present(index) = try generic_parameter(bytes, parsed, annotation, signature.names) {
            return context.type_arguments[index]
        }
    }
    if annotation.kind.is(NodeKind.TypeSlice) && annotation.children.end - annotation.children.begin == 1u32 {
        let element = node(parsed, child(parsed, annotation, 0u32))
        let pointee = try product_pointee(context.sources, context.declarations, context.mounts, context.libraries, owner, none, element)
        if let Pointee.Product(id) = pointee, has_byte_tail(context.layouts[id.module_index][id.index]) {
            throw CheckError(CheckPhase.Type, element.span, "slice element must be sized")
        }
        return GenericArgument.Slice(pointee)
    }
    if annotation.kind.is(NodeKind.TypeOptional) {
        let inner = node(parsed, child(parsed, annotation, 0u32))
        match try generic_call_argument(context, inner) {
            GenericArgument.Named(pointee) => {
                if let Pointee.Product(id) = pointee, has_byte_tail(context.layouts[id.module_index][id.index]) {
                    throw CheckError(CheckPhase.Type, inner.span, "Optional payload requires a sized type")
                }
                return GenericArgument.Optional(pointee)
            },
            GenericArgument.Slice(_) | GenericArgument.Text => {
                throw CheckError(CheckPhase.Type, inner.span, "Optional payload requires a sized type")
            },
            _ => { throw unsupported(inner.span) }
        }
    }
    if annotation.kind.is(NodeKind.TypeName) {
        if annotation.children.end - annotation.children.begin == 1u32,
            let present(scalar) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]) {
            return GenericArgument.Named(Pointee.Scalar(scalar))
        }
        if let present(NominalType.Text) = try annotation_nominal(context.sources, context.declarations, context.mounts,
            context.libraries, owner, annotation) { return GenericArgument.Text }
    }
    GenericArgument.Named(try product_pointee(context.sources, context.declarations, context.mounts,
        context.libraries, owner, none, annotation))
}

fn type_query_annotation(read parsed: Parsed, callee: SyntaxNode, arguments: SyntaxNode): SyntaxNode throws CheckError {
    let types = node(parsed, child(parsed, callee, 1u32))
    if types.children.end - types.children.begin != 1u32 {
        throw CheckError(CheckPhase.Type, callee.span, "primitive operation requires one type argument")
    }
    if arguments.children.begin != arguments.children.end {
        throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
    }
    try generic_type_argument(parsed, child(parsed, types, 0u32))
}

fn named_type_identity<region r>(read context: Context<region r>, annotation: SyntaxNode): TypeIdentity throws CheckError {
    let present(identity) = (try generic_call_argument(context, annotation)).identity() else { throw unsupported(annotation.span) }
    identity
}

fn checked_type_identity<region r>(read context: Context<region r>, annotation: SyntaxNode): TypeIdentity throws CheckError {
    let identity = try named_type_identity(context, annotation)
    let eligible = match identity {
        TypeIdentity.Named(Pointee.Product(id)) | TypeIdentity.Slice(Pointee.Product(id)) => {
            let layout = read context.layouts[id.module_index][id.index]
            layout.value_eligible || layout.region_field.is_present() || has_byte_tail(layout)
        },
        TypeIdentity.Named(Pointee.Enumeration(id)) | TypeIdentity.Slice(Pointee.Enumeration(id)) => {
            let nominal = read context.declarations[id.module_index].enumerations[id.index]
            nominal.copyable && nominal.regions.is_empty() && !nominal.variants.is_empty()
        },
        _ => true
    }
    if !eligible { throw unsupported(annotation.span) }
    identity
}

fn static_argument<region r>(read context: Context<region r>, value: GenericArgument): bool {
    var pending = List<Pointee>()
    match take value {
        GenericArgument.Named(value) => pending.push(take value),
        GenericArgument.Optional(value) => pending.push(take value),
        GenericArgument.Slice(value) => pending.push(take value),
        GenericArgument.Text | GenericArgument.DirectCallback(_) => { return true }
    }
    var seen = Set<(usize, usize, usize)>()
    while let present(value) = pending.pop() {
        if !seen.insert(value.identity_key()) { continue }
        match value {
            Pointee.Scalar(_) => {},
            Pointee.Product(id) => {
                let header = read context.declarations[id.module_index].products[id.index]
                if !header.regions.is_empty() { return false }
                for field in context.layouts[id.module_index][id.index].fields.as_slice() {
                    match field.field_type {
                        FieldType.Product(id) | FieldType.Optional(mettle_types.CopyPayload.Product(id)) =>
                            pending.push(Pointee.Product(id)),
                        FieldType.Enumeration(id) | FieldType.Optional(mettle_types.CopyPayload.Enumeration(id)) =>
                            pending.push(Pointee.Enumeration(id)),
                        FieldType.RegionSlice(_, _) | FieldType.MutableRegionBytes => { return false },
                        _ => {}
                    }
                }
            },
            Pointee.Enumeration(id) => {
                for variant in context.declarations[id.module_index].enumerations[id.index].variants.as_slice() {
                    for ty in variant.types.as_slice() {
                        match ty {
                            DataType.Product(id) | DataType.Optional(mettle_types.CopyPayload.Product(id)) =>
                                pending.push(Pointee.Product(id)),
                            DataType.Enumeration(id) | DataType.Optional(mettle_types.CopyPayload.Enumeration(id)) =>
                                pending.push(Pointee.Enumeration(id)),
                            _ => {}
                        }
                    }
                }
            }
        }
    }
    true
}

fn consuming_place(read parsed: Parsed, read body: Body, argument: NodeId): bool {
    var id = argument
    loop {
        let item = node(parsed, id)
        if let present(fact) = body.expressions[id.index as usize - body.first] {
            match fact.binding {
                present(Binding.Local(_)) | present(Binding.Parameter(_)) => { return true },
                present(Binding.Constant(_)) => { return false },
                _ => {}
            }
        }
        if !(item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.Field) || item.kind.is(NodeKind.Index)) {
            return false
        }
        id = child(parsed, item, 0u32)
    }
}

fn specialize_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    path: SyntaxNode, types: SyntaxNode, arguments: SyntaxNode, reachable: bool, mark: usize, capturing: bool,
    projecting: bool): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let declaration = if let present(method) = try static_method_path(context, body, path) { method } else {
        var module_index = context.owner.module_index
        var identifier = path
        if path.kind.is(NodeKind.Field) {
            module_index = try module_target(context, body, node(parsed, child(parsed, path, 0u32)), path.span)
            identifier = node(parsed, child(parsed, path, 1u32))
        } else if !path.kind.is(NodeKind.Name) { throw unsupported(path.span) }
        let spelling = try name(bytes, parsed, identifier)
        if path.kind.is(NodeKind.Name) && context.resolve(body, spelling).is_present() {
            throw CheckError(CheckPhase.Type, path.span, "expression is not callable")
        }
        try function_target(context, module_index, spelling, path.span)
    }
    let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
    let present(generic) = header.generics.as_view() else {
        throw CheckError(CheckPhase.Type, path.span, "function does not take type arguments")
    }
    if generic.implicit_read { throw unsupported(types.span) }
    try specialize_typed_call(context, mut body, id, declaration, generic, present(types), arguments, reachable, mark, capturing, projecting)
}

fn direct_callback_argument<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    taking: bool): FunctionId throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let operand = ungroup(parsed, id)
    let item = node(parsed, operand)
    let owner = context.owner.module_index
    if item.kind.is(NodeKind.Closure) {
        if !context.type_arguments.is_empty() { throw unsupported(item.span) }
        let scope = read context.declarations[owner]
        if let present(target) = scope.closure_bodies.get((context.owner.index, operand.index)) { return *target }
        let arity = item.children.end - item.children.begin
        if arity != 3u32 && arity != 4u32 { throw unsupported(item.span) }
        let offset = arity - 3u32
        if offset == 1u32 {
            let mode = node(parsed, child(parsed, item, 0u32)).span
            if read bytes[mode.begin as usize..mode.end as usize] != b"take" { throw unsupported(mode) }
            if !taking {
                throw CheckError(CheckPhase.Type, item.span, "callable does not satisfy its declared invocation mode")
            }
        }
        let parameters = node(parsed, child(parsed, item, offset))
        if !parameters.kind.is(NodeKind.Parameters) || parameters.children.begin != parameters.children.end {
            throw unsupported(item.span)
        }
        let root = child(parsed, item, offset + 2u32).index
        if !node(parsed, NodeId(root)).kind.is(NodeKind.Block) { throw unsupported(item.span) }
        var pending = List<NodeId>()
        pending.push(NodeId(root))
        while let present(current) = pending.pop() {
            let part = node(parsed, current)
            if part.kind.is(NodeKind.Name) && context.resolve(body, try name(bytes, parsed, part)).is_present() {
                throw CheckError(CheckPhase.Feature, part.span, "native direct callbacks cannot capture enclosing bindings")
            }
            for position in part.children.begin..part.children.end {
                let nested = parsed.children[position as usize]
                pending.push(nested)
            }
        }
        let annotation = node(parsed, child(parsed, item, offset + 1u32))
        let result = try signature_type(context.sources, context.declarations, context.layouts, context.mounts,
            context.libraries, owner, annotation, true, true, false, true)
        match result {
            DataType.Scalar(_) | DataType.Product(_) => {},
            _ => { throw unsupported(annotation.span) }
        }
        body.closure_demand = present(ClosureDemand(operand, NodeId(root), result))
        throw unsupported(item.span)
    }
    if !item.kind.is(NodeKind.Name) { throw unsupported(item.span) }
    let spelling = try name(bytes, parsed, item)
    if context.resolve(body, spelling).is_present() { throw unsupported(item.span) }
    let scope = macro_reference_scope(context.source, item.span.begin).or(owner)
    let declaration = try function_target(context, scope, spelling, item.span)
    let functions = read context.declarations[declaration.module_index]
    let present(index) = functions.definition_ids[declaration.index] else { throw unsupported(item.span) }
    let target = read functions.functions[index]
    if !target.parameters.is_empty() || target.unsafe_call || target.error.is_present() ||
        target.c_symbol.is_present() || target.track_caller {
        throw CheckError(CheckPhase.Feature, item.span, "native direct callbacks require safe nonthrowing functions with no parameters")
    }
    FunctionId(declaration.module_index, index)
}

fn specialize_typed_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    declaration: FunctionDeclaration, read generic: GenericSignature, types: SyntaxNode?, arguments: SyntaxNode,
    reachable: bool, mark: usize, capturing: bool, projecting: bool): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    if !generic.regions.is_empty() {
        throw CheckError(CheckPhase.Feature, node(parsed, id).span, "native regional generic specialization is not supported yet")
    }
    let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
    try require_call_safety(header.unsafe_call, body.unsafe_context, node(parsed, id).span)
    let owner_slot = if let GenericType.DependentProduct(_, slot) = generic.result, types.is_none() {
        present(slot)
    } else { none }
    if let present(list) = types, list.children.end - list.children.begin != generic.names.len() as u32 {
        throw CheckError(CheckPhase.Type, list.span, "generic argument count does not match its type parameters")
    }
    var inferred = with_capacity<GenericArgument?>(generic.names.len())
    for index in 0usize..generic.names.len() {
        if let present(list) = types {
            let annotation = try generic_type_argument(parsed, child(parsed, list, index as u32))
            if generic.bounds[index].callback.is_present() { throw unsupported(annotation.span) }
            let actual = try generic_call_argument(context, annotation)
            try require_concrete_bounds(context, generic.bounds[index], actual, annotation.span)
            inferred.push(present(actual))
        } else { inferred.push(none) }
    }
    if arguments.children.end - arguments.children.begin != generic.parameters.len() as u32 {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    var completes = true
    for index in 0usize..generic.parameters.len() {
        let argument = child(parsed, arguments, index as u32)
        let parameter = generic.parameters[index]
        let span = node(parsed, argument).span
        if let GenericType.RefCellParameter(owner, slot) = parameter {
            let (source, cell) = try optional_cell_argument(context, body, argument)
            let present(payload) = ref_cell_payload(context.declarations, context.layouts, cell) else {
                throw CheckError(CheckPhase.Type, span, "cell payload does not match the parameter type")
            }
            if cell.module_index != owner { throw CheckError(CheckPhase.Type, span, "cell payload does not match the parameter type") }
            let identity = GenericArgument.Named(payload)
            if let present(previous) = inferred[slot] {
                if previous.key() != identity.key() {
                    throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                }
            } else {
                try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                inferred[slot] = present(identity)
            }
            body.record(argument, Fact(none, present(Binding.OptionalCellArgument(source, cell)), none))
            continue
        }
        if let GenericType.DirectCallback(slot, bound) = parameter {
            let bound_inputs = node(source_file(context.sources, declaration.module_index).syntax, bound.inputs)
            if bound_inputs.children.begin != bound_inputs.children.end || bound.mutable {
                throw unsupported(span)
            }
            let target = try direct_callback_argument(context, mut body, argument, bound.taking)
            let result = context.declarations[target.module_index].functions[target.index].result
            let identity = match result {
                DataType.Scalar(scalar) => GenericArgument.Named(Pointee.Scalar(scalar)),
                DataType.Product(product) => GenericArgument.Named(Pointee.Product(product)),
                _ => { throw unsupported(span) }
            }
            if let CallbackOutput.Parameter(output) = bound.output {
                if let present(previous) = inferred[output], previous.key() != identity.key() {
                    throw CheckError(CheckPhase.Type, span, "callback result does not match the generic type argument")
                }
                try require_concrete_bounds(context, generic.bounds[output], identity, span)
                inferred[output] = present(identity)
            } else if let CallbackOutput.Scalar(scalar) = bound.output, !result.is_scalar(scalar) {
                throw CheckError(CheckPhase.Type, span, "callback result does not match the callable bound")
            } else if let CallbackOutput.Deferred(_) = bound.output {
                throw unsupported(span)
            }
            let callback = GenericArgument.DirectCallback(target)
            if let present(previous) = inferred[slot], previous.key() != callback.key() {
                throw CheckError(CheckPhase.Type, span, "conflicting inferred callback types")
            }
            inferred[slot] = present(callback)
            body.record(argument, Fact(present(ValueType.Concrete(Scalar.Unit)), present(Binding.DirectCallbackArgument), none))
            continue
        }
        if let GenericType.FormatMessage(product) = parameter {
            let view = DataType.RegionProduct(product, SliceBacking.Parameter(index))
            if let present(value) = try format_argument(context, mut body, argument, view) {
                let present(found) = value.region_operand() else { throw unsupported(span) }
                if view.call_backing(found).is_none() {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the region parameter type")
                }
            } else { completes = false }
            continue
        }
        if let GenericType.MutParameter(slot) = parameter {
            if let present(identity) = inferred[slot] {
                let present(view) = mutable_generic_type(identity, context.layouts) else { throw unsupported(span) }
                completes = (try call_argument(context, mut body, argument, reachable && completes, view)) && completes
            } else {
                if node(parsed, argument).kind.is(NodeKind.NamedArgument) { throw unsupported(span) }
                let actual = try place_argument(context, mut body, argument, reachable && completes, false)
                if let present(value) = actual {
                    let ValueType.Product(product) = value else { throw unsupported(span) }
                    let identity = GenericArgument.Named(Pointee.Product(product))
                    if mutable_generic_type(identity, context.layouts).is_none() { throw unsupported(span) }
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
                completes = completes && actual.is_present()
            }
            continue
        }
        if let GenericType.PointerParameter(access, slot) = parameter, owner_slot == present(slot) {
            if node(parsed, argument).kind.is(NodeKind.NamedArgument) { throw unsupported(span) }
            let actual = try expression(context, mut body, argument, reachable && completes)
            if let present(value) = actual {
                let ValueType.Pointer(pointer) = value else {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                }
                let Pointee.Product(_) = pointer.pointee else {
                    throw CheckError(CheckPhase.Type, span, "dependent owner inference requires a nominal product pointer")
                }
                if pointer.access as u32 != access as u32 {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                }
                if !thin_pointee(pointer.pointee, context.layouts) { throw unsupported(span) }
                let identity = GenericArgument.Named(pointer.pointee)
                if let present(previous) = inferred[slot] {
                    if previous.key() != identity.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                    }
                } else {
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
            }
            completes = completes && actual.is_present()
            continue
        }
        let direct = match parameter {
            GenericType.DependentProduct(origin, slot) => {
                let present(actual) = inferred[slot] else {
                    throw CheckError(CheckPhase.Type, span, "cannot infer generic type argument")
                }
                let present(product) = dependent_product_instance(context.declarations, origin, actual) else {
                    throw CheckError(CheckPhase.Feature, span, "dependent owned parameter requires an existing concrete product application")
                }
                if !owned_product_value(context.declarations, context.layouts, product) ||
                    context.declarations[product.module_index].products[product.index].destructor_function.is_none() {
                    throw unsupported(span)
                }
                present(DataType.Product(product))
            },
            GenericType.CopyProductParameter(origin, slot) => {
                let present(actual) = inferred[slot] else {
                    throw CheckError(CheckPhase.Type, span, "cannot infer generic type argument")
                }
                present(DataType.Product(try dependent_copy_product(context, origin, actual, span)))
            },
            GenericType.PointerParameter(access, slot) => {
                let present(actual) = inferred[slot] else {
                    throw CheckError(CheckPhase.Type, span, "cannot infer generic type argument")
                }
                let present(concrete) = substitute_pointer(access, actual, context.layouts) else { throw unsupported(span) }
                present(concrete)
            },
            GenericType.Parameter(slot) => match inferred[slot] {
                present(GenericArgument.Named(Pointee.Product(product))) => {
                    if !context.declarations[product.module_index].products[product.index].copyable ||
                        !context.layouts[product.module_index][product.index].value_eligible { throw unsupported(span) }
                    present(DataType.Product(product))
                },
                present(GenericArgument.Named(Pointee.Enumeration(id))) => {
                    let enumeration = read context.declarations[id.module_index].enumerations[id.index]
                    if !enumeration.copyable || !enumeration.value_eligible { throw unsupported(span) }
                    present(DataType.Enumeration(id))
                },
                _ => none
            },
            GenericType.Scalar(_) | GenericType.StaticText => none,
            _ => concrete_generic_type(parameter)
        }
        if let present(concrete) = direct {
            completes = (try call_argument(context, mut body, argument, reachable && completes, concrete)) && completes
            continue
        }
        if let GenericType.Outcome(slot, err) = parameter {
            let expected = if let present(identity) = inferred[slot] {
                let present(value) = generic_value_argument(identity) else { throw unsupported(span) }
                let present(ok) = value.effect_payload() else { throw unsupported(span) }
                present(ValueType.Outcome(OutcomeType(ok, err)))
            } else { none }
            let actual = try expression(context, mut body, argument, reachable && completes, false, false, expected)
            if let present(value) = actual {
                let ValueType.Outcome(outcome) = value else {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                }
                if !outcome.err.value_type().is(err.value_type()) {
                    throw CheckError(CheckPhase.Type, span, "Outcome failure does not match the parameter type")
                }
                let identity = try outcome_success_identity(outcome.ok, span)
                if let present(previous) = inferred[slot] {
                    if previous.key() != identity.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                    }
                } else {
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
            }
            completes = completes && actual.is_present()
            continue
        }
        if let GenericType.ReadParameter(slot) = parameter {
            let expected = if let present(ty) = inferred[slot] {
                let present(view) = readonly_generic_type(ty, context.layouts) else { throw unsupported(span) }
                if let DataType.ReadScalarPlace(scalar) = view { present(ValueType.Concrete(scalar)) } else { none }
            } else { none }
            let actual = try place_argument(context, mut body, argument, reachable && completes, true, true, expected)
            if let present(value) = actual {
                let present(identity) = readonly_generic_identity(mut body, value) else { throw unsupported(span) }
                if readonly_generic_type(identity, context.layouts).is_none() { throw unsupported(span) }
                if let present(previous) = inferred[slot] {
                    if previous.key() != identity.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                    }
                } else {
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
                if let GenericArgument.Named(Pointee.Scalar(scalar)) = identity {
                    try require_type(mut body, actual, ValueType.Concrete(scalar), span)
                }
            }
            completes = completes && actual.is_present()
            continue
        }
        let expected = match parameter {
            GenericType.Scalar(scalar) => scalar,
            GenericType.Parameter(slot) => {
                let present(GenericArgument.Named(Pointee.Scalar(scalar))) = inferred[slot] else {
                    throw CheckError(CheckPhase.Feature, span, "native by-value generic arguments require an explicit scalar or Copy nominal type")
                }
                scalar
            },
            _ => { throw unsupported(span) }
        }
        let actual = try expression(context, mut body, argument, reachable && completes)
        if let present(value) = actual {
            if let GenericType.Parameter(_) = parameter {
                if !body.integers.known(value).or(Scalar.I32).is(expected) ||
                    !body.integers.unify(value, ValueType.Concrete(expected)) {
                    throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                }
            } else if !body.integers.unify(value, ValueType.Concrete(expected)) {
                throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
            }
            if generic.takes[index] && context.type_arguments.is_empty() && consuming_place(parsed, body, argument) {
                throw CheckError(CheckPhase.Feature, span, "native generic calls cannot yet move from a caller's place")
            }
        }
        completes = completes && actual.is_present()
    }
    var actual_types = with_capacity<GenericArgument>(inferred.len())
    for argument in inferred.as_slice() {
        let present(actual) = argument else {
            throw CheckError(CheckPhase.Type, arguments.span, "cannot infer generic type argument")
        }
        actual_types.push(actual)
    }
    var result_source: usize? = none
    let result = if let GenericType.ReadRefCell(slot, source) = generic.result {
        if !projecting { throw unsupported(node(parsed, id).span) }
        let GenericType.RefCellParameter(owner, _) = generic.parameters[source] else { throw unsupported(arguments.span) }
        let present(cell) = ref_cell_instance(context.declarations, owner, actual_types[slot]) else { throw unsupported(arguments.span) }
        result_source = present(source)
        DataType.ReadProductPlace(cell)
    } else if let GenericType.DependentProduct(origin, slot) = generic.result {
        let present(product) = dependent_product_instance(context.declarations, origin, actual_types[slot]) else {
            throw CheckError(CheckPhase.Feature, arguments.span, "dependent owned result requires an existing concrete product application")
        }
        if !owned_product_value(context.declarations, context.layouts, product) { throw unsupported(arguments.span) }
        DataType.Product(product)
    } else if let GenericType.CopyProductParameter(origin, slot) = generic.result {
        DataType.Product(try dependent_copy_product(context, origin, actual_types[slot], arguments.span))
    } else if let GenericType.TupleResult(id) = generic.result {
        try specialize_tuple_result(context, mut body, declaration.module_index, generic, id, actual_types.as_slice())
    } else {
        let present(result) = substitute(generic.result, actual_types.as_slice(), context.layouts) else {
            if let GenericType.PointerParameter(_, _) = generic.result { throw unsupported(arguments.span) }
            throw CheckError(CheckPhase.Feature, arguments.span, "native generic parameter results require scalar types")
        }
        result
    }
    if reachable && completes { try body.exclusive_loans.check_activation(mark, arguments.span) }
    body.exclusive_loans.release_to(mark)
    let span = node(parsed, id).span
    let (error, effect, value) = if let present(abstract) = generic.error {
        let present(error) = substitute(abstract, actual_types.as_slice(), context.layouts) else { throw unsupported(span) }
        if !error.is_effect_payload() || (!result.is_effect_payload() && !result.is_scalar(Scalar.Never)) {
            throw unsupported(span)
        }
        if capturing {
            let present(ok) = result.effect_payload() else { throw unsupported(span) }
            let present(err) = error.effect_payload() else { throw unsupported(span) }
            let outcome = OutcomeType(ok, err)
            (present(error), SpecializedEffect.Capture(outcome), ValueType.Outcome(outcome))
        } else {
            if !body.propagating { throw CheckError(CheckPhase.Effects, span, "throwing call requires try or capture") }
            try body.add_effect(error, span)
            (present(error), SpecializedEffect.Propagate(error), ValueType.from_result(result))
        }
    } else { (none, SpecializedEffect.Plain, ValueType.from_result(result)) }
    body.specializations.push(Specialization(id, declaration,
        SpecializationArguments.Explicit(take actual_types, result, error, result_source), effect))
    if completes && (!result.is_scalar(Scalar.Never) || capturing) { present(value) } else { none }
}

fn require_concrete_bounds<region r>(read context: Context<region r>, read bounds: GenericBounds, actual: GenericArgument,
    span: Span): Unit throws CheckError {
    let unsized = match actual {
        GenericArgument.Text | GenericArgument.Slice(_) => true,
        GenericArgument.Named(Pointee.Product(id)) => has_byte_tail(context.layouts[id.module_index][id.index]),
        _ => false
    }
    try require_generic_bounds(bounds, unsized, bounds.static_bound.is_none() || static_argument(context, actual), span)
    let obligations = generic_obligations(bounds)
    if obligations.is_empty() { return }
    let GenericArgument.Named(Pointee.Product(product)) = actual else { throw unsupported(span) }
    for obligation in obligations {
        if !obligation.positional.is_empty() {
            throw CheckError(CheckPhase.Feature, span, "native positional interface specialization is not supported yet")
        }
        if !obligation.read_equalities.is_empty() { throw unsupported(span) }
        let contract = obligation.contract
        try require_interface_proof(context.sources, context.declarations, context.layouts, context.libraries,
            contract, interfaces.Target.Product(product), obligation.equalities, span)
    }
}

fn require_type(mut body: Body, value: ValueType?, expected: ValueType, span: Span): Unit throws CheckError {
    let present(actual) = value else { return }
    if body.integers.unify(actual, expected) { return }
    if let ValueType.RegionProduct(id, backing) = expected {
        if let ValueType.RegionProduct(found, origin) = actual, id.is(found) {
            if backing.accepts(origin) { return }
            throw CheckError(CheckPhase.Region, span, "product borrows from a different source")
        }
        throw CheckError(CheckPhase.Type, span, "value does not match the expected nominal product type")
    }
    if expected.is_text() {
        if actual.is_text() {
            if expected.region_operand().or_panic().accepts(actual.region_operand().or_panic()) { return }
            if let ValueType.StaticText = expected {
                throw CheckError(CheckPhase.Region, span, "borrowed Text does not have static backing storage")
            }
            throw CheckError(CheckPhase.Region, span, "Text borrows from a different source")
        }
        throw CheckError(CheckPhase.Type, span, "value does not match the expected Text type")
    }
    if let ValueType.TrackedSlice(element, backing) = expected {
        if let present((found, origin)) = actual.slice(), element.is(found) {
            if backing.accepts(origin) { return }
            throw CheckError(CheckPhase.Region, span, "slice borrows from a different source")
        }
        throw CheckError(CheckPhase.Type, span, "value does not match the expected slice type")
    }
    if let ValueType.StaticBytes = expected {
        if actual.is_byte_view() {
            throw CheckError(CheckPhase.Region, span, "borrowed byte slice does not have static backing storage")
        }
        throw CheckError(CheckPhase.Type, span, "expected a static read byte slice")
    }
    if actual.is_bytes() || expected.is_bytes() {
        throw CheckError(CheckPhase.Type, span, "value does not match the expected byte array or view type")
    }
    if expected.outcome().is_present() || actual.outcome().is_present() {
        throw CheckError(CheckPhase.Type, span, "value does not match the expected Outcome type")
    }
    if let present(payload) = expected.optional(), body.integers.unify(actual, ValueType.from_data(payload.value_type())) {
        throw unsupported(span)
    }
    if expected.optional().is_present() || actual.optional().is_present() {
        throw CheckError(CheckPhase.Type, span, "value does not match the expected optional type")
    }
    if let ValueType.Enumeration(_) = expected {
        throw CheckError(CheckPhase.Type, span, "value does not match the expected nominal enum type")
    }
    if let ValueType.Enumeration(_) = actual {
        throw CheckError(CheckPhase.Type, span, "unexpected nominal enum value")
    }
    if let ValueType.Product(_) = expected {
        throw CheckError(CheckPhase.Type, span, "value does not match the expected nominal product type")
    }
    if let ValueType.ReadByteProduct(_) = expected {
        throw CheckError(CheckPhase.Type, span, "value does not match the expected nominal readonly byte product")
    }
    if let ValueType.Product(_) = actual {
        throw CheckError(CheckPhase.Type, span, "expected a scalar, found a product")
    }
    if let ValueType.Callable(_) = expected { throw CheckError(CheckPhase.Type, span, "value does not match the expected callable type") }
    if let ValueType.Pointer(_) | ValueType.ByteSlicePointer(_) = expected { throw CheckError(CheckPhase.Type, span, "value does not match the expected raw pointer type") }
    if let ValueType.Pointer(_) | ValueType.ByteSlicePointer(_) = actual { throw CheckError(CheckPhase.Type, span, "expected a scalar, found a raw pointer") }
    let expected = if let present(scalar) = body.integers.known(expected) { scalar } else { Scalar.I32 }
    let found = if let present(scalar) = body.integers.known(actual) { scalar } else { Scalar.I32 }
    let message = match (expected, found) {
        (Scalar.I32, Scalar.Bool) => "expected i32, found bool",
        (Scalar.I32, Scalar.Unit) => "expected i32, found Unit",
        (Scalar.Bool, Scalar.I32) => "expected bool, found i32",
        (Scalar.Bool, Scalar.Unit) => "expected bool, found Unit",
        (Scalar.Unit, Scalar.I32) => "expected Unit, found i32",
        (Scalar.Unit, Scalar.Bool) => "expected Unit, found bool",
        _ => "scalar type does not match the expected type"
    }
    throw CheckError(CheckPhase.Type, span, message)
}

fn value_field_type(field: FieldType, span: Span): ValueType throws CheckError {
    match field {
        FieldType.Scalar(scalar) => ValueType.Concrete(scalar),
        FieldType.Array(array) => ValueType.Array(array),
        FieldType.Product(id) => ValueType.Product(id),
        FieldType.Enumeration(id) => ValueType.Enumeration(id),
        FieldType.StaticBytes => ValueType.StaticBytes,
        FieldType.StaticText => ValueType.StaticText,
        FieldType.ByteTail => ValueType.BorrowedBytes,
        FieldType.RegionSlice(pointee, _) => {
            let present(element) = SliceElement.from_pointee(pointee) else { throw unsupported(span) }
            ValueType.from_data(SliceBacking.Anonymous.view(element))
        },
        FieldType.Optional(payload) => ValueType.Optional(payload),
        FieldType.Outcome(outcome) => ValueType.Outcome(outcome),
        FieldType.Callable(id) => ValueType.Callable(id),
        FieldType.ByteSlicePointer(access) => ValueType.ByteSlicePointer(access),
        FieldType.ThinPointer(access, pointee) => match pointee {
            Pointee.Scalar(Scalar.U8) | Pointee.Product(_) => ValueType.Pointer(mettle_types.ThinPointer(access, pointee)),
            _ => { throw unsupported(span) }
        },
        _ => { throw unsupported(span) }
    }
}

fn require_borrow_field(value: ValueType, span: Span): Unit throws CheckError {
    match value {
        ValueType.Concrete(scalar) => { if !scalar.has_scalar_storage() { throw unsupported(span) } },
        ValueType.Product(_) | ValueType.Array(_) | ValueType.Callable(_) | ValueType.Pointer(_) | ValueType.ByteSlicePointer(_) => {},
        _ => { throw unsupported(span) }
    }
}

fn product_field_index<region r>(read context: Context<region r>, product: ProductId, field: SyntaxNode): usize throws CheckError {
    let parsed = read context.source.syntax
    let identifier = node(parsed, child(parsed, field, 1u32))
    let fields = read context.layouts[product.module_index][product.index].fields
    let bytes = context.source.bytes.as_slice()
    if context.declarations[product.module_index].products[product.index].members.kind.is(NodeKind.TypeTuple) {
        let spelling = read bytes[identifier.span.begin as usize..identifier.span.end as usize]
        for digit in spelling {
            if digit < b'0' || digit > b'9' {
                throw CheckError(CheckPhase.Type, identifier.span, "tuple field selector must be an unsuffixed decimal index")
            }
        }
        let (_, index) = try integer_magnitude(spelling, identifier.span)
        if index >= fields.len() as u128 {
            throw CheckError(CheckPhase.Type, identifier.span, "tuple field index is out of range")
        }
        return index as usize
    }
    let spelling = try name(bytes, parsed, identifier)
    let scope = if let present(definition) = macro_reference_scope(context.source, identifier.span.begin) {
        definition
    } else { context.owner.module_index }
    for index in 0usize..fields.len() {
        let member = read fields[index]
        if member.name != spelling { continue }
        if !member.exported && !inside_module(context.sources, scope, product.module_index) {
            throw CheckError(CheckPhase.Name, identifier.span, "product field is private")
        }
        return index
    }
    throw CheckError(CheckPhase.Name, identifier.span, "unknown product field")
}

fn product_field<region r>(read context: Context<region r>, product: ProductId, field: SyntaxNode): (usize, ValueType) throws CheckError {
    let index = try product_field_index(context, product, field)
    let member = context.layouts[product.module_index][product.index].fields[index].field_type
    (index, try value_field_type(member, field.span))
}

fn constructor_field<region r>(read context: Context<region r>, read body: Body,
    item: SyntaxNode): (ProductId, usize, ValueType)? throws CheckError {
    if body.required_constant || !item.kind.is(NodeKind.Field) { return none }
    let signature = read context.declarations[context.owner.module_index].functions[context.owner.index]
    if signature.result_source.is_present() { return none }
    let DataType.ProductPlace(product) = signature.result else { return none }
    let parsed = read context.source.syntax
    let base = node(parsed, ungroup(parsed, child(parsed, item, 0u32)))
    if !base.kind.is(NodeKind.Name) { return none }
    let spelling = try name(context.source.bytes.as_slice(), parsed, base)
    if spelling.as_slice() != b"self" || context.resolve(body, spelling).is_present() { return none }
    let (member, value) = try product_field(context, product, item)
    present((product, member, value))
}

fn checked_place<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    enum_place: bool = false): CheckedPlace? throws CheckError {
    let parsed = read context.source.syntax
    var steps = List<NodeId>()
    var cursor = id
    var item = node(parsed, cursor)
    while item.kind.is(NodeKind.Field) || item.kind.is(NodeKind.Group) {
        steps.push(cursor)
        cursor = child(parsed, item, 0u32)
        item = node(parsed, cursor)
    }
    if !item.kind.is(NodeKind.Name) { return none }
    let spelling = try name(context.source.bytes.as_slice(), parsed, item)
    let present(found) = context.resolve(body, spelling) else { return none }
    if let Binding.DirectCallbackParameter(_) | Binding.OptionalCellParameter(_, _) = found.binding { throw unsupported(item.span) }
    if context.format_parameter(found.binding) {
        throw CheckError(CheckPhase.Type, item.span, "a 'format' parameter can only be forwarded to another 'format' parameter or used as a method receiver")
    }
    let root = place_key(found.binding).or_panic()
    let read_only = if let present(ValueType.ReadProduct(_)) = found.scalar { true }
    else if root.parameter {
        let parameter = context.declarations[context.owner.module_index].functions[context.owner.index].parameters[root.index]
        if let DataType.ProductPlace(_) = parameter { false }
        else { parameter.is_read_place() || parameter.is_receiver_borrow() || context.owns_value(found.scalar) ||
            (if let DataType.ReadAtomicPointer(_) = parameter { true } else { false }) }
    } else if let present(ValueType.Product(id)) = found.scalar,
        context.declarations[id.module_index].constructors.contains_key(id.index) { false }
    else { context.owns_value(found.scalar) }
    var path = PlacePath(root, List<usize>())
    var target = found
    body.record(cursor, Fact(target.scalar, present(target.binding), none))
    while let present(step) = steps.pop() {
        let projection = node(parsed, step)
        if projection.kind.is(NodeKind.Group) {
            body.record(step, Fact(target.scalar, none, none))
            continue
        }
        if let present(ValueType.ReadByteProduct(_) | ValueType.RegionProduct(_, _) | ValueType.ExclusiveByteDescriptor(_, _)) = target.scalar {
            return none
        }
        let value = target.scalar
        let owner = match take value {
            present(ValueType.Product(owner)) => owner,
            present(ValueType.ReadProduct(owner)) => owner,
            _ => throw unsupported(projection.span)
        }
        let (index, value) = try product_field(context, owner, projection)
        if !enum_place, let ValueType.Enumeration(id) = value,
            !context.declarations[id.module_index].enumerations[id.index].copyable { throw unsupported(projection.span) }
        let member = index
        path.fields.push(member)
        let static_bytes = if let ValueType.StaticBytes = value { true } else { false }
        let binding = if (target.writable || read_only) &&
            (if let ValueType.Callable(_) | ValueType.Pointer(_) = value { true } else { false }) {
            Binding.LoadField(owner, index)
        } else if (target.writable || read_only || context.declarations[owner.module_index].constructors.contains_key(owner.index)) &&
            value.optional().is_none() && !value.is_text() &&
            !(read_only && static_bytes) {
            match value {
                ValueType.Product(_) | ValueType.Array(_) | ValueType.Outcome(_) => {},
                ValueType.Enumeration(_) => { if !enum_place || !read_only { throw unsupported(projection.span) } },
                ValueType.Concrete(scalar) => { if !scalar.has_scalar_storage() { throw unsupported(projection.span) } },
                _ => { throw unsupported(projection.span) }
            }
            Binding.ProjectPlace(owner, index)
        } else { Binding.Project(owner, index) }
        target = Local(present(value), binding, target.writable)
        body.record(step, Fact(target.scalar, present(target.binding), none))
    }
    present(CheckedPlace(take path, target, read_only))
}

fn field_value_base<region r>(read context: Context<region r>, read body: Body, base: SyntaxNode): bool throws CheckError {
    let parsed = read context.source.syntax
    var root = base
    while root.kind.is(NodeKind.Field) { root = node(parsed, child(parsed, root, 0u32)) }
    if !root.kind.is(NodeKind.Name) { return true }
    let spelling = try name(context.source.bytes.as_slice(), parsed, root)
    context.resolve(body, spelling).is_present()
}

fn enum_owner<region r>(read context: Context<region r>, read body: Body, owner: SyntaxNode,
    expected: EnumId? = none): EnumId? throws CheckError {
    let parsed = read context.source.syntax
    let (scope, identifier) = if owner.kind.is(NodeKind.Field) {
        (try module_target(context, body, node(parsed, child(parsed, owner, 0u32)), owner.span),
            node(parsed, child(parsed, owner, 1u32)))
    } else { (context.owner.module_index, owner) }
    try enum_type(context, scope, identifier, expected)
}

fn enum_type<region r>(read context: Context<region r>, scope: usize, identifier: SyntaxNode,
    expected: EnumId? = none): EnumId? throws CheckError {
    let spelling = try name(context.source.bytes.as_slice(), context.source.syntax, identifier)
    let declarations = read context.declarations[scope]
    let (target, visibility) = if let present(target) = declarations.type_names.get(spelling) {
        (present(*target), target.visibility(context.declarations))
    } else if let present(imported) = declarations.imports.get(spelling) {
        (imported.nominal, if imported.nominal_exported { ModuleVisibility.Public } else { ModuleVisibility.Private })
    } else { (none, ModuleVisibility.Private) }
    if let present(NominalType.Enumeration(id)) = target {
        if !visible_at(context.sources, scope, context.owner.module_index, visibility) {
            throw CheckError(CheckPhase.Name, identifier.span, "enum type is private")
        }
        if !context.declarations[id.module_index].enumerations[id.index].parameters.is_empty() {
            if let present(concrete) = expected,
                let present(application) = context.declarations[concrete.module_index].enumerations[concrete.index].application.as_view(),
                application.origin.is(id) {
                return present(concrete)
            }
            throw unsupported(identifier.span)
        }
        return present(id)
    }
    none
}

fn pattern_enum(value: ValueType?, span: Span): EnumId throws CheckError {
    let present(ValueType.Enumeration(owner)) = value else { throw unsupported(span) }
    owner
}

fn pattern_variant<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    owner: EnumId, bind_payload: bool = false, read_payload: bool = false): usize? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let item = node(parsed, id)
    if item.kind.is(NodeKind.PatternWildcard) { return none }
    if !item.kind.is(NodeKind.PatternVariant) { throw unsupported(item.span) }
    var path = List<SyntaxNode>()
    var delimiter = item.tokens.end
    for index in item.tokens.begin..item.tokens.end {
        let token = parsed.tokens[index as usize]
        if token.kind.is(Kind.Symbol) && read bytes[token.span.begin as usize..token.span.end as usize] == b"(" {
            delimiter = index
            break
        }
    }
    var position = item.children.begin
    while position < item.children.end {
        let component = node(parsed, parsed.children[position as usize])
        if component.tokens.begin >= delimiter { break }
        if let present(scope) = macro_reference_scope(context.source, component.span.begin), scope != context.owner.module_index {
            throw unsupported(component.span)
        }
        path.push(component)
        position += 1u32
    }
    let present(member) = path.pop() else { throw unsupported(item.span) }
    let present(identifier) = path.pop() else { throw unsupported(item.span) }
    let scope = if path.is_empty() { context.owner.module_index }
        else { try module_path_target(context, path.as_slice(), item.span) }
    let present(actual) = try enum_type(context, scope, identifier, present(owner)) else {
        throw CheckError(CheckPhase.Name, identifier.span, "unknown enum type in pattern")
    }
    let enumeration = read context.declarations[actual.module_index].enumerations[actual.index]
    let spelling = try name(bytes, parsed, member)
    let present(index) = enumeration.variant_indices.get(spelling) else {
        throw CheckError(CheckPhase.Name, member.span, "unknown enum variant")
    }
    if !actual.is(owner) {
        throw CheckError(CheckPhase.Type, item.span, "enum pattern does not match the scrutinee type")
    }
    let ordinal = *index
    let variant = read enumeration.variants[ordinal]
    let fields = read variant.types
    if fields.len() != (item.children.end - position) as usize {
        if fields.is_empty() { throw CheckError(CheckPhase.Type, item.span, "fieldless enum pattern cannot have payloads") }
        throw CheckError(CheckPhase.Type, item.span, "enum pattern has the wrong number of payload fields")
    }
    let binding = if fields.is_empty() && !read_payload && enumeration.copyable { Binding.PatternVariant(variant.discriminant_bits) } else {
        if !fields.is_empty() && !bind_payload && !read_payload { throw unsupported(item.span) }
        var bound = Set<List<u8>>()
        for index in 0usize..fields.len() {
            let child_id = parsed.children[position as usize + index]
            let subpattern = node(parsed, child_id)
            let ty = fields[index]
            let value = present(match ty {
                DataType.Product(product) => {
                    if read_payload && !context.declarations[product.module_index].products[product.index].copyable {
                        ValueType.ReadProduct(product)
                    } else { ValueType.Product(product) }
                },
                DataType.Enumeration(nested) => {
                    if !context.declarations[nested.module_index].enumerations[nested.index].copyable {
                        throw unsupported(subpattern.span)
                    }
                    ValueType.Enumeration(nested)
                },
                _ => ValueType.from_data(ty),
            })
            let slot = if subpattern.kind.is(NodeKind.PatternWildcard) { none } else {
                if !bind_payload || !subpattern.kind.is(NodeKind.Name) { throw unsupported(subpattern.span) }
                let spelling = try name(bytes, parsed, subpattern)
                if !bound.insert(spelling.as_slice().to_vec()) {
                    throw CheckError(CheckPhase.Name, subpattern.span, "duplicate enum payload binding")
                }
                let binding = Binding.Local(body.local_count)
                body.local_count += 1usize
                body.bind_local(take spelling, Local(value, binding, false))
                present(binding)
            }
            body.record(child_id, Fact(value, slot, none))
        }
        Binding.PayloadPattern(ordinal, position)
    }
    body.record(id, Fact(present(ValueType.Enumeration(owner)), present(binding), none))
    present(ordinal)
}

fn collect_tuple_pattern<region r>(read context: Context<region r>, id: NodeId, ty: TupleComponent,
    mut entries: List<(NodeId, TupleComponent)>, mut names: Set<List<u8>>): Unit throws CheckError {
    let parsed = read context.source.syntax
    let pattern = node(parsed, id)
    if pattern.kind.is(NodeKind.PatternWildcard) { return }
    if pattern.kind.is(NodeKind.Name) {
        let spelling = try name(context.source.bytes.as_slice(), parsed, pattern)
        if !names.insert(take spelling) {
            throw CheckError(CheckPhase.Name, pattern.span, "duplicate tuple pattern binding")
        }
        entries.push((id, ty))
        return
    }
    if !pattern.kind.is(NodeKind.PatternTuple) { throw unsupported(pattern.span) }
    let TupleComponent.Pointee(Pointee.Product(product)) = ty else {
        throw CheckError(CheckPhase.Type, pattern.span, "tuple pattern requires a tuple value")
    }
    let header = read context.declarations[product.module_index].products[product.index]
    if !header.members.kind.is(NodeKind.TypeTuple) {
        throw CheckError(CheckPhase.Type, pattern.span, "tuple pattern requires a tuple value")
    }
    let layout = read context.layouts[product.module_index][product.index]
    if !layout.value_eligible && !owned_product_value(context.declarations, context.layouts, product) {
        throw unsupported(pattern.span)
    }
    if (pattern.children.end - pattern.children.begin) as usize != layout.fields.len() {
        throw CheckError(CheckPhase.Type, pattern.span, "pattern length does not match")
    }
    entries.push((id, ty))
    for index in 0usize..layout.fields.len() {
        let element = child(parsed, pattern, index as u32)
        if node(parsed, element).kind.is(NodeKind.PatternWildcard) { continue }
        let value = match layout.fields[index].field_type {
            FieldType.Scalar(scalar) => TupleComponent.Pointee(Pointee.Scalar(scalar)),
            FieldType.Product(product) => TupleComponent.Pointee(Pointee.Product(product)),
            FieldType.Enumeration(enum_id) => TupleComponent.Pointee(Pointee.Enumeration(enum_id)),
            FieldType.Outcome(outcome) => TupleComponent.Outcome(outcome),
            _ => { throw unsupported(node(parsed, element).span) }
        }
        try collect_tuple_pattern(context, element, value, mut entries, mut names)
    }
}

fn bind_copy_tuple_pattern<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    product: ProductId): Unit throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    var entries = List<(NodeId, TupleComponent)>()
    var names = Set<List<u8>>()
    try collect_tuple_pattern(context, id, TupleComponent.Pointee(Pointee.Product(product)), mut entries, mut names)
    for (element, ty) in entries.as_slice() {
        let pattern = node(parsed, element)
        let value = present(ty.value_type())
        let binding = if pattern.kind.is(NodeKind.Name) {
            let slot = Binding.Local(body.local_count)
            body.local_count += 1usize
            body.bind_local(try name(bytes, parsed, pattern), Local(value, slot, false))
            slot
        } else { Binding.TuplePattern }
        body.record(element, Fact(value, present(binding), none))
    }
}

fn bind_variant_payload<region r>(read context: Context<region r>, mut body: Body, pattern: SyntaxNode,
    payload: DataType, tuple: bool = false): usize? throws CheckError {
    let parsed = read context.source.syntax
    let id = child(parsed, pattern, 1u32)
    let subpattern = node(parsed, id)
    if subpattern.kind.is(NodeKind.PatternWildcard) { return none }
    if tuple && subpattern.kind.is(NodeKind.PatternTuple) {
        if let DataType.ReadProductPlace(_) = payload { throw unsupported(subpattern.span) }
        let DataType.Product(product) = payload else {
            throw CheckError(CheckPhase.Type, subpattern.span, "tuple pattern requires a tuple value")
        }
        try bind_copy_tuple_pattern(context, mut body, id, product)
        return none
    }
    if !subpattern.kind.is(NodeKind.Name) { throw unsupported(subpattern.span) }
    let index = body.local_count
    body.local_count += 1usize
    body.bind_local(try name(context.source.bytes.as_slice(), parsed, subpattern),
        Local(present(ValueType.from_result(payload)), Binding.Local(index), false))
    present(index)
}

fn check_tagged_match<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    positive: DataType, negative: DataType?, reachable: bool, byte_view: bool, expected: ValueType?,
    source: usize? = none, returning: bool = false): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let (has_source, source_index) = match source {
        present(index) => (true, index),
        none => (false, 0usize)
    }
    var succeeded = false
    var failed = false
    var result: ValueType? = none
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm = node(parsed, parsed.children[position as usize])
        let id = child(parsed, arm, 0u32)
        let pattern = node(parsed, id)
        let arity = pattern.children.end - pattern.children.begin
        if arm.children.end - arm.children.begin != 2u32 || !pattern.kind.is(NodeKind.PatternVariant) ||
            arity == 0u32 { throw unsupported(pattern.span) }
        let tag = node(parsed, child(parsed, pattern, 0u32)).span
        let spelling = read bytes[tag.begin as usize..tag.end as usize]
        let alternate = if negative.is_present() {
            if arity != 2u32 || (spelling != b"success" && spelling != b"failure") { throw unsupported(pattern.span) }
            spelling == b"failure"
        } else { try optional_pattern(spelling, arity, pattern.span) }
        if (alternate && failed) || (!alternate && succeeded) {
            throw CheckError(CheckPhase.Type, arm.span, "unreachable match arm")
        }
        if alternate { failed = true } else { succeeded = true }
        let mark = body.shadows.len()
        let payload = if alternate { negative } else { present(positive) }
        let index = if let present(ty) = payload { try bind_variant_payload(context, mut body, pattern, ty, true) } else { none }
        if has_source, let present(index) = index {
            let origin = source_index
            let _ = body.cell_arm_sources.insert(index, origin)
        }
        body.record(id, Fact(none, present(Binding.TaggedPattern(alternate, index)), none))
        let branch = child(parsed, arm, 1u32)
        let value = try expression(context, mut body, branch, reachable, byte_view, false, expected)
        if let DataType.ReadProductPlace(_) = positive, let present(ValueType.ReadProduct(_)) = value {
            if !returning || !has_source {
                throw CheckError(CheckPhase.Feature, node(parsed, branch).span, "native optional cell payload borrows are scoped to the matching arm")
            }
            let origin = source_index
            try require_cell_result_source(parsed, body, branch, origin)
        }
        if has_source, let present(index) = index {
            let _ = body.cell_arm_sources.remove(index)
        }
        body.restore_scope(mark)
        result = try join_match(mut body, result, value, node(parsed, branch).span)
    }
    if !succeeded || !failed { throw CheckError(CheckPhase.Type, item.span, "nonexhaustive match") }
    result
}

fn optional_pattern(read spelling: [u8], arity: u32, span: Span): bool throws CheckError {
    if read spelling == b"present" && arity == 2u32 { false }
    else if read spelling == b"none" && arity == 1u32 { true }
    else { throw unsupported(span) }
}

fn join_view_types(left: ValueType, right: ValueType): ValueType? {
    if let ValueType.RegionProduct(id, a) = left, let ValueType.RegionProduct(found, b) = right, id.is(found) {
        if a.accepts(b) { return present(left) }
        if b.accepts(a) { return present(right) }
        if let (SliceBacking.Temporary(_), _) | (_, SliceBacking.Temporary(_)) = (a, b) { return none }
        return present(ValueType.RegionProduct(id, SliceBacking.Anonymous))
    }
    if left.is_text() && right.is_text() {
        let a = left.region_operand().or_panic()
        let b = right.region_operand().or_panic()
        if a.accepts(b) { return present(left) }
        if b.accepts(a) { return present(right) }
        return present(ValueType.BorrowedText)
    }
    if left.is_bytes() && right.is_bytes() && (left.is_byte_view() || right.is_byte_view()) {
        if let present(a) = left.byte_backing(), let present(b) = right.byte_backing() {
            if a.accepts(b) { return present(left) }
            if b.accepts(a) { return present(right) }
        }
        if let ValueType.ByteArray(_) = left { return present(right) }
        if let ValueType.ByteArray(_) = right { return present(left) }
        return present(ValueType.BorrowedBytes)
    }
    none
}

fn join_match(mut body: Body, result: ValueType?, branch: ValueType?, span: Span): ValueType? throws CheckError {
    let present(value) = branch else { return result }
    let present(previous) = result else { return branch }
    if body.integers.unify(previous, value) { return result }
    let joined = join_view_types(previous, value)
    if joined.is_present() { return joined }
    throw CheckError(CheckPhase.Type, span, "match arms must have the same result type")
}

fn check_match<region r>(read context: Context<region r>, mut body: Body, id: NodeId, item: SyntaxNode,
    reachable: bool, byte_view: bool, expected: ValueType?): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let scrutinee = child(parsed, item, 0u32)
    let source = node(parsed, scrutinee)
    let bytes = context.source.bytes.as_slice()
    let taking = if let present(token) = item.operation {
        let access = parsed.tokens[token as usize].span
        if read bytes[access.begin as usize..access.end as usize] != b"take" { throw unsupported(access) }
        true
    } else { false }
    if !taking, let present((storage, payload)) = try optional_cell_match(context, body, scrutinee) {
        let source = if let CellSource.Parameter(index) = storage { present(index) } else { none }
        let returning = if let present(tail) = body.cell_return_match { tail.index == id.index } else { false }
        if returning && source != context.declarations[context.owner.module_index].functions[context.owner.index].result_source {
            throw CheckError(CheckPhase.Region, item.span, "returned cell payload must come from the declared input source")
        }
        body.record(scrutinee, Fact(none, present(Binding.ReadOptionalCell(storage, payload)), none))
        return try check_tagged_match(context, mut body, item, DataType.ReadProductPlace(payload), none, reachable, byte_view,
            expected, source, returning)
    }
    let loan_mark = body.exclusive_loans.held.len()
    let read_payload = source.kind.is(NodeKind.Unary) && {
        let access = try operator_span(parsed, source)
        read bytes[access.begin as usize..access.end as usize] == b"read"
    }
    let input = if taking {
        let value = try take_owned_place(context, mut body, scrutinee, scrutinee, reachable, true)
        if value.is_present() { value } else { try expression(context, mut body, scrutinee, reachable) }
    } else if read_payload {
        let operand = child(parsed, source, 0u32)
        let present(place) = try checked_place(context, mut body, operand, true) else { throw unsupported(source.span) }
        if !place.read_only || !place.path.root.parameter || place.path.fields.is_empty() { throw unsupported(source.span) }
        let owner = try pattern_enum(place.target.scalar, source.span)
        let definition = read context.declarations[owner.module_index].enumerations[owner.index]
        if !definition.has_payloads || !definition.value_eligible { throw unsupported(source.span) }
        try body.check_unloaned(place.path.root, place.path.fields.as_slice(), source.span, reachable, LoanMode.Shared)
        if reachable { body.exclusive_loans.acquire(place.path, LoanMode.Shared) }
        body.record(scrutinee, Fact(place.target.scalar, present(Binding.ReadMatchPlace(operand)), none))
        place.target.scalar
    } else { try expression(context, mut body, scrutinee, reachable) }
    if let present(ValueType.Optional(payload)) = input {
        let owned = context.owns_value(input)
        if owned && !taking { throw CheckError(CheckPhase.Ownership, source.span, "matching an owned Optional requires take") }
        if taking && !owned { throw unsupported(source.span) }
        return try check_tagged_match(context, mut body, item, payload.value_type(), none, reachable, byte_view, expected)
    }
    if let present(ValueType.Outcome(outcome)) = input {
        let owned = context.owns_value(input)
        if owned && !taking {
            throw CheckError(CheckPhase.Ownership, source.span, "matching an owned Outcome requires take")
        }
        return try check_tagged_match(context, mut body, item, outcome.ok.value_type(), present(outcome.err.value_type()),
            reachable, byte_view, expected)
    }
    let owner = try pattern_enum(input, node(parsed, scrutinee).span)
    let owned_enum = !context.declarations[owner.module_index].enumerations[owner.index].copyable
    if taking && !owned_enum { throw unsupported(source.span) }
    var remaining = context.declarations[owner.module_index].enumerations[owner.index].variants.len()
    var cover = Set<usize>()
    var result: ValueType? = none
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm = node(parsed, parsed.children[position as usize])
        if arm.children.end - arm.children.begin != 2u32 {
            throw unsupported(node(parsed, child(parsed, arm, 1u32)).span)
        }
        let pattern = child(parsed, arm, 0u32)
        let alternatives = node(parsed, pattern)
        let is_or = alternatives.kind.is(NodeKind.PatternOr)
        let count = if is_or { alternatives.children.end - alternatives.children.begin } else { 1u32 }
        let before = remaining
        let scope = body.shadows.len()
        var redundant: Span? = none
        for index in 0u32..count {
            let id = if is_or { child(parsed, alternatives, index) } else { pattern }
            let variant = try pattern_variant(context, mut body, id, owner, !is_or, read_payload)
            let useful = remaining != 0usize && (if let present(ordinal) = variant { cover.insert(ordinal) } else { true })
            if useful {
                remaining = if variant.is_present() { remaining - 1usize } else { 0usize }
            } else if redundant.is_none() { redundant = present(node(parsed, id).span) }
        }
        if before == remaining {
            throw CheckError(CheckPhase.Type, arm.span, "unreachable match arm")
        }
        if let present(span) = redundant {
            throw CheckError(CheckPhase.Type, span, "unreachable or-pattern alternative")
        }
        let branch = child(parsed, arm, 1u32)
        let value = try expression(context, mut body, branch, reachable, byte_view, false, expected)
        if read_payload, let present(ValueType.ReadProduct(_)) = value {
            throw CheckError(CheckPhase.Ownership, node(parsed, branch).span, "a readonly match payload cannot escape its arm")
        }
        body.restore_scope(scope)
        result = try join_match(mut body, result, value, node(parsed, branch).span)
    }
    if remaining != 0usize {
        throw CheckError(CheckPhase.Type, item.span, "nonexhaustive match")
    }
    body.exclusive_loans.release_to(loan_mark)
    result
}

fn visible_nominal<region r>(read context: Context<region r>, scope: usize,
    read spelling: List<u8>, span: Span): NominalType? throws CheckError {
    let owner = read context.declarations[scope]
    let accessible = inside_module(context.sources, context.owner.module_index, scope)
    if let present(declared) = owner.type_names.get(spelling) {
        if !visible_at(context.sources, scope, context.owner.module_index, declared.visibility(context.declarations)) {
            throw CheckError(CheckPhase.Name, span, "type is private")
        }
        present(*declared)
    } else if let present(binding) = owner.imports.get(spelling) {
        if binding.nominal.is_present() && !accessible && !binding.nominal_exported {
            throw CheckError(CheckPhase.Name, span, "type import is private")
        }
        binding.nominal
    } else { none }
}

fn constructor_target<region r>(read context: Context<region r>, scope: usize,
    read spelling: List<u8>, span: Span): ProductId? throws CheckError {
    let owner = read context.declarations[scope]
    if owner.names.contains_key(spelling) || owner.constant_names.contains_key(spelling) { return none }
    if let present(binding) = owner.imports.get(spelling), binding.function.is_present() || binding.constant.is_present() { return none }
    let present(NominalType.Product(id)) = try visible_nominal(context, scope, spelling, span) else { return none }
    present(id)
}

fn generated_constructor<region r>(read context: Context<region r>, nominal: ProductId?, span: Span): ProductId? throws CheckError {
    if let present(target) = nominal {
        if context.declarations[target.module_index].constructors.contains_key(target.index) { throw unsupported(span) }
        var id = target
        let owner = read context.declarations[context.owner.module_index]
        if owner.interface_defaults.contains_key(context.owner.index) {
            let function = read owner.functions[context.owner.index]
            if !function.parameters.is_empty(), let DataType.Product(_) = function.parameters[0usize],
                let DataType.Product(result) = function.result,
                let present(application) = context.declarations[result.module_index].products[result.index].application.as_view(),
                application.origin.is(target) {
                id = result
            }
        }
        if !context.type_arguments.is_empty() {
            let header = read owner.function_headers[owner.parameter_owners[context.owner.index]]
            if let present(generic) = header.generics.as_view(),
                let present((origin, _)) = dependent_product_parts(generic.result), origin.is(target),
                let DataType.Product(result) = owner.functions[context.owner.index].result {
                id = result
            }
        }
        if has_byte_tail(context.layouts[id.module_index][id.index]) {
            throw CheckError(CheckPhase.Type, span, "cannot construct an unsized product by value")
        }
        let state = read context.layouts[id.module_index][id.index]
        if !state.value_eligible && state.region_field.is_none() &&
            !owned_product_value(context.declarations, context.layouts, id) { throw unsupported(span) }
        present(id)
    } else { none }
}

fn static_method_path<region r>(read context: Context<region r>, read body: Body, callee: SyntaxNode): FunctionDeclaration? throws CheckError {
    if !callee.kind.is(NodeKind.Field) { return none }
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let base = node(parsed, child(parsed, callee, 0u32))
    if try field_value_base(context, body, base) { return none }
    let (scope, owner) = if base.kind.is(NodeKind.Field) {
        (try module_target(context, body, node(parsed, child(parsed, base, 0u32)), base.span),
            node(parsed, child(parsed, base, 1u32)))
    } else { (context.owner.module_index, base) }
    try static_method_declaration(context, scope, try name(bytes, parsed, owner), owner.span,
        node(parsed, child(parsed, callee, 1u32)))
}

fn static_method_declaration<region r>(read context: Context<region r>, scope: usize, read spelling: List<u8>,
    span: Span, member: SyntaxNode): FunctionDeclaration? throws CheckError {
    if (try constant_target(context, scope, spelling, span)).is_present() { return none }
    let present(NominalType.Product(product)) = try visible_nominal(context, scope, spelling, span) else { return none }
    try inherent_method_declaration(context, InherentOwner.Product(product), member, false)
}

extend InherentOwner {
    fn identity(): (usize, bool, usize) {
        match self {
            InherentOwner.Product(id) => (id.module_index, false, id.index),
            InherentOwner.Enumeration(id) => (id.module_index, true, id.index)
        }
    }
}

fn inherent_method_declaration<region r>(read context: Context<region r>, owner: InherentOwner,
    member: SyntaxNode, instance: bool): FunctionDeclaration? throws CheckError {
    try visible_inherent_method(context.sources, context.declarations, context.owner.module_index, owner, member, instance)
}

fn visible_inherent_method(read sources: List<SourceModule>, read declarations: List<Declarations>,
    from: usize, owner: InherentOwner, member: SyntaxNode, instance: bool): FunctionDeclaration? throws CheckError {
    let source = source_file(sources, from)
    let (module_index, enumeration, index) = owner.identity()
    let key = (enumeration, index, try name(source.bytes.as_slice(), source.syntax, member))
    let present(method) = declarations[module_index].inherent_methods.get(key) else { return none }
    let header = read declarations[method.module_index].function_headers[method.index]
    if header.method_receiver.is_present() != instance { return none }
    if !visible_at(sources, method.module_index, from, header.visibility) {
        throw CheckError(CheckPhase.Name, member.span,
            if instance { "inherent instance method is private" } else { "inherent static method is private" })
    }
    present(*method)
}

fn inherent_instance_target<region r>(read context: Context<region r>, owner: InherentOwner,
    member: SyntaxNode): FunctionId? throws CheckError {
    let present(method) = try inherent_method_declaration(context, owner, member, true) else { return none }
    let present(index) = context.declarations[method.module_index].definition_ids[method.index] else { throw unsupported(member.span) }
    present(FunctionId(method.module_index, index))
}

extend Body {
    mut fn restore_scope(mark: usize): Unit {
        while self.shadows.len() > mark {
            let shadow = self.shadows.pop().or_panic()
            self.visible[shadow.symbol] = shadow.previous
        }
    }

    mut fn bind_local(take identifier: List<u8>, entry: Local): Unit {
        let symbol = if let present(slot) = self.symbols.get(identifier) { *slot } else {
            let _ = self.symbols.insert(take identifier, self.visible.len())
            self.visible.push(0usize)
            self.visible.len() - 1usize
        }
        self.shadows.push(Shadow(symbol, self.visible[symbol]))
        self.bindings.push(entry)
        self.visible[symbol] = self.bindings.len()
    }
}

pub fn loop_label(read parsed: Parsed, item: SyntaxNode): NodeId? {
    if item.children.begin == item.children.end { return none }
    let first = child(parsed, item, 0)
    if node(parsed, first).kind.is(NodeKind.Label) { present(first) } else { none }
}

fn loop_target(read source: SourceFile, read loops: List<LoopScope>, item: SyntaxNode,
    label_node: NodeId?): usize throws CheckError {
    if let present(label_id) = label_node {
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let spelling = try name(bytes, parsed, node(parsed, child(parsed, node(parsed, label_id), 0)))
        var index = loops.len()
        while index > 0usize {
            index -= 1usize
            if let present(candidate) = loops[index].label_node {
                let identifier = node(parsed, child(parsed, node(parsed, candidate), 0))
                let target = try name(bytes, parsed, identifier)
                if target.as_slice() == spelling.as_slice() { return index }
            }
        }
        throw CheckError(CheckPhase.Name, item.span, "unknown loop label")
    }
    if loops.is_empty() { throw CheckError(CheckPhase.Type, item.span, "loop control outside a loop") }
    loops.len() - 1usize
}

pub fn literal_condition(read source: SourceFile, id: NodeId): bool? {
    let parsed = read source.syntax
    var item = node(parsed, id)
    if item.kind.is(NodeKind.Conditions) {
        var all_true = true
        for index in item.children.begin..item.children.end {
            let value = literal_condition(source, parsed.children[index as usize])
            if let present(literal) = value {
                if !literal { return present(false) }
            } else { all_true = false }
        }
        return if all_true { present(true) } else { none }
    }
    while item.kind.is(NodeKind.Group) { item = node(parsed, child(parsed, item, 0)) }
    if !item.kind.is(NodeKind.Boolean) { return none }
    present(source.bytes[item.span.begin as usize] == b't')
}

fn pointer_method<region r>(read context: Context<region r>, read body: Body, callee: SyntaxNode,
    path: SyntaxNode): Binding? throws CheckError {
    let parsed = read context.source.syntax
    if !path.kind.is(NodeKind.Field) { return none }
    let span = node(parsed, child(parsed, path, 1u32)).span
    let spelling = read context.source.bytes.as_slice()[span.begin as usize..span.end as usize]
    let generic = callee.kind.is(NodeKind.GenericApply)
    let method = if generic && spelling == b"cast" { Binding.PointerCast }
        else if !generic && spelling == b"add" { Binding.PointerAdd }
        else if !generic && spelling == b"read_unaligned" { Binding.PointerReadUnaligned }
        else { return none }
    if try field_value_base(context, body, node(parsed, child(parsed, path, 0u32))) { present(method) }
    else { none }
}

fn check_pointer_method<region r>(read context: Context<region r>, mut body: Body,
    method: Binding, callee: SyntaxNode, path: SyntaxNode, arguments: SyntaxNode,
    base: ValueType?, reachable: bool): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let count = arguments.children.end - arguments.children.begin
    let adds = if let Binding.PointerAdd = method { true } else { false }
    let casts = if let Binding.PointerCast = method { true } else { false }
    if count != (if adds { 1u32 } else { 0u32 }) {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    let pointer = if let present(value) = base {
        let ValueType.Pointer(pointer) = value else { throw unsupported(path.span) }
        if !casts {
            let present(scalar) = pointer.scalar() else { throw unsupported(path.span) }
            if !scalar.has_scalar_storage() { throw unsupported(path.span) }
        }
        present(pointer)
    } else { none }
    if !casts && !body.unsafe_context {
        throw CheckError(CheckPhase.Unsafe, path.span, "operation requires an unsafe block or unsafe function")
    }
    if adds {
        let index = child(parsed, arguments, 0u32)
        let offset = try expression(context, mut body, index, reachable && base.is_present())
        try require_type(mut body, offset, ValueType.Concrete(Scalar.Usize), node(parsed, index).span)
        if offset.is_none() { return none }
    }
    let target = if casts {
        let types = node(parsed, child(parsed, callee, 1u32))
        if types.children.end - types.children.begin != 1u32 {
            throw CheckError(CheckPhase.Type, callee.span, "pointer cast requires exactly one type argument")
        }
        let argument = node(parsed, child(parsed, types, 0u32))
        if !argument.kind.is(NodeKind.TypeArgument) || argument.operation.is_present() ||
            argument.children.end - argument.children.begin != 1u32 {
            throw unsupported(argument.span)
        }
        let scalar = try scalar_type(context.source.bytes.as_slice(), node(parsed, child(parsed, argument, 0u32)))
        if !scalar.has_scalar_storage() { throw unsupported(argument.span) }
        present(scalar)
    } else { none }
    let present(pointer) = pointer else { return none }
    if let present(scalar) = target { present(ValueType.Pointer(mettle_types.ThinPointer(pointer.access, Pointee.Scalar(scalar)))) }
    else if adds { base }
    else { present(ValueType.Concrete(pointer.scalar().or_panic())) }
}

fn loan_place(mut body: Body, read found: CheckedPlace, id: NodeId, operand: NodeId,
    span: Span, reachable: bool, mode: LoanMode, address: bool = true): Unit throws CheckError {
    let read_only = if let LoanMode.Shared = mode { true } else { false }
    if !read_only && !found.target.writable {
        if found.read_only { throw CheckError(CheckPhase.Ownership, span, "selected mutable receiver is behind a read view") }
        throw CheckError(CheckPhase.Ownership, span, "mut view requires a mutable place")
    }
    let root = found.path.root
    try body.check_unloaned(root, found.path.fields.as_slice(), span, reachable, mode)
    if !address {
        if reachable { body.exclusive_loans.acquire(found.path, mode) }
        return
    }
    if !root.parameter {
        if !found.read_only && !body.receiver_loan_locals.contains(root.index) {
            let _ = body.addressed_locals.insert(root.index)
        }
    }
    else if read_only && !found.target.writable && !found.read_only { let _ = body.addressed_parameters.insert(root.index) }
    let argument = match found.target.binding {
        Binding.Local(index) => MutArgument.Local(index, span),
        Binding.Parameter(index) => MutArgument.Parameter(index),
        Binding.ProjectPlace(_, _) | Binding.Project(_, _) => MutArgument.Projected(operand),
        _ => { throw unsupported(span) }
    }
    if reachable { body.exclusive_loans.acquire(found.path, mode) }
    let _ = body.mutable_arguments.insert(id.index, argument)
}

fn ungroup(read parsed: Parsed, id: NodeId): NodeId {
    var cursor = id
    while node(parsed, cursor).kind.is(NodeKind.Group) { cursor = child(parsed, node(parsed, cursor), 0u32) }
    cursor
}

fn cell_payload<region r>(read context: Context<region r>, owner: usize, id: NodeId): ProductId throws CheckError {
    let annotation = node(source_file(context.sources, owner).syntax, id)
    let mounts = read context.package_mounts[context.sources[owner].package_index]
    let DataType.Product(payload) = try signature_type(context.sources, context.declarations, context.layouts,
        mounts, context.libraries, owner, annotation, true, false, false, true) else { throw unsupported(annotation.span) }
    if context.declarations[payload.module_index].products[payload.index].copyable { throw unsupported(annotation.span) }
    payload
}

fn optional_cell_source<region r>(read context: Context<region r>, read body: Body, item: SyntaxNode): (CellSource, ProductId)? throws CheckError {
    if !item.kind.is(NodeKind.Name) { return none }
    let identifier = try name(context.source.bytes.as_slice(), context.source.syntax, item)
    let owner = context.owner.module_index
    if let present(found) = context.resolve(body, identifier) {
        if let Binding.OptionalCellParameter(index, payload) = found.binding {
            return present((CellSource.Parameter(index), payload))
        }
        return none
    }
    let present(index) = try constant_target(context, owner, identifier, item.span) else { return none }
    let declaration = context.constants[index]
    let ConstantType.StaticOptionalCell(payload, storage) = declaration.ty else { return none }
    present((CellSource.Static(storage), try cell_payload(context, declaration.module_index, payload)))
}

fn optional_cell_access(read source: SourceFile, id: NodeId): (SyntaxNode, SyntaxNode)? throws CheckError {
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let deref = node(parsed, ungroup(parsed, id))
    if !deref.kind.is(NodeKind.Unary) { return none }
    let op = try operator_span(parsed, deref)
    if read bytes[op.begin as usize..op.end as usize] != b"*" { return none }
    let call = node(parsed, ungroup(parsed, child(parsed, deref, 0u32)))
    if !call.kind.is(NodeKind.Call) { return none }
    let callee = node(parsed, child(parsed, call, 0u32))
    if !callee.kind.is(NodeKind.Field) { return none }
    let receiver_node = node(parsed, ungroup(parsed, child(parsed, callee, 0u32)))
    if !receiver_node.kind.is(NodeKind.Name) { return none }
    let member = try name(bytes, parsed, node(parsed, child(parsed, callee, 1u32)))
    if member.as_slice() != b"get" { return none }
    let arguments = node(parsed, child(parsed, call, 1u32))
    present((receiver_node, arguments))
}

fn validate_cell_access(span: Span, arguments: SyntaxNode, unsafe_context: bool): Unit throws CheckError {
    try require_call_safety(true, unsafe_context, span)
    if arguments.children.begin != arguments.children.end {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
}

fn optional_cell_deref<region r>(read context: Context<region r>, read body: Body, id: NodeId,
    unsafe_context: bool): (CellSource, ProductId)? throws CheckError {
    let present((base, arguments)) = try optional_cell_access(context.source, id) else { return none }
    let present(place) = try optional_cell_source(context, body, base) else { return none }
    let parsed = read context.source.syntax
    try validate_cell_access(node(parsed, ungroup(parsed, id)).span, arguments, unsafe_context)
    present(place)
}

fn optional_cell_read(read source: SourceFile, id: NodeId, unsafe_access: bool): (NodeId, bool, bool)? throws CheckError {
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var expression = node(parsed, ungroup(parsed, id))
    var unsafe_context = unsafe_access
    var discarded = false
    if expression.kind.is(NodeKind.Unsafe) {
        let block = node(parsed, child(parsed, expression, 0u32))
        if block.children.end - block.children.begin != 1u32 { return none }
        let statement = child(parsed, block, 0u32)
        discarded = node(parsed, statement).semicolon
        expression = node(parsed, ungroup(parsed, statement))
        unsafe_context = true
    }
    if !expression.kind.is(NodeKind.Unary) { return none }
    let operator = try operator_span(parsed, expression)
    if read bytes[operator.begin as usize..operator.end as usize] != b"read" { return none }
    present((child(parsed, expression, 0u32), unsafe_context, discarded))
}

fn optional_cell_match<region r>(read context: Context<region r>, read body: Body,
    id: NodeId): (CellSource, ProductId)? throws CheckError {
    let present((operand, unsafe_context, discarded)) = try optional_cell_read(context.source, id, body.unsafe_context) else {
        return none
    }
    let result = try optional_cell_deref(context, body, operand, unsafe_context)
    if discarded && result.is_present() {
        throw CheckError(CheckPhase.Type, node(context.source.syntax, id).span, "optional patterns require an optional scrutinee")
    }
    result
}

fn place_is_borrowed<region r>(read context: Context<region r>, read body: Body,
    id: NodeId, read place: CheckedPlace): bool throws CheckError {
    if place.path.root.parameter {
        let parameter = context.declarations[context.owner.module_index].functions[context.owner.index].parameters[place.path.root.index]
        return parameter.stored_type().is_present()
    }
    let parsed = read context.source.syntax
    var cursor = id
    while node(parsed, cursor).kind.is(NodeKind.Field) || node(parsed, cursor).kind.is(NodeKind.Group) {
        cursor = child(parsed, node(parsed, cursor), 0u32)
    }
    if node(parsed, cursor).kind.is(NodeKind.Name),
        let present(entry) = context.resolve(body, try name(context.source.bytes.as_slice(), parsed, node(parsed, cursor))),
        let present(ValueType.ReadProduct(_)) = entry.scalar { return true }
    false
}

fn owned_tuple_field_place<region r>(read context: Context<region r>, read body: Body,
    id: NodeId, read place: CheckedPlace): usize? throws CheckError {
    if place.path.fields.len() != 1usize { return none }
    let parsed = read context.source.syntax
    let item = node(parsed, ungroup(parsed, id))
    if !item.kind.is(NodeKind.Field) { return none }
    let base = node(parsed, ungroup(parsed, child(parsed, item, 0u32)))
    if !base.kind.is(NodeKind.Name) { return none }
    let spelling = try name(context.source.bytes.as_slice(), parsed, base)
    let present(entry) = context.resolve(body, spelling) else { return none }
    let present(ValueType.Product(product)) = entry.scalar else { return none }
    let header = read context.declarations[product.module_index].products[product.index]
    if !header.members.kind.is(NodeKind.TypeTuple) || header.copyable { return none }
    present(place.path.fields[0usize])
}

fn take_owned_place<region r>(read context: Context<region r>, mut body: Body,
    operand: NodeId, result: NodeId, reachable: bool, track_initialization: bool = false): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let source = node(parsed, ungroup(parsed, operand))
    if body.required_constant || (!source.kind.is(NodeKind.Name) && !source.kind.is(NodeKind.Field)) { return none }
    let present(place) = try checked_place(context, mut body, operand) else {
        if source.kind.is(NodeKind.Name) {
            let spelling = try name(context.source.bytes.as_slice(), parsed, source)
            if let present(index) = try constant_target(context, context.owner.module_index, spelling, source.span),
                let ConstantType.StaticAtomic(_, _) | ConstantType.StaticOptionalCell(_, _) = context.constants[index].ty {
                throw CheckError(CheckPhase.Ownership, source.span, "cannot move out of static storage")
            }
        }
        return none
    }
    if source.kind.is(NodeKind.Field) {
        let present(member) = try owned_tuple_field_place(context, body, operand, place) else { return none }
        let owned = context.owns_value(place.target.scalar)
        if !owned {
            let present(ValueType.Outcome(_)) = place.target.scalar else { return none }
        }
        let key = place.path.root
        if try place_is_borrowed(context, body, operand, place) {
            throw CheckError(CheckPhase.Ownership, source.span, "cannot move from a borrowed place")
        }
        let _ = body.taken_places.insert((key.parameter, key.index))
        try body.check_unloaned(key, place.path.fields.as_slice(), source.span, reachable, LoanMode.Exclusive)
        body.record(result, Fact(place.target.scalar, present(Binding.TakeTupleField(key.parameter, key.index, member)), none))
        return place.target.scalar
    }
    if let present(ValueType.AtomicPlace(_)) = place.target.scalar {
        throw CheckError(CheckPhase.Ownership, source.span, "cannot move out of borrowed atomic storage")
    }
    if let present(ValueType.ReadProduct(_)) = place.target.scalar {
        throw CheckError(CheckPhase.Ownership, source.span, "cannot move from a borrowed place")
    }
    if let present(ValueType.Product(id)) = place.target.scalar,
        context.declarations[id.module_index].constructors.contains_key(id.index) { throw unsupported(source.span) }
    let key = place.path.root
    let owned = context.owns_value(place.target.scalar)
    if owned {
        if key.parameter {
            let parameter = context.declarations[context.owner.module_index].functions[context.owner.index].parameters[key.index]
            if parameter.stored_type().is_present() {
                throw CheckError(CheckPhase.Ownership, source.span, "cannot move from a borrowed place")
            }
        }
    } else {
        let present(ValueType.Outcome(_)) = place.target.scalar else { return none }
        if place.read_only {
            throw CheckError(CheckPhase.Ownership, source.span, "cannot move from a readonly place")
        }
    }
    if track_initialization || !owned {
        let _ = body.taken_places.insert((key.parameter, key.index))
    }
    try body.check_unloaned(key, place.path.fields.as_slice(), source.span, reachable, LoanMode.Exclusive)
    body.record(result, Fact(place.target.scalar, present(Binding.TakeOwned(key.parameter, key.index)), none))
    place.target.scalar
}

fn checked_fact(read body: Body, id: NodeId): Fact? {
    let index = id.index as usize - body.first
    body.expressions[index]
}

fn consuming_operand<region r>(read context: Context<region r>, mut body: Body, operand: NodeId,
    reachable: bool, expected: ValueType?): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let item = node(parsed, ungroup(parsed, operand))
    if item.kind.is(NodeKind.Name),
        let present(place) = context.resolve(body, try name(context.source.bytes.as_slice(), parsed, item)),
        context.owns_value(place.scalar) {
        return try take_owned_place(context, mut body, operand, operand, reachable, true)
    }
    try expression(context, mut body, operand, reachable, false, false, expected)
}

fn receiver_loan_initializer(read bytes: [u8], read parsed: Parsed, statement: SyntaxNode): NodeId? throws CheckError {
    if !statement.kind.is(NodeKind.Binding) || statement.children.end - statement.children.begin != 2u32 ||
        !node(parsed, child(parsed, statement, 0u32)).kind.is(NodeKind.Name) { return none }
    let operand = ungroup(parsed, child(parsed, statement, 1u32))
    let call = node(parsed, operand)
    if !call.kind.is(NodeKind.Call) || !node(parsed, child(parsed, call, 0u32)).kind.is(NodeKind.Projection) { return none }
    let operator = try operator_span(parsed, statement)
    if read bytes[operator.begin as usize..operator.end as usize] == b"var" { present(operand) } else { none }
}

fn receiver_loan_uses(read bytes: [u8], read parsed: Parsed, block: SyntaxNode): Map<List<u8>, u32> {
    var uses = Map<List<u8>, u32>()
    var first = child(parsed, block, 0u32)
    while node(parsed, first).children.begin != node(parsed, first).children.end {
        first = child(parsed, node(parsed, first), 0u32)
    }
    var begin = first.index
    for position in block.children.begin..block.children.end {
        let statement = parsed.children[position as usize].index
        for index in begin..(statement + 1u32) {
            let item = parsed.nodes[index as usize]
            if !item.kind.is(NodeKind.Name) { continue }
            let present(identifier) = parsed.tokens[item.tokens.begin as usize].identifier(bytes) else { continue }
            let last = statement
            let _ = uses.insert(take identifier, last)
        }
        begin = statement + 1u32
    }
    take uses
}

extend Body {
    mut fn expire_receiver_loan_at(end: u32): Unit {
        let slot = self.exclusive_loans.held.len() - 1usize
        let present(expiring) = self.receiver_loan_expirations.get_mut(end) else {
            let _ = self.receiver_loan_expirations.insert(end, alloc.vec.from_array([slot]))
            return
        }
        expiring.push(slot)
    }
}

fn cell_result_match(read parsed: Parsed, id: NodeId): NodeId? {
    var cursor = id
    loop {
        let item = node(parsed, cursor)
        if item.semicolon { return none }
        if item.kind.is(NodeKind.Match) { return present(cursor) }
        if item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.Unsafe) {
            cursor = child(parsed, item, 0u32)
        } else if item.kind.is(NodeKind.Block) && item.children.begin != item.children.end {
            cursor = parsed.children[(item.children.end - 1u32) as usize]
        } else { return none }
    }
}

fn require_cell_result_source(read parsed: Parsed, read body: Body, id: NodeId, source: usize): Unit throws CheckError {
    var cursor = id
    loop {
        let item = node(parsed, cursor)
        if item.kind.is(NodeKind.Match), let present(tail) = body.cell_return_match, tail.index == cursor.index,
            let present(scrutinee) = checked_fact(body, child(parsed, item, 0u32)),
            let present(Binding.ReadOptionalCell(CellSource.Parameter(index), _)) = scrutinee.binding, index == source {
            return
        }
        if let present(fact) = checked_fact(body, cursor) {
            if let present(Binding.Local(index)) = fact.binding,
                let present(origin) = body.cell_arm_sources.get(index), *origin == source { return }
            if let present(Binding.BorrowReceiver(operand)) = fact.binding {
                cursor = operand
                continue
            }
        }
        if item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.Unsafe) {
            cursor = child(parsed, item, 0u32)
        } else if item.kind.is(NodeKind.Block) && item.children.begin != item.children.end {
            cursor = parsed.children[(item.children.end - 1u32) as usize]
        } else { break }
    }
    throw CheckError(CheckPhase.Region, node(parsed, id).span, "returned cell payload must come from the declared input source")
}

fn require_byte_result_source<region r>(read context: Context<region r>, read body: Body, id: NodeId,
    source: usize?): Unit throws CheckError {
    let parsed = read context.source.syntax
    let from_self = source.is_none()
    let expected = source.or(0usize)
    var cursor = id
    loop {
        let item = node(parsed, cursor)
        if let present(fact) = checked_fact(body, cursor) {
            match fact.binding {
                present(Binding.ByteReborrow(_, _, source)) => {
                    if !from_self && source == present(expected) { return }
                    break
                },
                present(Binding.BorrowReceiver(operand)) => {
                    if !from_self { break }
                    cursor = operand
                    continue
                },
                present(Binding.Function(target)) => {
                    if !from_self { break }
                    let signature = read context.declarations[target.module_index].functions[target.index]
                    if let present(source) = signature.result_source {
                        let arguments = node(parsed, child(parsed, item, 1u32))
                        cursor = child(parsed, arguments, source as u32)
                    } else if signature.result.is(DataType.BorrowedBytes) {
                        let callee = node(parsed, child(parsed, item, 0u32))
                        if !callee.kind.is(NodeKind.Field) { break }
                        cursor = child(parsed, callee, 0u32)
                    } else { break }
                    continue
                },
                present(Binding.Project(_, _)) | present(Binding.SliceRange(_, _, _)) => {
                    if !from_self { break }
                    cursor = child(parsed, item, 0u32)
                    continue
                },
                present(Binding.Parameter(index)) => {
                    if from_self && index == expected { return }
                    break
                },
                _ => {}
            }
        }
        if item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.Unsafe) {
            cursor = child(parsed, item, 0u32)
        } else if item.kind.is(NodeKind.Block) && item.children.begin != item.children.end {
            cursor = parsed.children[(item.children.end - 1u32) as usize]
        } else if from_self && item.kind.is(NodeKind.Unary) {
            cursor = child(parsed, item, 0u32)
        } else { break }
    }
    if from_self {
        throw CheckError(CheckPhase.Ownership, node(parsed, cursor).span, "returned byte view must come from the receiver")
    }
    throw CheckError(CheckPhase.Region, node(parsed, cursor).span, "returned byte-tail view must come from the declared source")
}

fn byte_input_source(read bytes: [u8], read parsed: Parsed, read body: Body, id: NodeId): usize? throws CheckError {
    var cursor = id
    loop {
        let item = node(parsed, cursor)
        if item.kind.is(NodeKind.Group) {
            cursor = child(parsed, item, 0u32)
            continue
        }
        if item.kind.is(NodeKind.Unary) {
            let access = try operator_span(parsed, item)
            if read bytes[access.begin as usize..access.end as usize] != b"read" { return none }
            cursor = child(parsed, item, 0u32)
            continue
        }
        let present(fact) = checked_fact(body, cursor) else { return none }
        match fact.binding {
            present(Binding.Parameter(index)) => { return present(index) },
            present(Binding.SliceRange(_, _, _)) => { cursor = child(parsed, item, 0u32) },
            _ => { return none }
        }
    }
}

fn byte_pointer_intrinsic<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    callee: SyntaxNode, path: SyntaxNode, arguments: SyntaxNode, reachable: bool): bool throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let scope = macro_reference_scope(context.source, path.span.begin)
    let from_view = callee.kind.is(NodeKind.Field) && (try intrinsic_path(context, body, path, b"from_ref", scope, b"ptr"))
    let transmute = callee.kind.is(NodeKind.GenericApply) && (try intrinsic_path(context, body, path, b"transmute", scope, b"mem"))
    if !from_view && !transmute { return false }
    if transmute && !body.unsafe_context {
        throw CheckError(CheckPhase.Unsafe, path.span, "operation requires an unsafe block or unsafe function")
    }
    if arguments.children.end - arguments.children.begin != 1u32 {
        throw CheckError(CheckPhase.Type, arguments.span, "primitive operation requires exactly one operand")
    }
    let operand = child(parsed, arguments, 0u32)
    if from_view {
        let value = try expression(context, mut body, operand, reachable, true)
        let origin = try byte_input_source(bytes, parsed, body, operand)
        if let present(actual) = value {
            if !actual.is_byte_view() {
                throw unsupported(node(parsed, operand).span)
            }
        }
        let result = if value.is_present() { present(ValueType.RawBytePointer(none, origin)) } else { none }
        body.record(id, Fact(result, present(Binding.ByteFromRef(operand)), none))
    } else {
        let types = node(parsed, child(parsed, callee, 1u32))
        if types.children.end - types.children.begin != 1u32 { throw unsupported(types.span) }
        let pointer = try generic_type_argument(parsed, child(parsed, types, 0u32))
        if pointer.kind.is(NodeKind.TypeName) {
            let Pointee.Product(product) = try product_pointee(context.sources, context.declarations, context.mounts,
                context.libraries, context.owner.module_index, none, pointer) else { throw unsupported(pointer.span) }
            let parts = read context.layouts[product.module_index][product.index]
            if !parts.value_eligible || parts.fields.len() != 2usize { throw unsupported(pointer.span) }
            let FieldType.ThinPointer(PointerAccess.Read, Pointee.Scalar(Scalar.U8)) = parts.fields[0usize].field_type else {
                throw unsupported(pointer.span)
            }
            let FieldType.Scalar(Scalar.Usize) = parts.fields[1usize].field_type else { throw unsupported(pointer.span) }
            let value = try expression(context, mut body, operand, reachable)
            let result = match value {
                present(ValueType.RawBytePointer(none, _)) => present(ValueType.Product(product)),
                none => none,
                _ => { throw unsupported(node(parsed, operand).span) }
            }
            body.record(id, Fact(result, present(Binding.ByteParts(operand, product)), none))
            return true
        }
        if !pointer.kind.is(NodeKind.TypePointer) || pointer.children.end - pointer.children.begin != 1u32 {
            throw unsupported(pointer.span)
        }
        let access = try operator_span(parsed, pointer)
        if read bytes[access.begin as usize..access.end as usize] != b"read" { throw unsupported(access) }
        let inner = node(parsed, child(parsed, pointer, 0u32))
        let Pointee.Product(product) = try product_pointee(context.sources, context.declarations, context.mounts,
            context.libraries, context.owner.module_index, none, inner) else { throw unsupported(inner.span) }
        if !has_byte_tail(context.layouts[product.module_index][product.index]) { throw unsupported(inner.span) }
        let value = try expression(context, mut body, operand, reachable)
        let result = match value {
            present(ValueType.RawBytePointer(none, origin)) => present(ValueType.RawBytePointer(present(product), origin)),
            present(ValueType.Pointer(_)) => {
                throw CheckError(CheckPhase.Type, pointer.span, "thin pointer cannot supply byte-tail metadata")
            },
            none => none,
            _ => { throw unsupported(node(parsed, operand).span) }
        }
        body.record(id, Fact(result, present(Binding.ByteTransmute(operand, product)), none))
    }
    true
}

fn format_argument<region r>(read context: Context<region r>, mut body: Body,
    argument: NodeId, expected: DataType): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    var cursor = argument
    var wrappers = List<NodeId>()
    while true {
        let item = node(parsed, cursor)
        if !(item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.Block)) ||
            item.children.end - item.children.begin != 1u32 { break }
        let inner = child(parsed, item, 0u32)
        if item.kind.is(NodeKind.Block) && node(parsed, inner).semicolon { break }
        wrappers.push(cursor)
        cursor = inner
    }
    let item = node(parsed, cursor)
    if item.kind.is(NodeKind.Name) {
        let spelling = try name(context.source.bytes.as_slice(), parsed, item)
        if let present(found) = context.resolve(body, spelling), context.format_parameter(found.binding) {
            body.record(cursor, Fact(found.scalar, present(found.binding), none))
            for wrapper in wrappers.as_slice() { body.record(wrapper, Fact(found.scalar, none, none)) }
            return found.scalar
        }
    }
    if item.kind.is(NodeKind.Interpolation) {
        for index in item.children.begin..item.children.end {
            let part = node(parsed, parsed.children[index as usize])
            if !part.kind.is(NodeKind.FormatPiece) {
                throw CheckError(CheckPhase.Feature, part.span, "native f-string holes require core.fmt.Hole specialization")
            }
        }
        let DataType.RegionProduct(message, _) = expected else { throw unsupported(item.span) }
        let scope = message.module_index
        let declaration = try function_target(context, scope, b"literal".to_vec(), item.span)
        if declaration.module_index != scope { throw unsupported(item.span) }
        let functions = read context.declarations[scope]
        let present(index) = functions.definition_ids[declaration.index] else { throw unsupported(item.span) }
        let literal = read functions.functions[index]
        if !literal.exported || !literal.unsafe_call || literal.error.is_present() || literal.track_caller ||
            literal.parameters.len() != 1usize || !literal.parameters[0usize].is(DataType.NamedText(0usize)) ||
            !literal.result.is(DataType.RegionProduct(message, SliceBacking.Parameter(0usize))) {
            throw unsupported(item.span)
        }
        let value = present(ValueType.RegionProduct(message, SliceBacking.Static))
        body.record(cursor, Fact(value, present(Binding.FormatLiteral(FunctionId(scope, index))), none))
        for wrapper in wrappers.as_slice() { body.record(wrapper, Fact(value, none, none)) }
        return value
    }
    throw CheckError(CheckPhase.Feature, node(parsed, argument).span, "native format recipe construction is not supported yet")
}

fn readonly_array(read source: SourceFile, argument: NodeId): NodeId? throws CheckError {
    let parsed = read source.syntax
    var literal = ungroup(parsed, argument)
    let outer = node(parsed, literal)
    if outer.kind.is(NodeKind.Unary) {
        let op = try operator_span(parsed, outer)
        let spelling = read source.bytes.as_slice()[op.begin as usize..op.end as usize]
        if spelling == b"read" {
            literal = ungroup(parsed, child(parsed, outer, 0u32))
        }
    }
    if node(parsed, literal).kind.is(NodeKind.Array) { present(literal) } else { none }
}

fn place_argument<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    reachable: bool, read_only: bool, infer_read: bool = false, expected: ValueType? = none): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    var operand = ungroup(parsed, id)
    let outer = node(parsed, operand)
    var mode = if read_only { LoanMode.Shared } else { LoanMode.Exclusive }
    if outer.kind.is(NodeKind.Unary) {
        let operation = try operator_span(parsed, outer)
        let spelling = read bytes[operation.begin as usize..operation.end as usize]
        if spelling == b"read" || spelling == b"mut" {
            if spelling == b"read" && !read_only {
                throw CheckError(CheckPhase.Ownership, outer.span, "mut view requires a mutable place")
            }
            if spelling == b"mut" { mode = LoanMode.Exclusive }
            operand = ungroup(parsed, child(parsed, outer, 0u32))
        }
    }
    let place = node(parsed, operand)
    if let present(found) = try checked_place(context, mut body, operand) {
        let direct = infer_read && generic_direct_read(found.target.scalar)
        try loan_place(mut body, found, id, operand, place.span, reachable, mode, !direct)
        if direct { record_read_wrappers(mut body, parsed, id, operand, found.target.scalar) }
        return found.target.scalar
    }
    if !read_only && place.kind.is(NodeKind.Name) {
        let _ = try expression(context, mut body, operand, reachable)
        throw CheckError(CheckPhase.Ownership, place.span, "mut view requires a mutable place")
    }
    if !infer_read && (place.kind.is(NodeKind.Field) || place.kind.is(NodeKind.Index)) {
        throw unsupported(place.span)
    }
    let projecting = if let LoanMode.Shared = mode { true } else { false }
    let actual = try expression(context, mut body, operand, reachable, false, false, expected, false, false, projecting)
    if let present(fact) = checked_fact(body, operand), let present(Binding.StaticScalar(index)) = fact.binding,
        let present(ValueType.Concrete(scalar)) = actual {
        if !projecting { throw CheckError(CheckPhase.Ownership, place.span, "cannot borrow immutable static storage as mutable") }
        let _ = body.mutable_arguments.insert(id.index, MutArgument.StaticScalar(index, scalar))
        return actual
    }
    if projecting, let present(ValueType.ReadProduct(_)) = actual {
        record_read_wrappers(mut body, parsed, id, operand, actual)
        return actual
    }
    if infer_read && generic_direct_read(actual) {
        if !projecting { throw unsupported(place.span) }
        record_read_wrappers(mut body, parsed, id, operand, actual)
        return actual
    }
    let _ = body.mutable_arguments.insert(id.index, MutArgument.Temporary(operand))
    actual
}

fn record_read_wrappers(mut body: Body, read parsed: Parsed, id: NodeId, operand: NodeId, actual: ValueType?): Unit {
    var wrapper = id
    while wrapper.index != operand.index {
        body.record(wrapper, Fact(actual, none, none))
        wrapper = child(parsed, node(parsed, wrapper), 0u32)
    }
}

fn generic_direct_read(value: ValueType?): bool {
    let present(actual) = value else { return false }
    actual.is_text() || actual.slice().is_present() || actual.receiver_borrow_operand().is_present()
}

fn call_argument<region r>(read context: Context<region r>, mut body: Body, argument: NodeId,
    reachable: bool, parameter: DataType, scoped_bytes: bool = false): bool throws CheckError {
    let parsed = read context.source.syntax
    if node(parsed, argument).kind.is(NodeKind.NamedArgument) { throw unsupported(node(parsed, argument).span) }
    let span = node(parsed, argument).span
    if let DataType.ReadOptionalCell(expected) = parameter {
        let (source, payload) = try optional_cell_argument(context, body, argument)
        if !payload.is(expected) { throw CheckError(CheckPhase.Type, span, "cell payload does not match the parameter type") }
        body.record(argument, Fact(none, present(Binding.OptionalCellArgument(source, payload)), none))
        return true
    }
    if let DataType.ReadAtomicPointer(expected) = parameter {
        var operand = ungroup(parsed, argument)
        let outer = node(parsed, operand)
        if outer.kind.is(NodeKind.Unary) {
            let access = try operator_span(parsed, outer)
            let bytes = context.source.bytes.as_slice()
            if read bytes[access.begin as usize..access.end as usize] != b"read" {
                throw CheckError(CheckPhase.Ownership, outer.span, "atomic storage requires shared access")
            }
            operand = ungroup(parsed, child(parsed, outer, 0u32))
        }
        let actual = try expression(context, mut body, operand, reachable, false, false, none, false, false, true)
        try require_type(mut body, actual, ValueType.AtomicPlace(expected), span)
        let _ = body.mutable_arguments.insert(argument.index, MutArgument.AtomicPlace(operand))
        return actual.is_present()
    }
    let descriptor = if let DataType.ExclusiveByteDescriptor(product, SliceBacking.Anonymous) = parameter {
        present(product)
    } else { none }
    let exclusive = parameter.is(DataType.MutableBytes(SliceBacking.Anonymous)) || descriptor.is_present()
    if exclusive && !scoped_bytes { throw unsupported(span) }
    if scoped_bytes && (exclusive || parameter.is(DataType.BorrowedBytes)) {
        var operand = ungroup(parsed, argument)
        if let present(product) = descriptor {
            let call = node(parsed, operand)
            if !call.kind.is(NodeKind.Call) { throw unsupported(call.span) }
            let callee = node(parsed, child(parsed, call, 0u32))
            if !callee.kind.is(NodeKind.Name) { throw unsupported(callee.span) }
            let spelling = try name(context.source.bytes.as_slice(), parsed, callee)
            if let present(found) = try constructor_target(context, context.owner.module_index, spelling, callee.span), found.is(product) {
                let arguments = node(parsed, child(parsed, call, 1u32))
                if arguments.children.end - arguments.children.begin != 1u32 {
                    throw CheckError(CheckPhase.Type, arguments.span, "constructor argument count does not match its fields")
                }
                let field = read context.layouts[product.module_index][product.index].fields[0usize]
                if !field.exported && !inside_module(context.sources, context.owner.module_index, product.module_index) {
                    throw CheckError(CheckPhase.Name, callee.span, "constructor has a private product field")
                }
                operand = ungroup(parsed, child(parsed, arguments, 0u32))
            } else {
                throw CheckError(CheckPhase.Type, callee.span, "argument does not match the parameter type")
            }
        }
        let outer = node(parsed, operand)
        if outer.kind.is(NodeKind.Unary) {
            let operation = try operator_span(parsed, outer)
            let access = read context.source.bytes.as_slice()[operation.begin as usize..operation.end as usize]
            if exclusive && access == b"read" {
                throw CheckError(CheckPhase.Ownership, outer.span, "mut view requires a mutable place")
            }
            if access == b"read" || (exclusive && access == b"mut") {
                operand = ungroup(parsed, child(parsed, outer, 0u32))
            }
        }
        let item = node(parsed, operand)
        let range = if item.kind.is(NodeKind.Index) {
            let subscript = node(parsed, child(parsed, item, 1u32))
            if subscript.kind.is(NodeKind.Range) { present(subscript) } else { none }
        } else { none }
        let base = if range.is_present() { ungroup(parsed, child(parsed, item, 0u32)) } else { operand }
        let backing = SliceBacking.Temporary(argument.index)
        let view = if let present(id) = descriptor {
            ValueType.ExclusiveByteDescriptor(id, backing)
        } else { ValueType.from_data(backing.byte_view(exclusive)) }
        let mode = if exclusive { LoanMode.Exclusive } else { LoanMode.Shared }
        let subject = node(parsed, base)
        if subject.kind.is(NodeKind.Name) || subject.kind.is(NodeKind.Field),
            let present(place) = try checked_place(context, mut body, base) {
            if let present(ValueType.Array(array)) = place.target.scalar, array.element.is(Scalar.U8) {
                if let present(subscript) = range {
                    if descriptor.is_present() { throw unsupported(subscript.span) }
                    let (bounds, result) = try check_slice_range(context, mut body, subscript, reachable, present(view))
                    try loan_place(mut body, place, argument, base, span, reachable && result.is_present(), mode)
                    body.record(argument, Fact(result, present(bounds), none))
                    return result.is_present()
                }
                try loan_place(mut body, place, argument, base, span, reachable, mode)
                body.record(argument, Fact(present(view), present(Binding.ByteArrayArgument(exclusive, descriptor)), none))
                return true
            }
            if range.is_none(), let present(ValueType.MutableBytes(_)) = place.target.scalar,
                let Binding.Parameter(index) = place.target.binding {
                try loan_place(mut body, place, argument, base, span, reachable, mode, false)
                body.record(argument, Fact(present(view), present(Binding.ByteSliceReborrow(index, exclusive, descriptor)), none))
                return true
            }
        }
        if range.is_none() && item.kind.is(NodeKind.Field) {
            let parent = ungroup(parsed, child(parsed, item, 0u32))
            if node(parsed, parent).kind.is(NodeKind.Name), let present(place) = try checked_place(context, mut body, parent),
                let present(ValueType.ExclusiveByteDescriptor(product, _)) = place.target.scalar,
                let Binding.Parameter(index) = place.target.binding {
                let _ = try product_field_index(context, product, item)
                try loan_place(mut body, place, argument, parent, span, reachable, mode, false)
                body.record(argument, Fact(present(view), present(Binding.ByteSliceReborrow(index, exclusive, descriptor)), none))
                return true
            }
        }
        if exclusive {
            throw CheckError(CheckPhase.Ownership, span, "mutable byte slice requires an exclusive byte array or slice place")
        }
    }
    let actual = if parameter.stored_type().is_present() || parameter.is_receiver_borrow() {
        try place_argument(context, mut body, argument, reachable, parameter.is_read_place() || parameter.is_receiver_borrow())
    } else { try expression(context, mut body, argument, reachable, parameter.is_byte_view(),
        false, present(ValueType.from_data(parameter)), false, false, false, false,
        if parameter.is_byte_view() { ArrayOperand.ReadArgument } else { ArrayOperand.None }) }
    let matching_read = if let present(ValueType.ReadProduct(found)) = actual,
        let DataType.ReadProductPlace(expected) = parameter { found.is(expected) } else { false }
    if let present(value) = actual, !matching_read && !body.integers.unify(value, ValueType.from_data(parameter)),
        !(parameter.is(DataType.BorrowedBytes) && value.is_byte_view()),
        !(parameter.is(DataType.BorrowedText) && value.is_text()) {
        if let DataType.Optional(payload) = parameter, body.integers.unify(value, ValueType.from_data(payload.value_type())) {
            throw unsupported(span)
        }
        if parameter.is(DataType.StaticBytes), let ValueType.BorrowedBytes = value {
            try require_type(mut body, actual, ValueType.StaticBytes, span)
        }
        throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
    }
    actual.is_present()
}

fn optional_cell_argument<region r>(read context: Context<region r>, read body: Body,
    argument: NodeId): (CellSource, ProductId) throws CheckError {
    let parsed = read context.source.syntax
    var operand = ungroup(parsed, argument)
    let outer = node(parsed, operand)
    if outer.kind.is(NodeKind.Unary) {
        let access = try operator_span(parsed, outer)
        if read context.source.bytes.as_slice()[access.begin as usize..access.end as usize] != b"read" {
            throw CheckError(CheckPhase.Ownership, outer.span, "cell storage requires shared access")
        }
        operand = ungroup(parsed, child(parsed, outer, 0u32))
    }
    let present(place) = try optional_cell_source(context, body, node(parsed, operand)) else {
        throw CheckError(CheckPhase.Type, node(parsed, argument).span, "argument is not a readonly optional cell")
    }
    place
}

fn raw_witness_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId, callee: SyntaxNode,
    arguments: SyntaxNode, reachable: bool, mark: usize): bool throws CheckError {
    let parsed = read context.source.syntax
    let dereference = node(parsed, ungroup(parsed, child(parsed, callee, 0u32)))
    if !dereference.kind.is(NodeKind.Unary) || body.required_constant { return false }
    let operator = try operator_span(parsed, dereference)
    if read context.source.bytes[operator.begin as usize..operator.end as usize] != b"*" { return false }
    let caller = read context.declarations[context.owner.module_index].functions[context.owner.index]
    if caller.parameters.len() != 1usize { return false }
    let DataType.ProductPlace(owner) = caller.parameters[0usize] else { return false }
    let product = read context.declarations[owner.module_index].products[owner.index]
    let present(destructor) = product.destructor_function else { return false }
    if destructor.module_index != context.owner.module_index || destructor.index != context.owner.index { return false }
    let present(application) = product.application.as_view() else { return false }
    if application.arguments.len() != 1usize { return false }
    let TypeIdentity.Named(Pointee.Product(pointee)) = application.arguments[0usize] else { return false }
    let pointer = child(parsed, dereference, 0u32)
    let present(place) = try checked_place(context, mut body, pointer) else { return false }
    if !place.path.root.parameter || place.path.root.index != 0usize || place.path.fields.len() != 1usize { return false }
    let present(ValueType.Pointer(actual)) = place.target.scalar else { return false }
    let expected = mettle_types.ThinPointer(PointerAccess.Mut, Pointee.Product(pointee))
    if !actual.is(expected) {
        throw CheckError(CheckPhase.Type, dereference.span, "raw witness receiver requires an exact mutable nominal pointer")
    }
    let template = read context.declarations[application.origin.module_index].products[application.origin.index]
    let present(bounds) = template.parameters[0usize].bound else { return false }
    let definition = source_file(context.sources, application.origin.module_index)
    let field_index = place.path.fields[0usize]
    let field = context.layouts[owner.module_index][owner.index].fields[field_index].declaration
    let (_, annotation, _) = try product_member(definition.bytes.as_slice(), definition.syntax, node(definition.syntax, field))
    let GenericType.PointerParameter(PointerAccess.Mut, 0usize) =
        try dependent_constructor_field(context, application.origin, 0usize, annotation) else { return false }
    let member = node(parsed, child(parsed, callee, 1u32))
    let method = try name(context.source.bytes.as_slice(), parsed, member)
    let mounts = read context.package_mounts[context.sources[application.origin.module_index].package_index]
    var target: FunctionId? = none
    for index in bounds.children.begin..bounds.children.end {
        let bound = node(definition.syntax, definition.syntax.children[index as usize])
        let contract = try nominal_bound(context.sources, context.declarations, mounts, context.libraries, application.origin.module_index, bound)
        let table = read context.declarations[contract.module_index].interfaces
        if !table.is_unsafe(contract.index) { continue }
        let present(methods) = table.typed_methods(contract.index) else { continue }
        if !methods.contains_key(method) { continue }
        if target.is_present() {
            throw CheckError(CheckPhase.Type, member.span, "raw receiver method is ambiguous across interface bounds")
        }
        let instance = try table.read_instance(contract.index, pointee, member.span)
        let present(selected) = table.witness_method(instance, method) else { throw unsupported(member.span) }
        target = present(selected)
    }
    let present(target) = target else { return false }
    let function = read context.declarations[target.module_index].functions[target.index]
    if !function.unsafe_call || function.c_symbol.is_present() || function.track_caller || function.error.is_present() ||
        !function.result.is_scalar(Scalar.Unit) || function.parameters.is_empty() ||
        !function.parameters[0usize].is(DataType.ProductPlace(pointee)) { throw unsupported(member.span) }
    try require_call_safety(true, body.unsafe_context, operator)
    try body.check_unloaned(place.path.root, place.path.fields.as_slice(), node(parsed, pointer).span, reachable, LoanMode.Shared)
    if function.parameters.len() - 1usize != (arguments.children.end - arguments.children.begin) as usize {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    try body.check_unloaned(place.path.root, place.path.fields.as_slice(), dereference.span, reachable, LoanMode.Shared)
    var completes = true
    for index in 1usize..function.parameters.len() {
        let operand = child(parsed, arguments, (index - 1usize) as u32)
        completes = (try call_argument(context, mut body, operand, reachable && completes, function.parameters[index])) && completes
    }
    if reachable && completes { try body.exclusive_loans.check_activation(mark, callee.span) }
    body.exclusive_loans.release_to(mark)
    let result = if completes { present(ValueType.Concrete(Scalar.Unit)) } else { none }
    body.record(id, Fact(result, present(Binding.RawWitnessCall(target, pointer, field_index)), none))
    true
}

fn check_slice_range<region r>(read context: Context<region r>, mut body: Body, subscript: SyntaxNode,
    reachable: bool, base: ValueType?): (Binding, ValueType?) throws CheckError {
    if body.required_constant { throw unsupported(subscript.span) }
    let parsed = read context.source.syntax
    let present(operation) = subscript.operation else { throw unsupported(subscript.span) }
    let operator = parsed.tokens[operation as usize].span
    let inclusive = read context.source.bytes.as_slice()[operator.begin as usize..operator.end as usize] == b"..="
    var lower: NodeId? = none
    var upper: NodeId? = none
    var completes = base.is_present()
    for position in subscript.children.begin..subscript.children.end {
        let bound = parsed.children[position as usize]
        let bound_node = node(parsed, bound)
        let value = try expression(context, mut body, bound, reachable && completes)
        try require_type(mut body, value, ValueType.Concrete(Scalar.Usize), bound_node.span)
        completes = completes && value.is_present()
        if bound_node.tokens.begin < operation { lower = present(bound) }
        else { upper = present(bound) }
    }
    let view = if !completes { none }
        else if let present(ValueType.ByteArray(_)) = base { present(ValueType.StaticBytes) }
        else { base }
    (Binding.SliceRange(lower, upper, inclusive), view)
}

fn specialize_read_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    declaration: FunctionDeclaration, read signature: GenericSignature, arguments: SyntaxNode,
    reachable: bool, mark: usize): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    if arguments.children.end - arguments.children.begin != signature.parameters.len() as u32 {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    var products = List<ProductId>()
    var completes = true
    for index in 0usize..signature.parameters.len() {
        let argument = child(parsed, arguments, index as u32)
        let span = node(parsed, argument).span
        match signature.parameters[index] {
            GenericType.ReadInterface(bound) => {
                let actual = try place_argument(context, mut body, argument, reachable && completes, true)
                let present(value) = actual else { throw unsupported(span) }
                let product = if let ValueType.Product(product) = value { product }
                    else if let ValueType.ReadByteProduct(product) = value { product }
                    else { throw unsupported(span) }
                let _ = try context.declarations[bound.module_index].interfaces.read_instance(bound.index, product, span)
                products.push(product)
            },
            GenericType.Scalar(scalar) => {
                let expected = ValueType.Concrete(scalar)
                let actual = try expression(context, mut body, argument, reachable && completes, false, false, present(expected))
                try require_type(mut body, actual, expected, span)
                completes = completes && actual.is_present()
            },
            _ => { panic("invalid parameter type in implicit specialization") }
        }
    }
    if reachable && completes { try body.exclusive_loans.check_activation(mark, arguments.span) }
    body.exclusive_loans.release_to(mark)
    body.specializations.push(Specialization(id, declaration, SpecializationArguments.ReadProducts(take products), SpecializedEffect.Plain))
    let GenericType.Scalar(result) = signature.result else { panic("interface specialization requires a scalar result") }
    if completes { present(ValueType.Concrete(result)) } else { none }
}

fn bound_instance_method<region r>(read context: Context<region r>, read base: CheckedPlace, product: ProductId,
    member: SyntaxNode): FunctionId? throws CheckError {
    let root = base.path.root
    if !root.parameter || !base.path.fields.is_empty() { return none }
    let owner = context.owner.module_index
    let scope = read context.declarations[owner]
    let origin = scope.parameter_owners[context.owner.index]
    if origin >= scope.function_headers.len() { return none }
    let present(signature) = scope.function_headers[origin].generics.as_view() else { return none }
    if root.index >= signature.parameters.len() { return none }
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let method = try name(bytes, parsed, member)
    let parameter = signature.parameters[root.index]
    if let GenericType.MutParameter(index) = parameter,
        let present((contract, _)) = try typed_bound_method(context.declarations, signature.bounds[index], method, member.span) {
        let table = read context.declarations[contract.module_index].interfaces
        let witness = try table.read_instance(contract.index, product, member.span)
        return table.witness_method(witness, method)
    }
    let GenericType.ReadInterface(bound) = parameter else { return none }
    let declared = try inherited_read_contract(context.declarations, bound, method, member.span)
    let table = read context.declarations[declared.module_index].interfaces
    let instance = try table.read_instance(declared.index, product, member.span)
    present(table.read_method(instance, method))
}

fn default_witness_method<region r>(read context: Context<region r>, read base: CheckedPlace,
    member: SyntaxNode): FunctionId? throws CheckError {
    let root = base.path.root
    if !root.parameter || root.index != 0usize || !base.path.fields.is_empty() { return none }
    let owner = context.owner
    let present(binding) = context.declarations[owner.module_index].interface_defaults.get(owner.index) else { return none }
    let (definition, witness) = *binding
    let method = try name(context.source.bytes.as_slice(), context.source.syntax, member)
    let present(target) = context.declarations[definition.module_index].interfaces.witness_method(witness, method) else {
        throw CheckError(CheckPhase.Type, member.span, "method is not declared by this interface")
    }
    present(target)
}

fn scalar_witness_method<region r>(read context: Context<region r>, scalar: Scalar, read place: CheckedPlace?,
    member: SyntaxNode): FunctionId? throws CheckError {
    if let present(base) = place.as_view(), let present(target) = try default_witness_method(context, base, member) {
        return present(target)
    }
    try context.declarations[context.owner.module_index].interfaces.scalar_instance_method(
        scalar, try name(context.source.bytes.as_slice(), context.source.syntax, member), member.span)
}

fn literal_array_count(read bytes: [u8], extent: SyntaxNode): usize throws CheckError {
    if !extent.kind.is(NodeKind.Integer) { throw unsupported(extent.span) }
    let (_, count) = try integer(read bytes[extent.span.begin as usize..extent.span.end as usize], extent.span)
    if count > usize.MAX as u128 { throw CheckError(CheckPhase.Type, extent.span, "array size exceeds target address space") }
    count as usize
}

fn scalar_array_annotation(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode): mettle_types.ScalarArray throws CheckError {
    let element = try scalar_type(bytes, node(parsed, child(parsed, annotation, 0u32)))
    let count = try literal_array_count(bytes, node(parsed, child(parsed, annotation, 1u32)))
    let array = mettle_types.ScalarArray(element, count)
    if array.hosted_layout().is_none() {
        throw CheckError(CheckPhase.Type, annotation.span, "array size exceeds target address space")
    }
    array
}

fn tagged_expression<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    reachable: bool, expected: ValueType?): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    if item.kind.is(NodeKind.Throw) {
        let present(error) = context.declarations[context.owner.module_index].functions[context.owner.index].error else {
            throw CheckError(CheckPhase.Effects, item.span, "throw requires an explicit throws contract")
        }
        let ty = ValueType.from_data(error)
        let operand = child(parsed, item, 0u32)
        let actual = try expression(context, mut body, operand, reachable, false, false, present(ty))
        try require_type(mut body, actual, ty, node(parsed, operand).span)
        if body.propagating { try body.add_effect(error, item.span) }
        return none
    }
    let payload = if item.kind.is(NodeKind.Success) || item.kind.is(NodeKind.Failure) {
        let present(ValueType.Outcome(outcome)) = expected else { throw unsupported(item.span) }
        let arm = if item.kind.is(NodeKind.Failure) { outcome.err } else { outcome.ok }
        arm.value_type()
    } else {
        let present(ValueType.Optional(payload)) = expected else { throw unsupported(item.span) }
        if item.kind.is(NodeKind.None) { return expected }
        payload.value_type()
    }
    let ty = ValueType.from_data(payload)
    let operand = child(parsed, item, 0u32)
    let actual = if item.kind.is(NodeKind.Present), let DataType.Product(product) = payload,
        ref_cell_payload(context.declarations, context.layouts, product).is_present() {
        try consuming_operand(context, mut body, operand, reachable, present(ty))
    } else { try expression(context, mut body, operand, reachable, false, false, present(ty)) }
    try require_type(mut body, actual, ty, node(parsed, operand).span)
    if actual.is_present() { expected } else { none }
}

copy enum ArrayOperand { None, Index, ReadArgument }

fn expression<region r>(read context: Context<region r>, mut body: Body, id: NodeId, reachable: bool,
    byte_view: bool = false, pattern_conditions: bool = false, expected_value: ValueType? = none,
    capturing: bool = false, loop_patterns: bool = false, projecting: bool = false, scoped_argument: bool = false,
    array_operand: ArrayOperand = ArrayOperand.None): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let item = node(parsed, id)
    if body.required_constant && !constants.supports(item.kind) && !item.kind.is(NodeKind.Call) {
        throw CheckError(CheckPhase.Feature, item.span, "unsupported expression in native required constant")
    }
    if body.default_argument && (item.kind.is(NodeKind.Unsafe) || item.kind.is(NodeKind.Throw) ||
        item.kind.is(NodeKind.Try) || item.kind.is(NodeKind.Capture)) { throw unsupported(item.span) }
    match item.kind {
        NodeKind.Call => try call_expression(context, mut body, item, id, reachable, byte_view,
            expected_value, capturing, projecting, scoped_argument),
        NodeKind.Tuple => {
            let present(ValueType.Product(product)) = expected_value else { throw unsupported(item.span) }
            if !context.declarations[product.module_index].products[product.index].members.kind.is(NodeKind.TypeTuple) {
                throw CheckError(CheckPhase.Type, item.span, "expected a tuple type")
            }
            let state = read context.layouts[product.module_index][product.index]
            if !state.value_eligible && !owned_product_value(context.declarations, context.layouts, product) {
                throw unsupported(item.span)
            }
            if (item.children.end - item.children.begin) as usize != state.fields.len() {
                throw CheckError(CheckPhase.Type, item.span, "tuple element count does not match its type")
            }
            var completes = true
            for index in 0usize..state.fields.len() {
                let operand = child(parsed, item, index as u32)
                let span = node(parsed, operand).span
                let expected = try value_field_type(state.fields[index].field_type, span)
                let actual = if context.owns_value(present(expected)) {
                    try consuming_operand(context, mut body, operand, reachable && completes, present(expected))
                } else {
                    try expression(context, mut body, operand, reachable && completes, expected.is_byte_view(),
                        false, present(expected))
                }
                try require_type(mut body, actual, expected, span)
                completes = completes && actual.is_present()
            }
            let result = if completes { expected_value } else { none }
            body.record(id, Fact(result, present(Binding.Construct(product)), none))
            result
        },
        NodeKind.Binary => {
            let mark = body.binary.len()
            var left = child(parsed, item, 0)
            while node(parsed, left).kind.is(NodeKind.Binary) {
                let next = child(parsed, node(parsed, left), 0)
                body.binary.push(left)
                left = next
            }
            var lhs = try expression(context, mut body, left, reachable)
            while body.binary.len() > mark {
                let nested = body.binary.pop().or_panic()
                let binary = node(parsed, nested)
                lhs = try binary_rhs(context, mut body, binary, lhs, reachable)
                body.record(nested, Fact(lhs, none, none))
            }
            let scalar = try binary_rhs(context, mut body, item, lhs, reachable)
            finish_expression(mut body, id, scalar, none, byte_view)
        },
        NodeKind.Unsafe | NodeKind.Assembly | NodeKind.Block | NodeKind.Binding | NodeKind.Assign | NodeKind.Return | NodeKind.Throw | NodeKind.Success | NodeKind.Failure | NodeKind.Present | NodeKind.None | NodeKind.Capture | NodeKind.Try =>
            try statement_expression(context, mut body, item, id, reachable, byte_view, expected_value),
        NodeKind.Condition | NodeKind.Conditions | NodeKind.While | NodeKind.Loop | NodeKind.For | NodeKind.Break | NodeKind.Continue | NodeKind.Match | NodeKind.If =>
            try control_expression(context, mut body, item, id, reachable, byte_view,
                expected_value, pattern_conditions, loop_patterns),
        _ => try value_expression(context, mut body, item, id, reachable, byte_view, expected_value,
            capturing, projecting, scoped_argument, array_operand)
    }
}

fn finish_expression(mut body: Body, id: NodeId, scalar: ValueType?, binding: Binding?, byte_view: bool): ValueType? {
    let scalar = if byte_view, let present(ValueType.ByteArray(_)) = scalar { present(ValueType.StaticBytes) } else { scalar }
    body.record(id, Fact(scalar, binding, none))
    scalar
}

fn value_expression<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    id: NodeId, reachable: bool, byte_view: bool, expected_value: ValueType?,
    capturing: bool, projecting: bool, scoped_argument: bool, array_operand: ArrayOperand): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    var binding: Binding? = none
    let scalar = match item.kind {
        NodeKind.Interpolation => {
            throw CheckError(CheckPhase.Type, item.span, "an f-string can only be passed to a 'format' parameter")
        },
        NodeKind.Integer | NodeKind.Unary => {
            let negative = item.kind.is(NodeKind.Unary)
            var operand = id
            var literal = item
            if negative {
                let operator = try operator_span(parsed, item)
                let spelling = read bytes[operator.begin as usize..operator.end as usize]
                if spelling == b"read" && !body.required_constant {
                    let input = ungroup(parsed, child(parsed, item, 0u32))
                    let dereference = node(parsed, input)
                    if dereference.kind.is(NodeKind.Unary) {
                        let op = try operator_span(parsed, dereference)
                        if read bytes[op.begin as usize..op.end as usize] == b"*" {
                            if !body.unsafe_context {
                                throw CheckError(CheckPhase.Unsafe, op, "operation requires an unsafe block or unsafe function")
                            }
                            let operand = child(parsed, dereference, 0u32)
                            let value = try expression(context, mut body, operand, reachable)
                            if let present(ValueType.RawBytePointer(present(product), origin)) = value {
                                let result = present(ValueType.ReadByteProduct(product))
                                body.record(id, Fact(result, present(Binding.ByteReborrow(operand, product, origin)), none))
                                return result
                            }
                            if let present(ValueType.ByteSlicePointer(_)) = value {
                                let result = present(ValueType.BorrowedBytes)
                                body.record(id, Fact(result, present(Binding.RawToByteSlice(operand)), none))
                                return result
                            }
                            if value.is_none() {
                                body.record(id, Fact(none, none, none))
                                return none
                            }
                            throw unsupported(dereference.span)
                        }
                    }
                    if let present(expected) = expected_value, let present(operand_type) = expected.receiver_borrow_operand() {
                        let operand = child(parsed, item, 0u32)
                        let present(place) = try checked_place(context, mut body, operand) else {
                            throw CheckError(CheckPhase.Ownership, item.span, "returned read place must come from the receiver")
                        }
                        let function = read context.declarations[context.owner.module_index].functions[context.owner.index]
                        if let present(source) = function.result_source,
                            let DataType.ReadOptionalCell(_) = function.parameters[source] {
                            let root = place.path.root
                            let origin = if let present(index) = body.cell_arm_sources.get(root.index) { present(*index) } else { none }
                            if !place.read_only || root.parameter || !place.path.fields.is_empty() || origin != present(source) {
                                throw CheckError(CheckPhase.Region, item.span, "returned cell payload must come from the declared input source")
                            }
                            try require_type(mut body, place.target.scalar, expected, item.span)
                            body.record(id, Fact(present(expected), present(Binding.BorrowReceiver(operand)), none))
                            return present(expected)
                        }
                        if !place.read_only || !place.path.root.parameter || place.path.root.index != 0usize {
                            throw CheckError(CheckPhase.Ownership, item.span, "returned read place must come from the receiver")
                        }
                        try require_type(mut body, place.target.scalar, operand_type, item.span)
                        let result = present(expected)
                        body.record(id, Fact(result, present(Binding.BorrowReceiver(operand)), none))
                        return result
                    }
                    let value = try expression(context, mut body, child(parsed, item, 0), reachable, true,
                        false, expected_value, false, false, projecting)
                    if let present(actual) = value, !actual.is_byte_view() && !actual.is_text() &&
                        actual.receiver_borrow_operand().is_none(), let none = actual.slice_element() {
                        throw unsupported(item.span)
                    }
                    body.record(id, Fact(value, none, none))
                    return value
                }
                if spelling == b"mut", let present(ValueType.MutReceiverResult(product)) = expected_value {
                    let operand = child(parsed, item, 0u32)
                    let present(place) = try checked_place(context, mut body, operand) else {
                        throw CheckError(CheckPhase.Region, item.span, "returned mutable place must come from the receiver")
                    }
                    if !place.target.writable || !place.path.root.parameter || place.path.root.index != 0usize ||
                        !place.path.fields.is_empty() {
                        throw CheckError(CheckPhase.Region, item.span, "returned mutable place must come from the receiver")
                    }
                    try require_type(mut body, place.target.scalar, ValueType.Product(product), item.span)
                    try body.check_unloaned(place.path.root, place.path.fields.as_slice(), item.span, reachable)
                    body.record(id, Fact(expected_value, present(Binding.BorrowReceiver(operand)), none))
                    return expected_value
                }
                if spelling == b"take" {
                    let operand = child(parsed, item, 0u32)
                    let root = ungroup(parsed, operand)
                    let moved = try take_owned_place(context, mut body, operand, id, reachable)
                    if moved.is_present() { return moved }
                    if !body.required_constant, node(parsed, root).kind.is(NodeKind.Name),
                        let present(place) = try checked_place(context, mut body, operand),
                        let present(value) = place.target.scalar, !value.is_non_scalar() {
                        if let Binding.Parameter(index) = place.target.binding {
                            let parameter = context.declarations[context.owner.module_index].functions[context.owner.index].parameters[index]
                            if let DataType.ReadScalarPlace(_) | DataType.ScalarPlace(_) = parameter {
                                throw CheckError(CheckPhase.Ownership, node(parsed, root).span,
                                    "cannot move out of a viewed place; a `take` argument consumes its value, so copy it into a binding first")
                            }
                        }
                        if let Binding.Local(slot) = place.target.binding {
                            let eligible = if let present(scalar) = body.integers.known(value) { scalar.has_scalar_storage() } else { true }
                            if eligible {
                                try body.check_unloaned(place.path.root, place.path.fields.as_slice(), node(parsed, root).span,
                                    reachable, LoanMode.Exclusive)
                                body.record(id, Fact(present(value), present(Binding.TakeLocal(slot)), none))
                                let _ = body.taken_places.insert((false, slot))
                                return present(value)
                            }
                        }
                    }
                    if !context.type_arguments.is_empty() {
                        let value = try expression(context, mut body, operand, reachable)
                        body.record(id, Fact(value, none, none))
                        return value
                    }
                    throw unsupported(item.span)
                }
                if spelling == b"!" {
                    let value = try expression(context, mut body, child(parsed, item, 0), reachable)
                    if let present(actual) = value, actual.is_non_scalar() { throw unsupported(item.span) }
                    if let present(type_value) = value, let present(concrete) = body.integers.known(type_value),
                        (concrete.is(Scalar.Unit) || concrete.is(Scalar.Char) || concrete.is_float()) {
                        throw CheckError(CheckPhase.Type, item.span, "operation requires a resolved bool or integer type")
                    }
                    body.record(id, Fact(value, none, none))
                    return value
                }
                if spelling != b"-" { throw unsupported(item.span) }
                operand = child(parsed, item, 0)
                literal = node(parsed, operand)
                while literal.kind.is(NodeKind.Group) {
                    operand = child(parsed, literal, 0)
                    literal = node(parsed, operand)
                }
            }
            if literal.kind.is(NodeKind.Integer) {
                let span = literal.span
                let (suffix, magnitude) = try integer(read bytes[span.begin as usize..span.end as usize], span)
                let value = present(if let present(scalar) = suffix { ValueType.Concrete(scalar) } else { body.integers.fresh() })
                body.literals.push(Literal(id, operand, magnitude))
                var part = id
                while part.index != operand.index {
                    part = child(parsed, node(parsed, part), 0)
                    body.record(part, Fact(value, none, none))
                }
                value
            } else if literal.kind.is(NodeKind.Floating) {
                let span = literal.span
                let (scalar, raw_bits) = try floating_literal(read bytes[span.begin as usize..span.end as usize], expected_value, span)
                let sign = if scalar.is(Scalar.F32) { 0x80000000u64 } else { 0x8000000000000000u64 }
                let bits = raw_bits ^ sign
                let value = present(ValueType.Concrete(scalar))
                body.record(id, Fact(value, none, present(bits as u128)))
                return value
            } else {
                let value = try expression(context, mut body, child(parsed, item, 0), reachable)
                if let present(actual) = value, actual.is_non_scalar() { throw unsupported(item.span) }
                if value.is_present() { body.negations.push(NodeId(id.index)) }
                value
            }
        },
        NodeKind.Floating => {
            let span = item.span
            let (scalar, bits) = try floating_literal(read bytes[span.begin as usize..span.end as usize], expected_value, span)
            let value = present(ValueType.Concrete(scalar))
            body.record(id, Fact(value, none, present(bits as u128)))
            return value
        },
        NodeKind.Character => {
            let span = item.span
            var diagnostics = Diagnostics()
            let present(code) = character_value(read bytes[span.begin as usize..span.end as usize], false, span, mut diagnostics) else {
                let issue = diagnostics.issues[0usize]
                throw CheckError(CheckPhase.Lex, issue.span, issue.message)
            }
            let value = present(ValueType.Concrete(Scalar.Char))
            body.record(id, Fact(value, none, present(code as u128)))
            return value
        },
        NodeKind.Boolean => present(ValueType.Concrete(Scalar.Bool)),
        NodeKind.Text => {
            if !parsed.tokens[item.tokens.begin as usize].kind.is(Kind.PrefixedText) {
                body.record(id, Fact(present(ValueType.StaticText), none, none))
                return present(ValueType.StaticText)
            }
            let span = item.span
            var diagnostics = Diagnostics()
            let present(length) = byte_string_length(read bytes[span.begin as usize..span.end as usize],
                span, mut diagnostics) else {
                let issue = diagnostics.issues[0usize]
                throw CheckError(CheckPhase.Lex, issue.span, issue.message)
            }
            present(ValueType.ByteArray(length))
        },
        NodeKind.Array | NodeKind.Repeat => {
            let repeat = item.kind.is(NodeKind.Repeat)
            let expected = if let present(ValueType.Array(array)) = expected_value { present(array) } else { none }
            let count = if repeat { try literal_array_count(bytes, node(parsed, child(parsed, item, 1u32))) }
                else { (item.children.end - item.children.begin) as usize }
            var element = if let present(array) = expected { present(ValueType.Concrete(array.element)) } else { none }
            var completes = true
            let end = if repeat { item.children.begin + 1u32 } else { item.children.end }
            for position in item.children.begin..end {
                let operand = parsed.children[position as usize]
                let value = try expression(context, mut body, operand, reachable && completes, false, false, element)
                completes = completes && value.is_present()
                if let present(found) = value, found.is_non_scalar() { throw unsupported(node(parsed, operand).span) }
                if let present(ty) = element { try require_type(mut body, value, ty, node(parsed, operand).span) }
                else if value.is_present() { element = value }
            }
            if !completes { none } else {
                let present(ty) = element else {
                    throw CheckError(CheckPhase.Type, item.span, "cannot infer element type of empty array")
                }
                let scalar = body.integers.known(ty).or(Scalar.I32)
                try require_type(mut body, element, ValueType.Concrete(scalar), item.span)
                let array = mettle_types.ScalarArray(scalar, count)
                if array.hosted_layout().is_none() {
                    throw CheckError(CheckPhase.Type, item.span, "array size exceeds target address space")
                }
                present(ValueType.Array(array))
            }
        },
        NodeKind.Index => {
            let subscript = child(parsed, item, 1u32)
            let subscript_node = node(parsed, subscript)
            let scalar_index = !subscript_node.kind.is(NodeKind.Range)
            let base_id = child(parsed, item, 0u32)
            let base = try expression(context, mut body, base_id, reachable, false,
                false, if scalar_index { none } else { expected_value }, false, false, scalar_index || projecting, false,
                if scalar_index { ArrayOperand.Index } else { ArrayOperand.None })
            let fixed_length = if let present(ValueType.ConstantArray(target)) = base {
                let present(elements) = context.constants[target].elements else { panic("missing constant array elements") }
                binding = present(Binding.ConstantArrayIndex(target))
                present(elements.count)
            } else if let present(ValueType.Array(array)) = base {
                if !scalar_index { throw unsupported(subscript_node.span) }
                let operand = ungroup(parsed, base_id)
                let addressed = if let present(fact) = body.expressions[operand.index as usize - body.first] {
                    if let present(Binding.Local(_) | Binding.Parameter(_) | Binding.ProjectPlace(_, _) | Binding.ReadResultField(_, _)) = fact.binding {
                        true
                    } else { false }
                } else { false }
                binding = present(Binding.ArrayIndex(addressed))
                present(array.count)
            } else {
                if body.required_constant { throw unsupported(item.span) }
                if let present(ValueType.ByteArray(length)) = base { present(length) } else { none }
            }
            let element = if let present(Binding.ConstantArrayIndex(target)) = binding {
                present(ValueType.Concrete(context.constants[target].ty.scalar()))
            } else if let present(ValueType.Array(array)) = base {
                present(ValueType.Concrete(array.element))
            } else if let present(value) = base {
                let present(element) = value.slice_element() else {
                    if value.is_text() && scalar_index {
                        throw CheckError(CheckPhase.Type, subscript_node.span, "Text cannot be indexed by an integer")
                    }
                    throw unsupported(item.span)
                }
                present(element)
            } else { none }
            if subscript_node.kind.is(NodeKind.Range) {
                if let present(ValueType.MutableBytes(_)) = base { throw unsupported(subscript_node.span) }
                let (bounds, view) = try check_slice_range(context, mut body, subscript_node, reachable, base)
                body.record(id, Fact(view, present(bounds), none))
                return view
            }
            let span = subscript_node.span
            let offset = try expression(context, mut body, subscript, reachable && base.is_present())
            if let present(value) = offset, !body.integers.known(value).or(Scalar.I32).is(Scalar.Usize) {
                try require_type(mut body, offset, ValueType.Concrete(Scalar.I32), span)
            }
            if let present(length) = fixed_length, subscript_node.kind.is(NodeKind.Integer) {
                let (_, magnitude) = try integer(read bytes[span.begin as usize..span.end as usize], span)
                if magnitude >= length as u128 {
                    throw CheckError(CheckPhase.Type, span, "array index is out of bounds")
                }
            }
            if offset.is_present() { element } else { none }
        },
        NodeKind.Unit => present(ValueType.Concrete(Scalar.Unit)),
        NodeKind.Cast => {
            let operand = child(parsed, item, 0u32)
            let annotation = node(parsed, child(parsed, item, 1u32))
            if annotation.kind.is(NodeKind.TypePointer) &&
                byte_slice_annotation(bytes, parsed, node(parsed, child(parsed, annotation, 0u32)))
            {
                if body.required_constant { throw unsupported(item.span) }
                let access = try thin_pointer_access(bytes, parsed, annotation)
                let outer = node(parsed, ungroup(parsed, operand))
                let exclusive = if outer.kind.is(NodeKind.Unary) {
                    let op = try operator_span(parsed, outer)
                    read bytes[op.begin as usize..op.end as usize] == b"mut"
                } else { false }
                let input = if exclusive { child(parsed, outer, 0u32) } else { operand }
                let source = try expression(context, mut body, input, reachable, false, false, none, false, false, exclusive)
                if let present(actual) = source {
                    let allowed = match actual {
                        ValueType.MutableBytes(_) => exclusive,
                        _ => !exclusive && access as u32 == PointerAccess.Read as u32 && actual.is_byte_view()
                    }
                    if !allowed { throw unsupported(item.span) }
                    let result = present(ValueType.ByteSlicePointer(access))
                    body.record(id, Fact(result, present(Binding.ByteSliceToRaw(input, access)), none))
                    return result
                }
                body.record(id, Fact(none, none, none))
                return none
            }
            let source = try expression(context, mut body, operand, reachable)
            if let present(actual) = source, actual.is_non_scalar() { throw unsupported(item.span) }
            let target = try context.declarations[context.owner.module_index].interfaces.scalar_annotation(
                bytes, parsed, annotation)
            if target.integer_width() == 0u32 && !target.is(Scalar.Char) && !target.is_float() { throw unsupported(item.span) }
            if let present(value) = source {
                let scalar = body.integers.known(value).or(Scalar.I32)
                if !scalar.casts_to(target) {
                    if target.is(Scalar.Char) { throw CheckError(CheckPhase.Type, item.span, "only u8 can be cast to char") }
                    throw unsupported(item.span)
                }
                present(ValueType.Concrete(target))
            } else { none }
        },
        NodeKind.Name | NodeKind.Field => {
            if item.kind.is(NodeKind.Field) && !body.required_constant,
                let present(root) = take try atomic_path(context, node(parsed, child(parsed, item, 0u32)), b"Ordering"),
                context.resolve(body, root).is_none() {
                let member = node(parsed, child(parsed, item, 1u32))
                let spelling = try name(bytes, parsed, member)
                let order = if spelling.as_slice() == b"Relaxed" { mettle_types.AtomicOrdering.Relaxed }
                    else if spelling.as_slice() == b"Release" { mettle_types.AtomicOrdering.Release }
                    else if spelling.as_slice() == b"Acquire" { mettle_types.AtomicOrdering.Acquire }
                    else if spelling.as_slice() == b"AcqRel" { mettle_types.AtomicOrdering.AcqRel }
                    else if spelling.as_slice() == b"SeqCst" { mettle_types.AtomicOrdering.SeqCst }
                    else { throw CheckError(CheckPhase.Name, member.span, "unknown atomic ordering") }
                body.record(id, Fact(present(ValueType.AtomicOrdering), present(Binding.AtomicOrder(order)), none))
                return present(ValueType.AtomicOrdering)
            }
            let qualified = item.kind.is(NodeKind.Field)
            if qualified {
                if let present((product, member, value)) = try constructor_field(context, body, item) {
                    if let ValueType.Array(_) = value { let ArrayOperand.Index = array_operand else { throw unsupported(item.span) } }
                    let result = present(value)
                    body.record(id, Fact(result, present(Binding.ReadResultField(product, member)), none))
                    return result
                }
                if let present(found) = try checked_place(context, mut body, id) {
                    if let present(member) = try owned_tuple_field_place(context, body, id, found) {
                        let owned = context.owns_value(found.target.scalar)
                        let outcome = if let present(ValueType.Outcome(_)) = found.target.scalar { true } else { false }
                        if owned || outcome {
                            if try place_is_borrowed(context, body, id, found) {
                                throw CheckError(CheckPhase.Ownership, item.span, "cannot move from a borrowed place")
                            }
                            let _ = body.taken_places.insert((found.path.root.parameter, found.path.root.index))
                            try body.check_unloaned(found.path.root, found.path.fields.as_slice(), item.span, reachable, LoanMode.Exclusive)
                            body.record(id, Fact(found.target.scalar,
                                present(Binding.TakeTupleField(found.path.root.parameter, found.path.root.index, member)), none))
                            return found.target.scalar
                        }
                    }
                    try body.check_unloaned(found.path.root, found.path.fields.as_slice(), item.span, reachable, LoanMode.Shared)
                    return found.target.scalar
                }
                let base = child(parsed, item, 0u32)
                let base_node = node(parsed, base)
                if try field_value_base(context, body, base_node) {
                    let value = try expression(context, mut body, base, reachable, false, false, none, false, false, true)
                    let present(actual) = value else {
                        body.record(id, Fact(none, none, none))
                        return none
                    }
                    let (product, borrowed) = match actual {
                        ValueType.Product(product) => (product, false),
                        ValueType.RegionProduct(product, _) => (product, false),
                        ValueType.ReadProduct(product) => (product, true),
                        ValueType.ReadByteProduct(product) => (product, false),
                        _ => throw unsupported(item.span)
                    }
                    let (field_index, value) = try product_field(context, product, item)
                    if borrowed { try require_borrow_field(value, item.span) }
                    let value = if let ValueType.RegionProduct(_, backing) = actual,
                        context.layouts[product.module_index][product.index].region_field == present(field_index) {
                        let present((element, _)) = value.slice() else { throw unsupported(item.span) }
                        ValueType.from_data(backing.view(element))
                    } else { value }
                    let result = present(value)
                    body.record(id, Fact(result, present(Binding.Project(product, field_index)), none))
                    return result
                }
                if base_node.kind.is(NodeKind.Name) {
                    let member = node(parsed, child(parsed, item, 1u32)).span
                    let spelling = read bytes[member.begin as usize..member.end as usize]
                    let bits = spelling == b"BITS" || spelling == b"`BITS`"
                    let minimum = spelling == b"MIN" || spelling == b"`MIN`"
                    let maximum = spelling == b"MAX" || spelling == b"`MAX`"
                    if bits || minimum || maximum {
                        let owner = try name(bytes, parsed, base_node)
                        if let present(scalar) = primitive_scalar(owner.as_slice()), scalar.integer_width() != 0u32 {
                            let width = scalar.integer_width()
                            let value = if bits { width as u128 }
                                else if maximum { scalar.integer_mask() >> (scalar.is_signed() as u32) }
                                else if scalar.is_signed() { 1u128 << (width - 1u32) }
                                else { 0u128 }
                            let result = present(ValueType.Concrete(if bits { Scalar.U32 } else { scalar }))
                            body.record(id, Fact(result, none, present(value)))
                            return result
                        }
                    }
                }
                let expected_enum = if let present(ValueType.Enumeration(id)) = expected_value { present(id) } else { none }
                if let present(owner) = try enum_owner(context, body, base_node, expected_enum) {
                    if body.required_constant { throw unsupported(item.span) }
                    let enumeration = read context.declarations[owner.module_index].enumerations[owner.index]
                    if !enumeration.regions.is_empty() || (!enumeration.copyable && !enumeration.value_eligible) { throw unsupported(item.span) }
                    let member = node(parsed, child(parsed, item, 1u32))
                    let spelling = try name(bytes, parsed, member)
                    let present(index) = enumeration.variant_indices.get(spelling) else {
                        throw CheckError(CheckPhase.Name, member.span, "unknown enum variant")
                    }
                    let variant = read enumeration.variants[*index]
                    if !variant.types.is_empty() {
                        throw CheckError(CheckPhase.Type, member.span, "enum variant requires payload arguments")
                    }
                    let variant_binding = if enumeration.has_payloads { Binding.ConstructVariant(*index) }
                        else { Binding.EnumVariant(variant.discriminant_bits) }
                    let result = present(ValueType.Enumeration(owner))
                    body.record(id, Fact(result, present(variant_binding), none))
                    return result
                }
            }
            let scope = if qualified {
                try module_target(context, body, node(parsed, child(parsed, item, 0u32)), item.span)
            } else { context.owner.module_index }
            let identifier = try name(bytes, parsed, if qualified { node(parsed, child(parsed, item, 1u32)) } else { item })
            if !qualified, let present(found) = context.resolve(body, identifier) {
                if context.format_parameter(found.binding) {
                    throw CheckError(CheckPhase.Type, item.span, "a 'format' parameter can only be forwarded to another 'format' parameter or used as a method receiver")
                }
                let empty = [0usize; 0]
                if let Binding.DirectCallbackParameter(_) | Binding.OptionalCellParameter(_, _) = found.binding {
                    throw unsupported(item.span)
                }
                try body.check_unloaned(place_key(found.binding).or_panic(), read empty[..], item.span, reachable, LoanMode.Shared)
                if let present(ValueType.Product(id)) = found.scalar, !projecting,
                    context.declarations[id.module_index].constructors.contains_key(id.index) { throw unsupported(item.span) }
                if context.owns_value(found.scalar) {
                    return try take_owned_place(context, mut body, id, id, reachable, true)
                }
                if !projecting, let present(ValueType.MutableBytes(_)) = found.scalar {
                    throw CheckError(CheckPhase.Ownership, item.span, "mutable byte slice requires a scoped reborrow")
                }
                if let present(ValueType.ExclusiveByteDescriptor(_, _)) = found.scalar {
                    throw CheckError(CheckPhase.Ownership, item.span, "exclusive descriptor requires a scoped field reborrow")
                }
                if !projecting, let present(ValueType.AtomicPlace(_)) = found.scalar {
                    throw CheckError(CheckPhase.Ownership, item.span, "cannot move out of borrowed atomic storage")
                }
                binding = present(found.binding)
                found.scalar
            } else if let present(index) = try constant_target(context, scope, identifier, item.span) {
                let constant = context.constants[index]
                if let ConstantType.StaticAtomic(scalar, slot) = constant.ty {
                    if body.required_constant { throw unsupported(item.span) }
                    if !projecting { throw CheckError(CheckPhase.Ownership, item.span, "cannot move out of static storage") }
                    binding = present(Binding.StaticAtomic(slot))
                    present(ValueType.AtomicPlace(scalar))
                } else if let ConstantType.StaticOptionalCell(_, _) = constant.ty {
                    throw CheckError(CheckPhase.Ownership, item.span, "cannot move out of static storage")
                } else if let ConstantType.StaticProduct(_, _) | ConstantType.Deferred(_) = constant.ty {
                    throw unsupported(item.span)
                } else if let present(elements) = constant.elements {
                    if let ArrayOperand.ReadArgument = array_operand, elements.static_storage &&
                        !body.required_constant && constant.ty.scalar().is(Scalar.U8) {
                        binding = present(Binding.StaticArrayView(index))
                        present(ValueType.StaticBytes)
                    } else {
                        let ArrayOperand.Index = array_operand else { throw unsupported(item.span) }
                        present(ValueType.ConstantArray(index))
                    }
                } else {
                    binding = if !body.required_constant, let ConstantType.StaticScalar(_, slot) = constant.ty {
                        present(Binding.StaticScalar(slot))
                    } else { present(Binding.Constant(index)) }
                    present(constant.ty.value_type())
                }
            } else if !body.required_constant, let present(ValueType.Callable(contract)) = expected_value {
                let declaration = try function_target(context, scope, identifier, item.span)
                let present(index) = context.declarations[declaration.module_index].definition_ids[declaration.index] else {
                    throw unsupported(item.span)
                }
                let target = FunctionId(declaration.module_index, index)
                let signature = read context.declarations[target.module_index].functions[target.index]
                if signature.unsafe_call || signature.track_caller || signature.c_symbol.is_present() ||
                    signature.defaults.is_present() { throw unsupported(item.span) }
                let expected = read context.declarations[0usize].callables[contract]
                let effect_matches = match (signature.error, expected.error) {
                    (none, none) => true,
                    (present(actual), present(error)) => actual.is(error.value_type()),
                    _ => false
                }
                if !effect_matches || !signature.result.is_scalar(expected.result) ||
                    signature.parameters.len() != expected.parameters.len() {
                    throw CheckError(CheckPhase.Type, item.span, "function item does not match the callable contract")
                }
                for position in 0usize..expected.parameters.len() {
                    if !signature.parameters[position].is(expected.parameters[position]) {
                        throw CheckError(CheckPhase.Type, item.span, "function item does not match the callable contract")
                    }
                }
                binding = present(Binding.FunctionAddress(target))
                present(ValueType.Callable(contract))
            } else if body.required_constant && context.declarations[scope].names.contains_key(identifier) {
                throw CheckError(CheckPhase.Feature, item.span, "unsupported expression in native required constant")
            } else if context.declarations[scope].names.contains_key(identifier) {
                throw unsupported(item.span)
            } else {
                throw CheckError(CheckPhase.Name, item.span, "unresolved value")
            }
        },
        NodeKind.Group | NodeKind.DefaultValue =>
            try expression(context, mut body, child(parsed, item, 0), reachable, byte_view, false, expected_value,
                capturing, false, projecting, scoped_argument && item.kind.is(NodeKind.Group),
                if item.kind.is(NodeKind.Group) { array_operand } else { ArrayOperand.None }),
        _ => { throw unsupported(item.span) }
    }
    finish_expression(mut body, id, scalar, binding, byte_view)
}

fn statement_expression<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    id: NodeId, reachable: bool, byte_view: bool, expected_value: ValueType?): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    var binding: Binding? = none
    let scalar = match item.kind {
        NodeKind.Unsafe => {
            let outer = body.unsafe_context
            body.unsafe_context = true
            let value = try expression(context, mut body, child(parsed, item, 0), reachable, byte_view, false, expected_value)
            body.unsafe_context = outer
            value
        },
        NodeKind.Assembly => {
            if !body.unsafe_context {
                throw CheckError(CheckPhase.Unsafe, item.span, "operation requires an unsafe block or unsafe function")
            }
            if body.required_constant { throw unsupported(item.span) }
            let spec = try assembly.describe(context.source, item)
            var destinations = Set<usize>()
            for (output_id, register) in spec.outputs.as_slice() {
                let place = node(parsed, output_id)
                if !place.kind.is(NodeKind.Name) { throw unsupported(place.span) }
                let identifier = try name(bytes, parsed, place)
                let present(destination) = context.resolve(body, identifier) else {
                    throw CheckError(CheckPhase.Name, place.span, "unresolved assembly output")
                }
                let Binding.Local(slot) = destination.binding else { throw unsupported(place.span) }
                let empty = [0usize; 0]
                try body.check_unloaned(PlaceRoot(false, slot), read empty[..], place.span, reachable)
                if !destination.writable { throw CheckError(CheckPhase.Type, place.span, "assembly output requires a writable local") }
                if !destinations.insert(slot) {
                    throw CheckError(CheckPhase.Type, place.span, "assembly outputs require distinct local destinations")
                }
                let present(output) = destination.scalar else { throw unsupported(place.span) }
                let present(output_type) = body.integers.known(output) else { throw unsupported(place.span) }
                if !register.accepts(output_type) {
                    throw CheckError(CheckPhase.Feature, place.span, "operand type is not supported by the native assembly register class")
                }
                body.record(output_id, Fact(present(output), present(destination.binding), none))
            }
            var completes = true
            for (input, register, _) in spec.inputs.as_slice() {
                let at = node(parsed, input).span
                let value = try expression(context, mut body, input, reachable && completes)
                if let present(value) = value {
                    if let present(scalar) = body.integers.known(value) {
                        if !register.accepts(scalar) {
                            throw CheckError(CheckPhase.Feature, at, "operand type is not supported by the native assembly register class")
                        }
                    } else { try require_type(mut body, present(value), ValueType.Concrete(Scalar.I32), at) }
                } else { completes = false }
            }
            if completes { present(ValueType.Concrete(Scalar.Unit)) } else { none }
        },
        NodeKind.Block => {
            let mark = body.shadows.len()
            let loan_mark = body.exclusive_loans.held.len()
            let outer_initializer = body.receiver_loan_initializer
            let outer_uses = core.mem.replace(mut body.receiver_loan_uses, none)
            var result = present(ValueType.Concrete(Scalar.Unit))
            for index in item.children.begin..item.children.end {
                let id = parsed.children[index as usize]
                let statement = node(parsed, id)
                body.receiver_loan_initializer = try receiver_loan_initializer(bytes, parsed, statement)
                if body.receiver_loan_initializer.is_present() && body.receiver_loan_uses.is_none() {
                    body.receiver_loan_uses = present(receiver_loan_uses(bytes, parsed, item))
                }
                let semicolon = statement.semicolon
                let tail = !semicolon && index + 1u32 == item.children.end
                let scalar = try expression(context, mut body, id, reachable && result.is_present(),
                    byte_view && tail, false, if tail { expected_value } else { none })
                if let present(expiring) = body.receiver_loan_expirations.remove(id.index) {
                    for slot in expiring.as_slice() { body.exclusive_loans.release(slot) }
                }
                if result.is_present() {
                    result = if scalar.is_present() && semicolon { present(ValueType.Concrete(Scalar.Unit)) } else { scalar }
                }
            }
            body.receiver_loan_initializer = outer_initializer
            body.receiver_loan_uses = take outer_uses
            body.restore_scope(mark)
            body.exclusive_loans.release_to(loan_mark)
            result
        },
        NodeKind.Binding => {
            let pattern_id = child(parsed, item, 0u32)
            let pattern = node(parsed, pattern_id)
            let count = item.children.end - item.children.begin
            let op = try operator_span(parsed, item)
            let writable = read bytes[op.begin as usize..op.end as usize] == b"var"
            let has_else = count >= 3u32 && node(parsed, child(parsed, item, count - 1u32)).kind.is(NodeKind.LetElse)
            if has_else {
                if writable || count < 3u32 || count > 4u32 { throw unsupported(item.span) }
                let else_node = node(parsed, child(parsed, item, count - 1u32))
                let else_block = child(parsed, else_node, 0u32)
                let initializer = child(parsed, item, count - 2u32)
                let annotation = if count == 4u32 {
                    let syntax = node(parsed, child(parsed, item, 1u32))
                    let value = try signature_type(context.sources, context.declarations, context.layouts, context.mounts,
                        context.libraries, context.owner.module_index, syntax, true, false, false, true)
                    present(ValueType.from_data(value))
                } else { none }
                let view = if let present(expected) = annotation { expected.is_byte_view() } else { false }
                let actual = try expression(context, mut body, initializer, reachable, view, false, annotation)
                let scalar = if let present(expected) = annotation {
                    try require_type(mut body, actual, expected, item.span)
                    present(expected)
                } else { actual }
                let fallback = try expression(context, mut body, else_block, reachable && actual.is_present())
                if fallback.is_present() {
                    throw CheckError(CheckPhase.Type, node(parsed, else_block).span, "let-else fallback must diverge")
                }
                if let present(value) = scalar {
                    match value {
                        ValueType.Optional(payload) => {
                            let arity = pattern.children.end - pattern.children.begin
                            if !pattern.kind.is(NodeKind.PatternVariant) || arity == 0u32 { throw unsupported(pattern.span) }
                            let tag = node(parsed, child(parsed, pattern, 0u32)).span
                            let alternate = try optional_pattern(read bytes[tag.begin as usize..tag.end as usize], arity, pattern.span)
                            let index = if !alternate {
                                try bind_variant_payload(context, mut body, pattern, payload.value_type(), true)
                            } else { none }
                            body.record(pattern_id, Fact(none, present(Binding.TaggedPattern(alternate, index)), none))
                        },
                        ValueType.Outcome(outcome) => {
                            let arity = pattern.children.end - pattern.children.begin
                            if !pattern.kind.is(NodeKind.PatternVariant) || arity != 2u32 { throw unsupported(pattern.span) }
                            let tag = node(parsed, child(parsed, pattern, 0u32)).span
                            let spelling = read bytes[tag.begin as usize..tag.end as usize]
                            if spelling != b"success" && spelling != b"failure" { throw unsupported(pattern.span) }
                            let alternate = spelling == b"failure"
                            let ty = if alternate { outcome.err.value_type() } else { outcome.ok.value_type() }
                            let index = try bind_variant_payload(context, mut body, pattern, ty, true)
                            body.record(pattern_id, Fact(none, present(Binding.TaggedPattern(alternate, index)), none))
                        },
                        ValueType.Enumeration(owner) => {
                            let _ = try pattern_variant(context, mut body, pattern_id, owner, true, false)
                        },
                        _ => { throw unsupported(pattern.span) }
                    }
                    binding = present(Binding.LetElse)
                }
                let result = if actual.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
                body.record(id, Fact(result, binding, none))
                return result
            }
            let wildcard = pattern.kind.is(NodeKind.PatternWildcard)
            let tuple = pattern.kind.is(NodeKind.PatternTuple)
            if !wildcard && !tuple && !pattern.kind.is(NodeKind.Name) { throw unsupported(pattern.span) }
            if tuple && writable { throw unsupported(pattern.span) }
            if count < 2u32 || count > 3u32 { throw unsupported(item.span) }
            let initializer = child(parsed, item, count - 1u32)
            let annotation = if count == 3u32 {
                let syntax = node(parsed, child(parsed, item, 1u32))
                if syntax.kind.is(NodeKind.TypeArray) {
                    present(ValueType.Array(try scalar_array_annotation(bytes, parsed, syntax)))
                } else {
                    let value = try signature_type(context.sources, context.declarations, context.layouts, context.mounts,
                        context.libraries, context.owner.module_index, syntax, true, false, false, true)
                    present(ValueType.from_data(value))
                }
            } else { none }
            let index = body.local_count
            if !wildcard && !tuple { body.local_count += 1usize }
            let view = if let present(expected) = annotation { expected.is_byte_view() } else { false }
            let ignored = if wildcard { try checked_place(context, mut body, initializer) } else { none }
            let discard_place = if let present(place) = ignored.as_view() {
                !context.owns_value(place.target.scalar) &&
                    !(if let present(ValueType.Outcome(_)) = place.target.scalar { true } else { false })
            } else { false }
            let actual = if discard_place, let present(place) = take ignored {
                binding = present(Binding.DiscardPlace)
                place.target.scalar
            } else { try expression(context, mut body, initializer, reachable, view, false, annotation) }
            let scalar = if let present(expected) = annotation {
                try require_type(mut body, actual, expected, item.span)
                present(expected)
            } else { actual }
            if tuple {
                if let present(value) = scalar {
                    if let ValueType.ReadProduct(_) = value { throw unsupported(pattern.span) }
                    let ValueType.Product(product) = value else {
                        throw CheckError(CheckPhase.Type, pattern.span, "tuple pattern requires a tuple value")
                    }
                    try bind_copy_tuple_pattern(context, mut body, pattern_id, product)
                    binding = present(Binding.TuplePattern)
                }
                let result = if actual.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
                body.record(id, Fact(result, binding, none))
                return result
            }
            if let present(ValueType.ReadByteProduct(_)) = scalar { throw unsupported(item.span) }
            let local_type = if let present(ValueType.MutReceiverResult(product)) = scalar {
                let loan_local = index
                let _ = body.receiver_loan_locals.insert(loan_local)
                if reachable {
                    let identifier = try name(bytes, parsed, pattern)
                    let present(uses) = body.receiver_loan_uses.as_view() else { throw unsupported(item.span) }
                    let end = if let present(statement) = uses.get(identifier), *statement > id.index { *statement } else { id.index }
                    body.expire_receiver_loan_at(end)
                }
                present(ValueType.Product(product))
            } else { scalar }
            if let present(ValueType.MutReceiverResult(_)) = scalar {}
            else if let present(ValueType.Array(_)) = scalar {
                if !wildcard {
                    let addressed = index
                    let _ = body.addressed_locals.insert(addressed)
                }
            } else if writable, let present(actual) = scalar {
                if let ValueType.Product(product) = actual {
                    if context.owns_value(scalar) &&
                        !context.declarations[product.module_index].constructors.contains_key(product.index) {
                        throw unsupported(item.span)
                    }
                    if !wildcard {
                        let addressed = index
                        let _ = body.addressed_locals.insert(addressed)
                    }
                }
                else if actual.is_non_scalar() || context.owns_value(scalar) { throw unsupported(item.span) }
            }
            if !wildcard {
                let identifier = try name(bytes, parsed, pattern)
                body.bind_local(take identifier, Local(local_type, Binding.Local(index), writable))
                binding = present(Binding.Local(index))
            }
            if actual.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
        },
        NodeKind.Assign => {
            let operator = try operator_span(parsed, item)
            let spelling = read bytes[operator.begin as usize..operator.end as usize]
            let simple = spelling == b"="
            if !simple && spelling != b"+=" && spelling != b"-=" && spelling != b"*=" &&
                spelling != b"/=" && spelling != b"%=" { throw unsupported(operator) }
            let lhs = child(parsed, item, 0)
            let rhs = child(parsed, item, 1)
            let target = node(parsed, ungroup(parsed, lhs))
            if let present((source, payload)) = try optional_cell_deref(context, body, lhs, body.unsafe_context) {
                if !simple { throw unsupported(operator) }
                let expected = ValueType.Optional(mettle_types.CopyPayload.Product(payload))
                let actual = try expression(context, mut body, rhs, reachable, false, false, present(expected))
                try require_type(mut body, actual, expected, target.span)
                let result = if actual.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
                body.record(id, Fact(result, present(Binding.ReplaceOptionalCell(source, payload)), none))
                return result
            }
            if let present((product, member, expected)) = try constructor_field(context, body, target) {
                if !simple { throw unsupported(operator) }
                let actual = try expression(context, mut body, rhs, reachable, false, false, present(expected))
                try require_type(mut body, actual, expected, target.span)
                let result = if actual.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
                body.record(id, Fact(result, present(Binding.InitializeResultField(product, member)), none))
                return result
            }
            let actual = try expression(context, mut body, rhs, reachable)
            var target = node(parsed, lhs)
            while target.kind.is(NodeKind.Group) { target = node(parsed, child(parsed, target, 0u32)) }
            if target.kind.is(NodeKind.Index) {
                let base = child(parsed, target, 0u32)
                let present(place) = try checked_place(context, mut body, base) else { throw unsupported(target.span) }
                let indexed = match place.target.scalar {
                    present(ValueType.Array(_)) => Binding.ArrayIndex(true),
                    present(ValueType.MutableBytes(_)) => Binding.MutableSliceIndex,
                    present(ValueType.BorrowedBytes | ValueType.StaticBytes | ValueType.TrackedSlice(SliceElement.Byte, _)) =>
                        throw CheckError(CheckPhase.Ownership, target.span, "cannot write through a read slice"),
                    _ => throw unsupported(target.span)
                }
                let expected = try expression(context, mut body, lhs, reachable && actual.is_present())
                try body.check_unloaned(place.path.root, place.path.fields.as_slice(), target.span, reachable && actual.is_present())
                if place.read_only { throw CheckError(CheckPhase.Ownership, target.span, "cannot write through a read parameter") }
                if !place.target.writable {
                    throw CheckError(CheckPhase.Type, target.span, "cannot assign immutable binding more than once")
                }
                if let present(ty) = expected {
                    try require_type(mut body, actual, ty, item.span)
                    if !simple, let present(scalar) = body.integers.known(ty), scalar.integer_width() == 0u32 {
                        throw CheckError(CheckPhase.Type, item.span, "operator is not available for this scalar type")
                    }
                }
                let result = if actual.is_present() && expected.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
                body.record(id, Fact(result, present(indexed), none))
                return result
            }
            let present(place) = try checked_place(context, mut body, lhs) else {
                if target.kind.is(NodeKind.Name) {
                    if let present(index) = try constant_target(context, context.owner.module_index,
                        try name(bytes, parsed, target), target.span),
                        let ConstantType.StaticScalar(_, _) | ConstantType.StaticAtomic(_, _) | ConstantType.StaticOptionalCell(_, _) = context.constants[index].ty {
                        throw CheckError(CheckPhase.Ownership, target.span, "cannot write to immutable static storage")
                    }
                    throw CheckError(CheckPhase.Name, target.span, "unresolved value")
                }
                throw unsupported(target.span)
            }
            let found = place.target
            try body.check_unloaned(place.path.root, place.path.fields.as_slice(), target.span, reachable && actual.is_present())
            if place.read_only {
                throw CheckError(CheckPhase.Ownership, target.span, "cannot write through a read parameter")
            }
            if place.path.fields.is_empty() {
                if context.owns_value(found.scalar) { throw unsupported(target.span) }
                if let present(ValueType.Product(id)) = found.scalar,
                    context.declarations[id.module_index].constructors.contains_key(id.index) { throw unsupported(target.span) }
            }
            if let present(expected) = found.scalar {
                try require_type(mut body, actual, expected, item.span)
                if !simple {
                    if expected.is_non_scalar() { throw unsupported(operator) }
                    if let present(scalar) = body.integers.known(expected), scalar.integer_width() == 0u32 {
                        throw CheckError(CheckPhase.Type, item.span, "operator is not available for this scalar type")
                    }
                }
            } else if actual.is_present() {
                throw CheckError(CheckPhase.Type, item.span, "assignment requires a value of type Never")
            }
            if !found.writable {
                throw CheckError(CheckPhase.Type, item.span, "cannot assign immutable binding more than once")
            }
            if let present(ValueType.Optional(_) | ValueType.StaticText | ValueType.Callable(_) | ValueType.Pointer(_)) = found.scalar { throw unsupported(target.span) }
            binding = present(found.binding)
            if actual.is_present() && found.scalar.is_present() { present(ValueType.Concrete(Scalar.Unit)) } else { none }
        },
        NodeKind.Return => {
            let signature = read context.declarations[context.owner.module_index].functions[context.owner.index]
            if signature.result_source.is_none(), let DataType.ProductPlace(_) = signature.result {
                if item.children.begin != item.children.end {
                    throw CheckError(CheckPhase.Type, item.span, "a constructor cannot return a value")
                }
                body.record(id, Fact(none, none, none))
                return none
            }
            let expected = signature.result
            let cell_source = if let present(source) = signature.result_source,
                let DataType.ReadOptionalCell(_) = signature.parameters[source] { present(source) } else { none }
            let outer_match = body.cell_return_match
            let actual = if item.children.begin == item.children.end {
                present(ValueType.Concrete(Scalar.Unit))
            } else {
                let operand = child(parsed, item, 0u32)
                if cell_source.is_present() { body.cell_return_match = cell_result_match(parsed, operand) }
                try expression(context, mut body, operand, reachable, expected.is(DataType.StaticBytes),
                    false, present(ValueType.from_result(expected)))
            }
            if reachable && body.loop_isolation.is_none() {
                try require_type(mut body, actual, ValueType.from_result(expected), item.span)
                if actual.is_present() {
                    match expected {
                        DataType.ReadByteProduct(_) | DataType.BorrowedBytes =>
                            try require_byte_result_source(context, body, child(parsed, item, 0u32), signature.result_source),
                        DataType.ReadProductPlace(_) => {
                            if let present(source) = cell_source {
                                try require_cell_result_source(parsed, body, child(parsed, item, 0u32), source)
                            }
                        },
                        _ => {}
                    }
                }
            }
            body.cell_return_match = outer_match
            none
        },
        NodeKind.Throw | NodeKind.Success | NodeKind.Failure | NodeKind.Present | NodeKind.None =>
            try tagged_expression(context, mut body, item, reachable, expected_value),
        NodeKind.Capture => {
            var operand = child(parsed, item, 0u32)
            while node(parsed, operand).kind.is(NodeKind.Group) {
                operand = child(parsed, node(parsed, operand), 0u32)
            }
            if !node(parsed, operand).kind.is(NodeKind.Call) { throw unsupported(item.span) }
            let outer = body.propagating
            let previous = body.effect
            body.propagating = true
            body.effect = none
            let result = try expression(context, mut body, child(parsed, item, 0u32), reachable, false, false, none, true)
            if body.effect.is_present() { throw unsupported(item.span) }
            body.propagating = outer
            body.effect = previous
            let present(call) = body.expressions[operand.index as usize - body.first] else { throw unsupported(item.span) }
            let captures = if let present(Binding.CaptureCall(_, _, _) | Binding.IndirectCall(IndirectEffect.Capture)) = call.binding {
                true
            } else if !body.specializations.is_empty() {
                let pending = read body.specializations[body.specializations.len() - 1usize]
                if let SpecializedEffect.Capture(_) = pending.effect { pending.call.index == operand.index }
                else { false }
            } else { false }
            if !captures {
                throw CheckError(CheckPhase.Effects, item.span, "try/capture requires a typed throwing expression")
            }
            result
        },
        NodeKind.Try => {
            let outer = body.propagating
            let previous = body.effect
            body.propagating = true
            body.effect = none
            let result = try expression(context, mut body, child(parsed, item, 0u32), reachable, byte_view, false, expected_value)
            let caught = body.effect
            if let present(effect) = caught {
                let declared = context.declarations[context.owner.module_index].functions[context.owner.index].error
                if let present(error) = declared, error.is(effect) {} else {
                    throw CheckError(CheckPhase.Effects, item.span, "propagated error must match the declared throws type")
                }
                body.propagating = outer
                body.effect = previous
                if outer { try body.add_effect(effect, item.span) }
                result
            } else if let present(ValueType.Outcome(outcome)) = result {
                let effect = outcome.err.value_type()
                let declared = context.declarations[context.owner.module_index].functions[context.owner.index].error
                if let present(error) = declared, error.is(effect) {} else {
                    throw CheckError(CheckPhase.Effects, item.span, "propagated error must match the declared throws type")
                }
                body.propagating = outer
                body.effect = previous
                if outer { try body.add_effect(effect, item.span) }
                binding = present(Binding.UnwrapOutcome(outcome))
                present(ValueType.from_data(outcome.ok.value_type()))
            } else {
                body.propagating = outer
                body.effect = previous
                throw CheckError(CheckPhase.Effects, item.span, "try/capture requires a typed throwing expression")
            }
        },
        _ => { throw unsupported(item.span) }
    }
    finish_expression(mut body, id, scalar, binding, byte_view)
}

fn control_expression<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    id: NodeId, reachable: bool, byte_view: bool, expected_value: ValueType?,
    pattern_conditions: bool, loop_patterns: bool): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    var binding: Binding? = none
    let scalar = match item.kind {
        NodeKind.Condition => {
            if !pattern_conditions { throw unsupported(item.span) }
            let input = try expression(context, mut body, child(parsed, item, 1u32), reachable)
            let pattern = child(parsed, item, 0u32)
            let alternatives = node(parsed, pattern)
            if loop_patterns && alternatives.kind.is(NodeKind.PatternVariant) &&
                alternatives.children.end - alternatives.children.begin == 2u32 {
                let tag = node(parsed, child(parsed, alternatives, 0u32)).span
                if read bytes[tag.begin as usize..tag.end as usize] == b"present" {
                    if input.is_none() {
                        let subpattern = node(parsed, child(parsed, alternatives, 1u32))
                        if !subpattern.kind.is(NodeKind.PatternWildcard) { throw unsupported(subpattern.span) }
                        body.record(id, Fact(none, present(Binding.OptionalPattern(none)), none))
                        return none
                    }
                    let present(ValueType.Optional(payload)) = input else {
                        throw CheckError(CheckPhase.Type, alternatives.span, "present pattern requires an optional value")
                    }
                    if context.owns_value(input) { throw unsupported(alternatives.span) }
                    let index = try bind_variant_payload(context, mut body, alternatives, payload.value_type())
                    body.record(id, Fact(present(ValueType.Concrete(Scalar.Bool)), present(Binding.OptionalPattern(index)), none))
                    return present(ValueType.Concrete(Scalar.Bool))
                }
            }
            let owner = try pattern_enum(input, item.span)
            if alternatives.kind.is(NodeKind.PatternOr) {
                for position in alternatives.children.begin..alternatives.children.end {
                    let _ = try pattern_variant(context, mut body, parsed.children[position as usize], owner)
                }
            } else {
                let _ = try pattern_variant(context, mut body, pattern, owner)
            }
            present(ValueType.Concrete(Scalar.Bool))
        },
        NodeKind.Conditions => {
            var active = true
            var can_skip = false
            var completes = true
            for index in item.children.begin..item.children.end {
                let id = parsed.children[index as usize]
                let span = node(parsed, id).span
                let clause = try expression(context, mut body, id, reachable && active, false, pattern_conditions, none, false, loop_patterns)
                if let present(value) = clause, !body.integers.unify(value, ValueType.Concrete(Scalar.Bool)) {
                    throw CheckError(CheckPhase.Type, span, "conditional clause must be bool")
                }
                if active {
                    if clause.is_none() && !can_skip { completes = false }
                    let literal = literal_condition(context.source, id)
                    active = clause.is_present() && literal != present(false)
                    can_skip = can_skip || literal != present(true)
                }
            }
            if completes { present(ValueType.Concrete(Scalar.Bool)) } else { none }
        },
        NodeKind.While | NodeKind.Loop => {
            let label_node = loop_label(parsed, item)
            let offset = if label_node.is_present() { 1u32 } else { 0u32 }
            let conditional = item.kind.is(NodeKind.While)
            let isolation = body.loop_isolation
            if !reachable { body.loop_isolation = present(body.loops.len()) }
            let result = if conditional { present(ValueType.Concrete(Scalar.Unit)) } else { none }
            body.loops.push(LoopScope(id, label_node, result, false, false))
            let mark = body.shadows.len()
            let (condition_completes, literal) = if conditional {
                let condition = child(parsed, item, offset)
                let scalar = try expression(context, mut body, condition, true, false, true, none, false, true)
                try require_type(mut body, scalar, ValueType.Concrete(Scalar.Bool), item.span)
                (scalar.is_present(), literal_condition(context.source, condition))
            } else { (true, present(true)) }
            let _ = try expression(context, mut body, parsed.children[(item.children.end - 1u32) as usize],
                condition_completes && literal != present(false))
            body.restore_scope(mark)
            let scope = body.loops.pop().or_panic()
            body.loop_isolation = isolation
            if scope.exits || (condition_completes && literal != present(true)) { scope.result } else { none }
        },
        NodeKind.For => {
            let label_node = loop_label(parsed, item)
            let offset = if label_node.is_present() { 1u32 } else { 0u32 }
            let pattern = node(parsed, child(parsed, item, offset))
            let wildcard = pattern.kind.is(NodeKind.PatternWildcard)
            if !wildcard && !pattern.kind.is(NodeKind.Name) { throw unsupported(pattern.span) }
            let input = child(parsed, item, offset + 1u32)
            let source = node(parsed, input)
            let unit = present(ValueType.Concrete(Scalar.Unit))
            body.loops.push(LoopScope(id, label_node, unit, false, true))
            let loan_mark = body.exclusive_loans.held.len()
            let element = if source.kind.is(NodeKind.Range) {
                if source.children.end - source.children.begin != 2u32 { throw unsupported(source.span) }
                let lower = try expression(context, mut body, child(parsed, source, 0), reachable)
                let upper = try expression(context, mut body, child(parsed, source, 1), reachable && lower.is_present())
                if let present(first) = lower, let present(last) = upper {
                    if first.is_non_scalar() { throw unsupported(source.span) }
                    try require_type(mut body, upper, first, source.span)
                    if let present(scalar) = body.integers.known(last), scalar.integer_width() == 0u32 {
                        throw CheckError(CheckPhase.Type, source.span, "range bounds must be integers")
                    }
                    lower
                } else { none }
            } else {
                var operand = ungroup(parsed, input)
                let outer = node(parsed, operand)
                if outer.kind.is(NodeKind.Unary) {
                    let operation = try operator_span(parsed, outer)
                    if read bytes[operation.begin as usize..operation.end as usize] != b"read" { throw unsupported(outer.span) }
                    operand = ungroup(parsed, child(parsed, outer, 0u32))
                }
                let present(place) = try checked_place(context, mut body, operand) else { throw unsupported(source.span) }
                let present(ValueType.Array(array)) = place.target.scalar else { throw unsupported(source.span) }
                try loan_place(mut body, place, input, operand, source.span, reachable, LoanMode.Shared)
                present(ValueType.Concrete(array.element))
            }
            body.loops[body.loops.len() - 1usize].in_range = false
            let mark = body.shadows.len()
            if !wildcard {
                let identifier = try name(bytes, parsed, pattern)
                let index = body.local_count
                body.local_count += 1usize
                body.bind_local(take identifier, Local(element, Binding.Local(index), false))
                binding = present(Binding.Local(index))
            }
            let _ = try expression(context, mut body, child(parsed, item, offset + 2u32),
                reachable && element.is_present())
            body.restore_scope(mark)
            body.exclusive_loans.release_to(loan_mark)
            let _ = body.loops.pop().or_panic()
            if element.is_present() { unit } else { none }
        },
        NodeKind.Break | NodeKind.Continue => {
            let label_node = loop_label(parsed, item)
            let target = try loop_target(context.source, body.loops, item, label_node)
            if body.loops[target].in_range { throw unsupported(item.span) }
            binding = present(Binding.Loop(body.loops[target].id))
            if item.kind.is(NodeKind.Break) {
                let offset = if label_node.is_present() { 1u32 } else { 0u32 }
                let actual = if item.children.begin + offset == item.children.end {
                    present(ValueType.Concrete(Scalar.Unit))
                } else { try expression(context, mut body, child(parsed, item, offset), reachable) }
                let expected = body.loops[target].result
                if let present(value) = expected {
                    try require_type(mut body, actual, value, item.span)
                } else { body.loops[target].result = actual }
                let isolation = body.loop_isolation
                if reachable && actual.is_present() && target >= isolation.or(0usize) {
                    body.loops[target].exits = true
                }
            }
            none
        },
        NodeKind.Match => try check_match(context, mut body, id, item, reachable, byte_view, expected_value),
        NodeKind.If => {
            let condition = child(parsed, item, 0)
            let condition_span = node(parsed, condition).span
            let condition_type = try expression(context, mut body, condition, reachable, false, true)
            if let present(value) = condition_type, !body.integers.unify(value, ValueType.Concrete(Scalar.Bool)) {
                throw CheckError(CheckPhase.Type, condition_span, "if condition must be bool")
            }
            let consequent = child(parsed, item, 1)
            let consequent_span = node(parsed, consequent).span
            let literal = literal_condition(context.source, condition)
            let live = reachable && condition_type.is_present()
            let result = try expression(context, mut body, consequent, live && literal != present(false), byte_view, false, expected_value)
            let alternative = if item.children.end - item.children.begin == 3u32 {
                try expression(context, mut body, child(parsed, item, 2), live && literal != present(true), byte_view, false, expected_value)
            } else { present(ValueType.Concrete(Scalar.Unit)) }
            var joined = if result.is_present() { result } else { alternative }
            if let present(left) = result, let present(right) = alternative, !body.integers.unify(left, right) {
                joined = join_view_types(left, right)
                if joined.is_none() {
                    throw CheckError(CheckPhase.Type, consequent_span, "if branches must have the same result type")
                }
            }
            if condition_type.is_none() || (literal == present(true) && result.is_none()) ||
                (literal == present(false) && alternative.is_none()) { none }
            else { joined }
        },
        _ => { throw unsupported(item.span) }
    }
    if let present(ValueType.Array(_)) = scalar,
        item.kind.is(NodeKind.If) || item.kind.is(NodeKind.Match) || item.kind.is(NodeKind.Loop) {
        throw unsupported(item.span)
    }
    finish_expression(mut body, id, scalar, binding, byte_view)
}

fn ref_cell_new_root<region r>(read context: Context<region r>, callee: SyntaxNode): List<u8>? throws CheckError {
    let parsed = read context.source.syntax
    if !callee.kind.is(NodeKind.Field) { return none }
    let member = node(parsed, child(parsed, callee, 1u32))
    let bytes = context.source.bytes.as_slice()
    if (try name(bytes, parsed, member)).as_slice() != b"new" { return none }
    let owner = node(parsed, child(parsed, callee, 0u32))
    try intrinsic_root(context, owner, b"RefCell", b"cell")
}

fn ref_cell_constructor<region r>(read context: Context<region r>, mut body: Body, callee: SyntaxNode,
    arguments: SyntaxNode, id: NodeId, reachable: bool, expected: ValueType?): bool throws CheckError {
    let parsed = read context.source.syntax
    let present(root) = take try ref_cell_new_root(context, callee) else { return false }
    if !unshadowed_core(context, body, root) { return false }
    let present(mounted) = context.libraries.get(root) else { return false }
    let core = *mounted
    if arguments.children.end - arguments.children.begin != 1u32 {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    let argument = child(parsed, arguments, 0u32)
    let span = node(parsed, argument).span
    let expected_payload = if let present(ValueType.Product(cell)) = expected, cell.module_index == core,
        ref_cell_payload(context.declarations, context.layouts, cell).is_present() {
        let fields = read context.layouts[core][cell.index].fields
        present(try value_field_type(fields[1usize].field_type, span))
    } else { none }
    let actual = try consuming_operand(context, mut body, argument, reachable, expected_payload)
    let present(value) = actual else {
        body.record(id, Fact(none, none, none))
        return true
    }
    if let present(ty) = expected_payload { try require_type(mut body, actual, ty, span) }
    let payload = match value {
        ValueType.Product(product) => Pointee.Product(product),
        ValueType.Enumeration(enumeration) => Pointee.Enumeration(enumeration),
        ValueType.Concrete(scalar) => Pointee.Scalar(scalar),
        ValueType.Integer(_) => {
            let scalar = body.integers.known(value).or(Scalar.I32)
            try require_type(mut body, actual, ValueType.Concrete(scalar), span)
            Pointee.Scalar(scalar)
        },
        _ => { throw unsupported(span) }
    }
    let present(cell) = context.declarations[core].ref_cells.get(payload.identity_key()) else {
        body.product_demand = present(ProductDemand.RefCell(core, payload, span))
        throw unsupported(span)
    }
    if !owned_product_value(context.declarations, context.layouts, *cell) { throw unsupported(span) }
    body.record(id, Fact(present(ValueType.Product(*cell)), present(Binding.ConstructRefCell(*cell)), none))
    true
}

fn call_expression<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    id: NodeId, reachable: bool, byte_view: bool, expected_value: ValueType?, capturing: bool,
    projecting: bool, scoped_argument: bool): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    var binding: Binding? = none
    let scalar = {
        let callee = node(parsed, child(parsed, item, 0))
        let arguments = node(parsed, child(parsed, item, 1))
        let callee_id = child(parsed, item, 0u32)
        if !body.required_constant && try ref_cell_constructor(context, mut body, callee, arguments, id, reachable, expected_value) {
            if capturing { throw unsupported(item.span) }
            return checked_fact(body, id).or_panic().scalar
        }
        if !body.required_constant && callee.kind.is(NodeKind.Name),
            let present(found) = context.resolve(body, try name(bytes, parsed, callee)),
            let Binding.DirectCallbackParameter(target) = found.binding {
            if capturing { throw unsupported(item.span) }
            if arguments.children.begin != arguments.children.end {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            let result = context.declarations[target.module_index].functions[target.index].result
            let value = if result.is_scalar(Scalar.Never) { none } else { present(ValueType.from_result(result)) }
            return finish_expression(mut body, id, value, present(Binding.Function(target)), byte_view)
        }
        let indirect = if body.required_constant { false }
            else if callee.kind.is(NodeKind.Name), let present(found) = context.resolve(body, try name(bytes, parsed, callee)) {
                if let present(ValueType.Callable(_)) = found.scalar { true } else { false }
            } else { callee.kind.is(NodeKind.Group) }
        if indirect {
            let target = try expression(context, mut body, callee_id, reachable)
            let present(ValueType.Callable(contract)) = target else {
                throw CheckError(CheckPhase.Type, callee.span, "expression is not callable")
            }
            let signature = read context.declarations[0usize].callables[contract]
            if (arguments.children.end - arguments.children.begin) as usize != signature.parameters.len() {
                throw CheckError(CheckPhase.Type, item.span, "function argument count does not match its parameters")
            }
            let mark = body.exclusive_loans.held.len()
            var completes = true
            for position in 0usize..signature.parameters.len() {
                let argument = child(parsed, arguments, position as u32)
                completes = (try call_argument(context, mut body, argument, reachable && completes,
                    signature.parameters[position])) && completes
            }
            if reachable && completes { try body.exclusive_loans.check_activation(mark, callee.span) }
            body.exclusive_loans.release_to(mark)
            var mode = IndirectEffect.Plain
            var value = ValueType.Concrete(signature.result)
            if let present(error) = signature.error {
                if capturing {
                    value = ValueType.Outcome(OutcomeType(EffectPayload.Scalar(signature.result), error.as_effect()))
                    mode = IndirectEffect.Capture
                } else {
                    if !body.propagating {
                        throw CheckError(CheckPhase.Effects, item.span, "throwing call requires try or capture")
                    }
                    try body.add_effect(error.value_type(), item.span)
                    mode = IndirectEffect.Propagate(error.value_type())
                }
            }
            let result = if completes { present(value) } else { none }
            body.record(id, Fact(result, present(Binding.IndirectCall(mode)), none))
            return result
        }
        let path = if callee.kind.is(NodeKind.GenericApply) { node(parsed, child(parsed, callee, 0u32)) } else { callee }
        let intrinsic_scope = macro_reference_scope(context.source, path.span.begin)
        if try intrinsic_path(context, body, path, b"black_box", intrinsic_scope, b"hint") {
            if body.required_constant {
                throw CheckError(CheckPhase.Feature, item.span, "unsupported expression in native required constant")
            }
            if arguments.children.end - arguments.children.begin != 1u32 {
                throw CheckError(CheckPhase.Type, arguments.span, "primitive operation requires exactly one operand")
            }
            let explicit = if callee.kind.is(NodeKind.GenericApply) {
                let types = node(parsed, child(parsed, callee, 1u32))
                if types.children.end - types.children.begin != 1u32 {
                    throw CheckError(CheckPhase.Type, types.span, "primitive operation requires one type argument")
                }
                let annotation = try generic_type_argument(parsed, child(parsed, types, 0u32))
                let ty = try signature_type(context.sources, context.declarations, context.layouts, context.mounts, context.libraries,
                    context.owner.module_index, annotation, true, false, false, true)
                present(ValueType.from_data(ty))
            } else { none }
            let argument = child(parsed, arguments, 0u32)
            if node(parsed, argument).kind.is(NodeKind.NamedArgument) { throw unsupported(node(parsed, argument).span) }
            let value = try expression(context, mut body, argument, reachable, false, false,
                if explicit.is_present() { explicit } else { expected_value })
            if let present(required) = explicit {
                try require_type(mut body, value, required, node(parsed, argument).span)
            }
            body.record(id, Fact(value, present(Binding.BlackBox(argument)), none))
            return value
        }
        if !body.required_constant && callee.kind.is(NodeKind.GenericApply) {
            let access = if try intrinsic_path(context, body, path, b"null_mut", intrinsic_scope, b"ptr") { present(PointerAccess.Mut) }
                else if try intrinsic_path(context, body, path, b"null", intrinsic_scope, b"ptr") { present(PointerAccess.Read) }
                else { none }
            if let present(access) = access {
                let types = node(parsed, child(parsed, callee, 1u32))
                if types.children.end - types.children.begin != 1u32 || arguments.children.begin != arguments.children.end {
                    throw CheckError(CheckPhase.Type, callee.span, "null pointer construction requires one type argument and no operands")
                }
                let argument = node(parsed, child(parsed, types, 0u32))
                if !argument.kind.is(NodeKind.TypeArgument) || argument.operation.is_present() ||
                    argument.children.end - argument.children.begin != 1u32 { throw unsupported(argument.span) }
                let annotation = node(parsed, child(parsed, argument, 0u32))
                let target = try product_pointee(context.sources, context.declarations, context.mounts, context.libraries,
                    context.owner.module_index, none, annotation)
                if !thin_pointee(target, context.layouts) { throw unsupported(annotation.span) }
                let result = present(ValueType.Pointer(mettle_types.ThinPointer(access, target)))
                body.record(id, Fact(result, present(Binding.NullPointer), none))
                return result
            }
        }
        if !body.required_constant && try byte_pointer_intrinsic(context, mut body, id, callee, path, arguments, reachable) {
            return checked_fact(body, id).or_panic().scalar
        }
        if !body.required_constant && callee.kind.is(NodeKind.GenericApply),
            let present(method) = try pointer_method(context, body, callee, path) {
            let input = try expression(context, mut body, child(parsed, path, 0u32), reachable)
            let result = try check_pointer_method(context, mut body, method, callee, path, arguments, input, reachable)
            body.record(id, Fact(result, present(method), none))
            return result
        }
        let mark = body.exclusive_loans.held.len()
        var instance: FunctionId? = none
        var value_receiver = false
        if callee.kind.is(NodeKind.Field) {
            if try raw_witness_call(context, mut body, id, callee, arguments, reachable, mark) {
                return checked_fact(body, id).or_panic().scalar
            }
            let member = node(parsed, child(parsed, callee, 1u32))
            let base = child(parsed, callee, 0u32)
            let receiver_node = node(parsed, base)
            let spelling = read bytes[member.span.begin as usize..member.span.end as usize]
            let integer_method = if spelling == b"trailing_zeros" { present(IntegerMethod.TrailingZeros) }
                else if spelling == b"wrapping_add" { present(IntegerMethod.WrappingAdd) }
                else if spelling == b"wrapping_sub" { present(IntegerMethod.WrappingSub) }
                else if spelling == b"wrapping_mul" { present(IntegerMethod.WrappingMul) }
                else if spelling == b"rotate_right" { present(IntegerMethod.RotateRight) } else { none }
            let empty = spelling == b"is_empty"
            let view_measure = !body.required_constant && (spelling == b"len" || empty)
            let integer_bytes = !body.required_constant && spelling == b"to_be_bytes"
            let is_local_receiver = try field_value_base(context, body, receiver_node)
            let atomic_method = spelling == b"load" || spelling == b"compare_exchange"
            let static_receiver = if !is_local_receiver && atomic_method && receiver_node.kind.is(NodeKind.Name) {
                if let present(constant) = try constant_target(context, context.owner.module_index,
                    try name(bytes, parsed, receiver_node), receiver_node.span),
                    let ConstantType.StaticAtomic(_, _) = context.constants[constant].ty { true } else { false }
            } else { false }
            let enum_receiver = if !is_local_receiver && !body.required_constant && receiver_node.kind.is(NodeKind.Field),
                let present(enumeration) = try enum_owner(context, body, node(parsed, child(parsed, receiver_node, 0u32))) {
                let variant = node(parsed, child(parsed, receiver_node, 1u32))
                let variants = read context.declarations[enumeration.module_index].enumerations[enumeration.index].variant_indices
                variants.contains_key(try name(bytes, parsed, variant))
            } else { false }
            let is_value = if static_receiver || is_local_receiver || enum_receiver { true }
                else if integer_method.is_present() || integer_bytes {
                    let qualified = receiver_node.kind.is(NodeKind.Field)
                    let scope = if qualified {
                        try module_target(context, body, node(parsed, child(parsed, receiver_node, 0u32)), receiver_node.span)
                    } else { context.owner.module_index }
                    let identifier = if qualified { node(parsed, child(parsed, receiver_node, 1u32)) } else { receiver_node }
                    (try constant_target(context, scope, try name(bytes, parsed, identifier), receiver_node.span)).is_present()
                } else { false }
            let expected_enum = if let present(ValueType.Enumeration(id)) = expected_value { present(id) } else { none }
            if !is_value, !body.required_constant, let present(owner) = try enum_owner(context, body, receiver_node, expected_enum) {
                let enumeration = read context.declarations[owner.module_index].enumerations[owner.index]
                if !enumeration.regions.is_empty() || !enumeration.has_payloads || (!enumeration.copyable && !enumeration.value_eligible) {
                    throw unsupported(callee.span)
                }
                let present(ordinal) = enumeration.variant_indices.get(try name(bytes, parsed, member)) else {
                    throw CheckError(CheckPhase.Name, member.span, "unknown enum variant")
                }
                let fields = read enumeration.variants[*ordinal].types
                if fields.len() != (arguments.children.end - arguments.children.begin) as usize {
                    throw CheckError(CheckPhase.Type, arguments.span, "enum constructor has the wrong number of payload arguments")
                }
                var completes = true
                for index in 0usize..fields.len() {
                    let argument = child(parsed, arguments, index as u32)
                    let expected = ValueType.from_data(fields[index])
                    let actual = if context.owns_value(present(expected)) {
                        try consuming_operand(context, mut body, argument, reachable && completes, present(expected))
                    } else {
                        try expression(context, mut body, argument, reachable && completes, false, false, present(expected))
                    }
                    try require_type(mut body, actual, expected, node(parsed, argument).span)
                    completes = completes && actual.is_present()
                }
                let result = if completes { present(ValueType.Enumeration(owner)) } else { none }
                body.record(id, Fact(result, present(Binding.ConstructVariant(*ordinal)), none))
                return result
            }
            if is_value && (!body.required_constant || integer_method.is_present()) {
                var operand = ungroup(parsed, base)
                let outer = node(parsed, operand)
                let explicit = if outer.kind.is(NodeKind.Unary) {
                    let operation = try operator_span(parsed, outer)
                    let spelling = read bytes[operation.begin as usize..operation.end as usize]
                    if spelling == b"mut" { present(LoanMode.Exclusive) }
                    else if spelling == b"read" {
                        let input = node(parsed, ungroup(parsed, child(parsed, outer, 0u32)))
                        let dereference = if input.kind.is(NodeKind.Unary) {
                            let at = try operator_span(parsed, input)
                            read bytes[at.begin as usize..at.end as usize] == b"*"
                        } else { false }
                        if dereference { none } else { present(LoanMode.Shared) }
                    } else { none }
                } else { none }
                if explicit.is_present() { operand = ungroup(parsed, child(parsed, outer, 0u32)) }
                let receiver_id = if explicit.is_present() { operand } else { base }
                let placed = try checked_place(context, mut body, receiver_id)
                let input = if let present(place) = placed.as_view() { place.target.scalar }
                    else { try expression(context, mut body, receiver_id, reachable, false, false, none, false, false, true) }
                if let present(ValueType.AtomicPlace(pointee)) = input {
                    if !atomic_method { throw unsupported(member.span) }
                    if let present(LoanMode.Exclusive) = explicit {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "atomic storage requires shared access")
                    }
                    let exchange = spelling == b"compare_exchange"
                    let count = if exchange { 4u32 } else { 1u32 }
                    if arguments.children.end - arguments.children.begin != count {
                        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
                    }
                    let pointer = mettle_types.ThinPointer(PointerAccess.Mut, Pointee.Scalar(pointee))
                    var completes = true
                    for index in 0u32..count {
                        let operand = child(parsed, arguments, index)
                        let span = node(parsed, operand).span
                        let expected = if exchange && index < 2u32 { ValueType.Pointer(pointer) } else { ValueType.AtomicOrdering }
                        let actual = try expression(context, mut body, operand, reachable && completes, false, false, present(expected))
                        try require_type(mut body, actual, expected, span)
                        if (!exchange || index == 3u32), let present(fact) = checked_fact(body, ungroup(parsed, operand)),
                            let present(Binding.AtomicOrder(mettle_types.AtomicOrdering.Release | mettle_types.AtomicOrdering.AcqRel)) = fact.binding {
                            let message = if exchange { "invalid failure ordering for compare-exchange" } else { "invalid ordering for atomic load" }
                            throw CheckError(CheckPhase.Type, span, message)
                        }
                        completes = completes && actual.is_present()
                    }
                    let result = if completes {
                        if exchange {
                            let payload = EffectPayload.Pointer(pointer)
                            present(ValueType.Outcome(OutcomeType(payload, payload)))
                        } else { present(ValueType.Pointer(pointer)) }
                    } else { none }
                    let operand = ungroup(parsed, receiver_id)
                    let binding = if exchange { Binding.AtomicCompareExchange(operand) } else { Binding.AtomicLoad(operand) }
                    body.record(id, Fact(result, present(binding), none))
                    return result
                }
                let nominal_input = input
                let nominal = match take nominal_input {
                    present(ValueType.Product(product)) => present((product, true)),
                    present(ValueType.ReadProduct(product)) => present((product, true)),
                    present(ValueType.ReadByteProduct(product)) => present((product, false)),
                    _ => none
                }
                if let present((product, sized)) = nominal {
                    let bound = if let present(place) = placed.as_view() {
                        if let present(target) = try default_witness_method(context, place, member) { present(target) }
                        else { try bound_instance_method(context, place, product, member) }
                    } else { none }
                    let returned_view = if let present(place) = placed.as_view() {
                        !place.path.root.parameter && body.receiver_loan_locals.contains(place.path.root.index)
                    } else { false }
                    let inherent = if bound.is_none() {
                        try inherent_instance_target(context, InherentOwner.Product(product), member)
                    } else { bound }
                    let whole_receiver = if let present(place) = placed.as_view() { place.path.fields.is_empty() }
                        else { context.owns_value(input) }
                    let witness = if inherent.is_none() && whole_receiver {
                        try context.declarations[context.owner.module_index].interfaces.safe_instance_method(
                            product, try name(bytes, parsed, member), member.span, !returned_view)
                    } else { none }
                    if let present(interfaces.InstanceMethod.Generic(declaration, definition, instance_index)) = witness {
                        if explicit.is_present() { throw unsupported(receiver_node.span) }
                        let result = try specialize_consuming_method(context, mut body, id, declaration,
                            interfaces.InterfaceId(context.owner.module_index, definition), instance_index,
                            product, base, placed.is_none(), arguments, reachable, mark)
                        return finish_expression(mut body, id, result, none, byte_view)
                    }
                    let selected = if placed.is_present(), let present(interfaces.InstanceMethod.Concrete(target)) = witness {
                        present(target)
                    } else { inherent }
                    let present(target) = selected else {
                        throw unsupported(callee.span)
                    }
                    let function = read context.declarations[target.module_index].functions[target.index]
                    if returned_view && (function.result_source.is_present() || function.result.is_receiver_borrow() ||
                        function.result.region_parameter().is_present() || function.result.is(DataType.BorrowedBytes)) {
                        throw unsupported(callee.span)
                    }
                    let input_type = function.parameters[0usize]
                    if let DataType.Product(_) = input_type {
                        if explicit.is_present() { throw unsupported(receiver_node.span) }
                        if let present(ValueType.ReadProduct(_)) = input {
                            throw CheckError(CheckPhase.Ownership, receiver_node.span, "cannot move from a borrowed place")
                        }
                        if context.owns_value(input) {
                            if placed.is_present() {
                                let moved = try take_owned_place(context, mut body, base, base, reachable, true)
                                if moved.is_none() { throw unsupported(receiver_node.span) }
                            } else {
                                value_receiver = true
                            }
                        } else {
                            if let present(place) = placed.as_view() {
                                try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared, false)
                            }
                            record_read_wrappers(mut body, parsed, base, receiver_id, input)
                            value_receiver = true
                        }
                    } else {
                        let reads = input_type.is_receiver_borrow()
                        if !reads, let present(LoanMode.Shared) = explicit {
                            throw CheckError(CheckPhase.Ownership, receiver_node.span, "selected mutable receiver is behind a read view")
                        }
                        if !sized, let present(LoanMode.Exclusive) = explicit {
                            throw CheckError(CheckPhase.Ownership, receiver_node.span, "cannot reborrow a readonly byte product as mutable")
                        }
                        let mode = explicit.or(if reads { LoanMode.Shared } else { LoanMode.Reserved })
                        if let present(place) = placed.as_view() {
                            try loan_place(mut body, place, base, operand, receiver_node.span, reachable, mode)
                        } else {
                            if node(parsed, operand).kind.is(NodeKind.Index) { throw unsupported(receiver_node.span) }
                            let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
                        }
                    }
                    instance = present(target)
                } else if let present(ValueType.Enumeration(enumeration)) = input,
                    let present(target) = try inherent_instance_target(context, InherentOwner.Enumeration(enumeration), member) {
                    if let present(LoanMode.Exclusive) = explicit {
                        throw CheckError(CheckPhase.Ownership, receiver_node.span, "enum method requires shared access")
                    }
                    if let present(place) = placed.as_view() {
                        try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared, false)
                    }
                    record_read_wrappers(mut body, parsed, base, receiver_id, input)
                    value_receiver = true
                    instance = present(target)
                } else if !body.required_constant && !view_measure && !integer_bytes && integer_method.is_none(),
                    let present(value) = input, let present(scalar) = body.integers.known(value),
                    let present(target) = try scalar_witness_method(context, scalar, placed, member) {
                    if let present(place) = placed.as_view() {
                        try loan_place(mut body, place, base, operand, receiver_node.span, reachable, explicit.or(LoanMode.Shared))
                    } else {
                        if let present(LoanMode.Exclusive) = explicit {
                            throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
                        }
                        let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
                    }
                    instance = present(target)
                } else if explicit.is_present() {
                    throw unsupported(receiver_node.span)
                } else {
                    if let present(place) = placed.as_view() {
                        try body.check_unloaned(place.path.root, place.path.fields.as_slice(), receiver_node.span, reachable, LoanMode.Shared)
                    }
                    if !body.required_constant, let present(method) = try pointer_method(context, body, callee, path) {
                        let result = try check_pointer_method(context, mut body, method, callee, path, arguments, input, reachable)
                        body.record(id, Fact(result, present(method), none))
                        return result
                    }
                    if !body.required_constant && spelling == b"as_bytes",
                        let present(actual) = input, actual.is_text() {
                        if arguments.children.begin != arguments.children.end {
                            throw CheckError(CheckPhase.Type, item.span, "Text.as_bytes takes no arguments")
                        }
                        let backing = actual.region_operand().or_panic().text_backing().or_panic()
                        let result = present(ValueType.from_data(backing.view(SliceElement.Byte)))
                        body.record(id, Fact(result, present(Binding.TextBytes(receiver_id)), none))
                        return result
                    }
                    if view_measure {
                        if arguments.children.begin != arguments.children.end {
                            throw CheckError(CheckPhase.Type, item.span, "view length operation takes no arguments")
                        }
                        if let present(actual) = input, !actual.is_text() && (empty || actual.slice_element().is_none()) {
                            throw unsupported(callee.span)
                        }
                        let result = if input.is_present() {
                            present(ValueType.Concrete(if empty { Scalar.Bool } else { Scalar.Usize }))
                        } else { none }
                        body.record(id, Fact(result, present(Binding.SliceLength(empty)), none))
                        return result
                    }
                    if integer_bytes {
                        if arguments.children.begin != arguments.children.end {
                            throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
                        }
                        let result = if let present(value) = input {
                            let scalar = body.integers.known(value).or(Scalar.I32)
                            if value.is_non_scalar() || scalar.integer_width() == 0u32 {
                                throw CheckError(CheckPhase.Type, callee.span, "unresolved method for this receiver type")
                            }
                            try require_type(mut body, input, ValueType.Concrete(scalar), receiver_node.span)
                            present(ValueType.Array(mettle_types.ScalarArray(Scalar.U8, (scalar.integer_width() / 8u32) as usize)))
                        } else { none }
                        body.record(id, Fact(result, present(Binding.IntegerBigEndianBytes), none))
                        return result
                    }
                    let present(method) = integer_method else { throw unsupported(callee.span) }
                    let scalar = if let present(value) = input {
                        if value.is_non_scalar() { throw unsupported(callee.span) }
                        let scalar = body.integers.known(value).or(Scalar.I32)
                        if scalar.integer_width() == 0u32 {
                            throw CheckError(CheckPhase.Type, callee.span, "unresolved method for this receiver type")
                        }
                        if method.operand_type(scalar).is_present() {
                            try require_type(mut body, input, ValueType.Concrete(scalar), receiver_node.span)
                        }
                        scalar
                    } else { Scalar.I32 }
                    let operand = method.operand_type(scalar)
                    if arguments.children.end - arguments.children.begin != operand.is_present() as u32 {
                        throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
                    }
                    let completes = if let present(operand_type) = operand {
                        let rhs = child(parsed, arguments, 0u32)
                        let right = try expression(context, mut body, rhs, reachable && input.is_present())
                        if input.is_present() {
                            try require_type(mut body, right, ValueType.Concrete(operand_type), node(parsed, rhs).span)
                        }
                        right.is_present()
                    } else { true }
                    let result = if input.is_present() && completes {
                        present(ValueType.Concrete(method.result_type(scalar)))
                    } else { none }
                    body.record(id, Fact(result, present(Binding.IntegerMethod(method)), none))
                    return result
                }
            }
        }
        if body.required_constant && !callee.kind.is(NodeKind.GenericApply) {
            throw CheckError(CheckPhase.Feature, item.span, "unsupported expression in native required constant")
        }
        if try intrinsic_path(context, body, callee, b"abort") {
            if arguments.children.begin != arguments.children.end {
                throw CheckError(CheckPhase.Type, item.span, "function argument count does not match its parameters")
            }
            body.record(id, Fact(none, present(Binding.Abort), none))
            return none
        }
        if !body.required_constant && try intrinsic_path(context, body, callee, b"caller_location") {
            throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
        }
        if let present((root, _)) = take try type_query(context, callee), unshadowed_core(context, body, root) {
            throw CheckError(CheckPhase.Type, callee.span, "primitive operation requires one type argument")
        }
        if callee.kind.is(NodeKind.GenericApply) {
            let definition_scope = macro_reference_scope(context.source, path.span.begin)
            if !body.required_constant && try intrinsic_path(context, body, path, b"caller_location", definition_scope) {
                if body.default_argument { throw unsupported(callee.span) }
                let scope = if let present(definition) = definition_scope { definition } else { context.owner.module_index }
                let target = try caller_location(context, callee, arguments, scope)
                let result = present(ValueType.Product(target))
                body.record(id, Fact(result, present(Binding.CallerLocation(target)), none))
                return result
            }
            if definition_scope.is_present() {
                throw CheckError(CheckPhase.Feature, path.span, "unsupported definition-site macro reference")
            }
            if let present((root, identity)) = take try type_query(context, path), unshadowed_core(context, body, root) {
                let ty = try type_query_annotation(parsed, callee, arguments)
                let (value, binding) = if identity {
                    (ValueType.Concrete(Scalar.U64), Binding.TypeIdentity(try checked_type_identity(context, ty)))
                } else {
                    if body.required_constant { throw unsupported(callee.span) }
                    let target = try named_type_identity(context, ty)
                    if let TypeIdentity.Named(Pointee.Product(product)) | TypeIdentity.Slice(Pointee.Product(product)) = target {
                        let header = read context.declarations[product.module_index].products[product.index]
                        if header.application.is_present() || (header.members.kind.is(NodeKind.TypeTuple) &&
                            !context.layouts[product.module_index][product.index].value_eligible) { throw unsupported(ty.span) }
                    }
                    (ValueType.StaticText, Binding.TypeName(target))
                }
                let result = present(value)
                body.record(id, Fact(result, present(binding), none))
                return result
            }
            if let present(bits) = try object_layout(context, body, callee, arguments) {
                let value = present(ValueType.Concrete(Scalar.Usize))
                body.record(id, Fact(value, none, present(bits as u128)))
                return value
            }
            if body.required_constant {
                throw CheckError(CheckPhase.Feature, callee.span, "unsupported expression in native required constant")
            }
            let types = node(parsed, child(parsed, callee, 1u32))
            let value = try specialize_call(context, mut body, NodeId(id.index), path, types, arguments, reachable, mark, capturing, projecting)
            body.record(id, Fact(value, none, none))
            return value
        }
        let scope = context.owner.module_index
        let target = if let present(method) = instance { method }
        else if callee.kind.is(NodeKind.Projection) {
            let base = node(parsed, child(parsed, callee, 0u32))
            if !base.kind.is(NodeKind.Name) { throw unsupported(base.span) }
            let target = if let present(scalar) = primitive_scalar(read bytes[base.span.begin as usize..base.span.end as usize]) {
                interfaces.Target.Scalar(scalar)
            } else if let present(NominalType.Product(product)) = try visible_nominal(context, scope,
                try name(bytes, parsed, base), base.span) {
                interfaces.Target.Product(product)
            } else { throw unsupported(base.span) }
            let annotation = node(parsed, child(parsed, callee, 1u32))
            let (contract, supplied) = try interface_application(context.sources, context.declarations,
                context.mounts, context.libraries, scope, annotation)
            let method = try name(bytes, parsed, node(parsed, child(parsed, callee, 2u32)))
            try context.declarations[contract.module_index].interfaces.select(contract.index, target, take supplied, method, callee.span)
        } else if let present(method) = try static_method_path(context, body, callee) {
            let present(index) = context.declarations[method.module_index].definition_ids[method.index] else {
                throw CheckError(CheckPhase.Feature, callee.span, "native generic methods require explicit type arguments")
            }
            FunctionId(method.module_index, index)
        } else {
            var module_index = scope
            var identifier_node = callee
            if callee.kind.is(NodeKind.Field) {
                module_index = try module_target(context, body, node(parsed, child(parsed, callee, 0)), callee.span)
                identifier_node = node(parsed, child(parsed, callee, 1))
            } else if !callee.kind.is(NodeKind.Name) {
                throw unsupported(callee.span)
            }
            let identifier = try name(bytes, parsed, identifier_node)
            if callee.kind.is(NodeKind.Name) && context.resolve(body, identifier).is_present() {
                throw CheckError(CheckPhase.Type, callee.span, "expression is not callable")
            }
            let nominal = if body.required_constant { none }
                else { try constructor_target(context, module_index, identifier, callee.span) }
            let custom = if let present(product) = nominal,
                let present(target) = context.declarations[product.module_index].constructors.get(product.index) {
                let header = read context.declarations[target.module_index].function_headers[target.index]
                if !visible_at(context.sources, target.module_index, context.owner.module_index, header.visibility) {
                    throw CheckError(CheckPhase.Name, callee.span, "constructor is private")
                }
                present(*target)
            } else { none }
            if custom.is_none(), let present(product) = try generated_constructor(context, nominal, callee.span) {
                let state = read context.layouts[product.module_index][product.index]
                let fields = read state.fields
                var backing = SliceBacking.Anonymous
                if arguments.children.end - arguments.children.begin != fields.len() as u32 {
                    throw CheckError(CheckPhase.Type, item.span, "constructor argument count does not match its fields")
                }
                let accessible = inside_module(context.sources, context.owner.module_index, product.module_index)
                var completes = true
                for field_index in 0usize..fields.len() {
                    let field = read fields[field_index]
                    if !accessible && !field.exported {
                        throw CheckError(CheckPhase.Name, callee.span, "constructor has a private product field")
                    }
                    let argument = child(parsed, arguments, field_index as u32)
                    let span = node(parsed, argument).span
                    let expected = try value_field_type(field.field_type, span)
                    let owner = read context.declarations[context.owner.module_index]
                    let function = read owner.functions[context.owner.index]
                    let actual = if owner.interface_defaults.contains_key(context.owner.index) &&
                        function.result.is(DataType.Product(product)),
                        node(parsed, argument).kind.is(NodeKind.Name),
                        let present(slot) = owner.parameters[owner.parameter_owners[context.owner.index]].get(
                            try name(bytes, parsed, node(parsed, argument))), *slot < function.parameters.len(),
                        let DataType.Product(input_type) = function.parameters[*slot],
                        let ValueType.Product(inner) = expected, inner.is(input_type) {
                        try take_owned_place(context, mut body, argument, argument, reachable && completes)
                    } else {
                        try expression(context, mut body, argument, reachable && completes, expected.is_byte_view(),
                            false, present(expected))
                    }
                    if state.region_field == present(field_index) {
                        if let present(value) = actual {
                            let present((element, _)) = expected.slice() else { throw unsupported(span) }
                            let present((found, origin)) = value.slice() else {
                                throw CheckError(CheckPhase.Type, span, "expected a readonly slice")
                            }
                            if !element.is(found) {
                                throw CheckError(CheckPhase.Type, span, "slice element type does not match product field")
                            }
                            backing = origin
                        }
                    } else {
                        try require_type(mut body, actual, expected, span)
                    }
                    completes = completes && actual.is_present()
                }
                let result = if !completes { none } else if state.region_field.is_present() {
                    present(ValueType.RegionProduct(product, backing))
                } else { present(ValueType.Product(product)) }
                body.record(id, Fact(result, present(Binding.Construct(product)), none))
                return result
            }
            let declaration = if let present(target) = custom { target }
                else { try function_target(context, module_index, identifier, callee.span) }
            let present(index) = context.declarations[declaration.module_index].definition_ids[declaration.index] else {
                let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
                if let present(signature) = header.generics.as_view(), signature.implicit_read, !body.required_constant {
                    let value = try specialize_read_call(context, mut body, NodeId(id.index), declaration, signature,
                        arguments, reachable, mark)
                    body.record(id, Fact(value, none, none))
                    return value
                }
                if let present(signature) = header.generics.as_view(), !body.required_constant {
                    for parameter in signature.parameters.as_slice() {
                        let infer = match (parameter, signature.result) {
                            (GenericType.ReadParameter(_) | GenericType.MutParameter(_) | GenericType.Outcome(_, _) |
                                GenericType.DirectCallback(_, _) | GenericType.RefCellParameter(_, _), _) => true,
                            (GenericType.PointerParameter(_, slot), GenericType.DependentProduct(_, owner)) => slot == owner,
                            _ => false
                        }
                        if infer {
                            let value = try specialize_typed_call(context, mut body, NodeId(id.index), declaration,
                                signature, none, arguments, reachable, mark, capturing, projecting)
                            body.record(id, Fact(value, none, none))
                            return value
                        }
                    }
                }
                throw CheckError(CheckPhase.Feature, callee.span, "native generic calls require explicit scalar type arguments")
            }
            FunctionId(declaration.module_index, index)
        }
        let signature = read context.declarations[target.module_index].functions[target.index]
        let mutable_result = if signature.result_source.is_present(), let DataType.ProductPlace(_) = signature.result {
            if let present(initializer) = body.receiver_loan_initializer, initializer.index == id.index {
                true
            } else {
                throw unsupported(item.span)
            }
        } else { false }
        var result_type = signature.result
        if body.default_argument && (signature.error.is_present() || signature.track_caller) {
            throw unsupported(callee.span)
        }
        let variadic = if let present(symbol) = signature.c_symbol.as_view() { symbol.variadic } else { false }
        try require_call_safety(signature.unsafe_call || variadic, body.unsafe_context, item.span)
        let first = instance.is_present() as usize
        let supplied = (arguments.children.end - arguments.children.begin) as usize + first
        let required = if let present(defaults) = signature.defaults { defaults.first_parameter } else { signature.parameters.len() }
        if supplied < required || (!variadic && supplied > signature.parameters.len()) {
            throw CheckError(CheckPhase.Type, item.span, "function argument count does not match its parameters")
        }
        var completes = true
        var format_slot = 0usize
        for index in first..supplied {
            let argument = child(parsed, arguments, (index - first) as u32)
            let span = node(parsed, argument).span
            if index >= signature.parameters.len() {
                if node(parsed, argument).kind.is(NodeKind.NamedArgument) {
                    throw CheckError(CheckPhase.Type, span, "unknown or excess argument")
                }
                let actual = try expression(context, mut body, argument, reachable && completes)
                if let present(value) = actual { body.c_varargs.push((span, value)) }
                else { completes = false }
                continue
            }
            let parameter = signature.parameters[index]
            if let present((SliceElement.Product(product), origin)) = parameter.slice(),
                let present(literal) = try readonly_array(context.source, argument) {
                if signature.error.is_present() || signature.result.is_scalar(Scalar.Never) ||
                    signature.c_symbol.is_present() || supplied != signature.parameters.len() {
                    throw unsupported(span)
                }
                let scoped = if let SliceBacking.Parameter(source) = origin {
                    if !scoped_argument || signature.result.region_parameter() != present(source) {
                        throw CheckError(CheckPhase.Region, span, "array backing must stay within its enclosing consuming call")
                    }
                    true
                } else { false }
                let array = node(parsed, literal)
                let count = (array.children.end - array.children.begin) as usize
                if count == 0usize { throw CheckError(CheckPhase.Type, array.span, "cannot infer element type of empty array") }
                let present(layout) = context.layouts[product.module_index][product.index].layout else { throw unsupported(span) }
                if !layout.array_fits(count) {
                    throw CheckError(CheckPhase.Type, array.span, "array size exceeds target address space")
                }
                let expected = ValueType.Product(product)
                var evaluated = true
                for position in array.children.begin..array.children.end {
                    let element = parsed.children[position as usize]
                    let actual = try expression(context, mut body, element, reachable && completes && evaluated,
                        false, false, present(expected))
                    try require_type(mut body, actual, expected, node(parsed, element).span)
                    evaluated = evaluated && actual.is_present()
                }
                let tracked = if scoped {
                    let backing = SliceBacking.Temporary(literal.index)
                    let DataType.RegionProduct(descriptor, _) = result_type else { throw unsupported(span) }
                    result_type = DataType.RegionProduct(descriptor, backing)
                    ValueType.TrackedSlice(SliceElement.Product(product), backing)
                } else { ValueType.BorrowedProducts(product) }
                let result = if evaluated { present(tracked) } else { none }
                let binding = if scoped { Binding.ScopedArray(literal) } else { Binding.ArrayArgument(literal) }
                body.record(argument, Fact(result, present(binding), none))
                completes = completes && evaluated
                continue
            }
            if let present(source) = parameter.region_parameter() {
                let consumes_descriptor = match parameter {
                    DataType.RegionProduct(_, SliceBacking.Parameter(_)) => true,
                    _ => false
                }
                let actual = if format_slot < signature.format_parameters.len() && signature.format_parameters[format_slot] == index {
                    format_slot += 1usize
                    try format_argument(context, mut body, argument, parameter)
                } else {
                    var operand = argument
                    if consumes_descriptor {
                        let outer = node(parsed, ungroup(parsed, argument))
                        if outer.kind.is(NodeKind.Unary) {
                            let access = try operator_span(parsed, outer)
                            if read bytes[access.begin as usize..access.end as usize] == b"read" {
                                operand = child(parsed, outer, 0u32)
                            }
                        }
                    }
                    let value = try expression(context, mut body, operand, reachable && completes, parameter.is_byte_view(),
                        false, present(ValueType.from_data(parameter)), false, false, false, consumes_descriptor,
                        if parameter.is_byte_view() { ArrayOperand.ReadArgument } else { ArrayOperand.None })
                    record_read_wrappers(mut body, parsed, argument, operand, value)
                    value
                }
                if let present(value) = actual {
                    let present(found) = value.region_operand() else {
                        throw CheckError(CheckPhase.Type, span, "argument does not match the region parameter type")
                    }
                    let present(backing) = parameter.call_backing(found) else {
                        throw CheckError(CheckPhase.Type, span, "argument does not match the region parameter type")
                    }
                    if let SliceBacking.Temporary(_) = backing, supplied != signature.parameters.len() {
                        throw unsupported(span)
                    }
                    if result_type.region_parameter() == present(source) {
                        if let SliceBacking.Temporary(_) = backing, !scoped_argument {
                            throw CheckError(CheckPhase.Region, span, "array-backed result escapes the consuming call")
                        }
                        let present(resolved) = result_type.with_backing(backing) else { throw unsupported(span) }
                        result_type = resolved
                    }
                }
                completes = completes && actual.is_present()
                continue
            }
            let scoped_bytes = supplied == signature.parameters.len() &&
                !signature.result.is_receiver_borrow() && signature.result.region_backing().is_none()
            completes = (try call_argument(context, mut body, argument, reachable && completes, parameter, scoped_bytes)) && completes
        }
        if reachable && completes { try body.exclusive_loans.check_activation(mark, callee.span) }
        body.exclusive_loans.release_to(mark)
        if mutable_result && reachable && completes {
            let argument = node(parsed, ungroup(parsed, child(parsed, arguments, 0u32)))
            if !argument.kind.is(NodeKind.Unary) { throw unsupported(argument.span) }
            let access = try operator_span(parsed, argument)
            if read bytes[access.begin as usize..access.end as usize] != b"mut" { throw unsupported(access) }
            let operand = ungroup(parsed, child(parsed, argument, 0u32))
            let present(place) = try checked_place(context, mut body, operand) else { throw unsupported(argument.span) }
            if !place.path.fields.is_empty() || (!place.path.root.parameter && body.receiver_loan_locals.contains(place.path.root.index)) {
                throw unsupported(argument.span)
            }
            try loan_place(mut body, place, operand, operand, argument.span, reachable, LoanMode.Exclusive, false)
        }
        if let present(error) = signature.error {
            if capturing {
                let present(ok) = signature.result.effect_payload() else { throw unsupported(item.span) }
                let present(err) = error.effect_payload() else { throw unsupported(item.span) }
                let outcome = OutcomeType(ok, err)
                let result = if completes { present(ValueType.Outcome(outcome)) } else { none }
                body.record(id, Fact(result, present(Binding.CaptureCall(target, outcome, value_receiver)), none))
                return result
            }
            if !body.propagating {
                throw CheckError(CheckPhase.Effects, item.span, "throwing call requires try or capture")
            }
            try body.add_effect(error, item.span)
            binding = present(Binding.ThrowingCall(target, error, value_receiver))
        } else { binding = present(if value_receiver { Binding.ValueReceiverCall(target) } else { Binding.Function(target) }) }
        if signature.result.is(DataType.BorrowedBytes) && !projecting {
            if let present(expected) = expected_value {
                if !expected.is_byte_view() { throw unsupported(item.span) }
            } else { throw unsupported(item.span) }
        }
        if signature.result.is_receiver_borrow() && !projecting {
            let owner = read context.declarations[context.owner.module_index].functions[context.owner.index]
            if let DataType.ReadByteProduct(_) = owner.result {
                if owner.result_source.is_present() || signature.result_source.is_none() { throw unsupported(item.span) }
            } else { throw unsupported(item.span) }
        }
        if completes && !signature.result.is_scalar(Scalar.Never) {
            present(if signature.result_source.is_none(), let DataType.ProductPlace(_) = result_type {
                ValueType.from_data(result_type)
            } else { ValueType.from_result(result_type) })
        } else { none }
    }
    finish_expression(mut body, id, scalar, binding, byte_view)
}

fn binary_rhs<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    lhs: ValueType?, reachable: bool): ValueType? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let operator = try operator_span(parsed, item)
    let spelling = read bytes[operator.begin as usize..operator.end as usize]
    let logical = spelling == b"&&" || spelling == b"||"
    let literal = if logical { literal_condition(context.source, child(parsed, item, 0)) } else { none }
    let skips = literal == present(spelling == b"||")
    let rhs = try expression(context, mut body, child(parsed, item, 1), reachable && lhs.is_present() && !skips)
    if !body.required_constant && (spelling == b"==" || spelling == b"!=") &&
        (if let present(ValueType.Pointer(_)) = lhs { true }
         else if let present(ValueType.Pointer(_)) = rhs { true } else { false }) {
        if lhs.is_none() || rhs.is_none() { return none }
        if let present(ValueType.Pointer(left)) = lhs, let present(ValueType.Pointer(right)) = rhs, left.is(right) {
            return present(ValueType.Concrete(Scalar.Bool))
        }
        throw CheckError(CheckPhase.Type, operator, "comparison operands must have the same type")
    }
    if let present(actual) = lhs, actual.is_non_scalar() { throw unsupported(operator) }
    if let present(actual) = rhs, actual.is_non_scalar() { throw unsupported(operator) }
    if logical {
        let left_bool = if let present(left) = lhs { body.integers.unify(left, ValueType.Concrete(Scalar.Bool)) } else { true }
        let right_bool = if let present(right) = rhs { body.integers.unify(right, ValueType.Concrete(Scalar.Bool)) } else { true }
        if !left_bool || !right_bool {
            throw CheckError(CheckPhase.Type, operator, "logical operands must both be bool")
        }
        if literal.is_present() && !skips && rhs.is_none() { none } else { lhs }
    } else if spelling == b"==" || spelling == b"!=" || spelling == b"<" ||
              spelling == b"<=" || spelling == b">" || spelling == b">=" {
        if let present(left) = lhs, let present(right) = rhs {
            if !body.integers.unify(left, right) {
                throw CheckError(CheckPhase.Type, operator, "comparison operands must have the same type")
            }
            return present(ValueType.Concrete(Scalar.Bool))
        }
        none
    } else if spelling == b"+" || spelling == b"-" || spelling == b"*" ||
              spelling == b"/" || spelling == b"%" || spelling == b"&" ||
              spelling == b"|" || spelling == b"^" || spelling == b"<<" || spelling == b">>" {
        let shift = spelling == b"<<" || spelling == b">>"
        let bitwise = spelling == b"&" || spelling == b"|" || spelling == b"^"
        let message = if shift { "shift operands must both be integers" }
            else if bitwise { "bitwise operands must be integers of the same type" }
            else { "arithmetic operands must be integers of the same type" }
        if bitwise, let present(left) = lhs, let present(right) = rhs,
            let present(Scalar.Bool) = body.integers.known(left),
            let present(Scalar.Bool) = body.integers.known(right) {
            if body.required_constant { return lhs }
            throw unsupported(operator)
        }
        let arithmetic = !shift && !bitwise
        if let present(left) = lhs, let present(scalar) = body.integers.known(left),
            scalar.integer_width() == 0u32 && !(arithmetic && scalar.is_float()) {
            throw CheckError(CheckPhase.Type, operator, message)
        }
        if let present(right) = rhs, let present(scalar) = body.integers.known(right),
            scalar.integer_width() == 0u32 && !(arithmetic && scalar.is_float()) {
            throw CheckError(CheckPhase.Type, operator, message)
        }
        if let present(left) = lhs, let present(right) = rhs {
            if !shift && !body.integers.unify(left, right) {
                throw CheckError(CheckPhase.Type, operator, message)
            }
            return lhs
        }
        none
    } else {
        throw unsupported(operator)
    }
}

fn collect(read sources: List<SourceModule>, index: usize, mut constants: List<Constant>, mut static_count: usize, read mounts: Map<List<u8>, usize>,
    read libraries: Map<List<u8>, usize>, macro_only: bool): Declarations throws CheckError {
    let source = source_file(sources, index)
    let scope = read sources[index]
    let has_parent = scope.parent.is_present()
    let bytes = source.bytes.as_slice()
    let parsed = read source.syntax
    var headers = List<FunctionHeader>()
    var products = List<ProductHeader>()
    var enumerations = List<Enumeration>()
    var aliases = List<TypeAlias>()
    var type_names = Map<List<u8>, NominalType>()
    var names = Map<List<u8>, usize>()
    var constant_names = Map<List<u8>, usize>()
    var parameters = List<Map<List<u8>, usize>>()
    var imports = List<ImportItem>()
    var macros = Map<List<u8>, MacroId>()
    var interface_table = interfaces.Table.new()
    var extensions = List<ActiveItem>()
    var values = List<ActiveItem>()
    for declaration in scope.items.as_slice() {
        let item = node(parsed, declaration.id)
        if item.kind.is(NodeKind.MacroDefinition) {
            let count = item.children.end - item.children.begin
            let exported = count - declaration.offset == 3u32
            if exported {
                let visibility = node(parsed, child(parsed, item, declaration.offset))
                if read bytes[visibility.span.begin as usize..visibility.span.end as usize] != b"pub" {
                    throw unsupported(visibility.span)
                }
            }
            let identifier = node(parsed, child(parsed, item, count - 2u32))
            let spelling = try name(bytes, parsed, identifier)
            if macros.insert(take spelling, MacroId(index, declaration.id, exported)).is_present() {
                throw CheckError(CheckPhase.Macro, identifier.span, "macro is already defined")
            }
            continue
        }
        if item.kind.is(NodeKind.ModuleDeclaration) {
            let nested = try module_declaration(source, item, declaration.offset)
            if !scope.modules.contains_key(nested.name) { throw unsupported(item.span) }
            continue
        }
        if item.kind.is(NodeKind.Import) {
            let first = node(parsed, child(parsed, item, declaration.offset))
            let exported = first.kind.is(NodeKind.Visibility)
            if exported && read bytes[first.span.begin as usize..first.span.end as usize] != b"pub" {
                throw unsupported(item.span)
            }
            let offset = declaration.offset + if exported { 1u32 } else { 0u32 }
            let path = node(parsed, child(parsed, item, offset))
            if !path.kind.is(NodeKind.ImportPath) { throw unsupported(item.span) }
            if item.children.end - item.children.begin > offset + 1u32 {
                let selection = node(parsed, child(parsed, item, offset + 1u32))
                if !selection.kind.is(NodeKind.ImportAlias) &&
                    (!selection.kind.is(NodeKind.ImportGroup) || selection.children.begin == selection.children.end) {
                    throw unsupported(item.span)
                }
            }
            let head = node(parsed, child(parsed, path, 0))
            let spelling = try name(bytes, parsed, head)
            if library_root(spelling.as_slice()).is_present() && !scope.modules.contains_key(spelling) &&
                mounted_module(sources, index, mounts, libraries, spelling).is_none() {
                throw CheckError(CheckPhase.Feature, head.span, "native semantic checking has not mounted this standard library namespace")
            }
            imports.push(ImportItem(declaration.id, offset, exported))
            continue
        }
        if macro_only { continue }
        if item.kind.is(NodeKind.Alias) {
            let (offset, visibility, _) = try nominal_header(bytes, parsed, item, declaration.offset, has_parent)
            if item.children.end - item.children.begin != offset + 2u32 { throw unsupported(item.span) }
            let identifier = node(parsed, child(parsed, item, offset))
            let id = AliasId(index, aliases.len())
            if type_names.insert(try name(bytes, parsed, identifier), NominalType.Alias(id)).is_present() {
                throw CheckError(CheckPhase.Name, identifier.span, "duplicate type")
            }
            aliases.push(TypeAlias(declaration.id, child(parsed, item, offset + 1u32), visibility, AliasState.Unseen))
            continue
        }
        if item.kind.is(NodeKind.Product) {
            let header = try product_header(bytes, parsed, declaration, has_parent)
            if header.visibility.exported() && header.name.as_slice() == b"Text",
                let present(core) = libraries.get(b"core".to_vec()),
                let present(text) = declared_module(sources, *core, b"text".to_vec()), text.index == index {
                if type_names.insert(header.name.as_slice().to_vec(), NominalType.Text).is_present() {
                    throw CheckError(CheckPhase.Name, item.span, "duplicate type")
                }
                continue
            }
            let id = NominalType.Product(ProductId(index, products.len()))
            if type_names.insert(header.name.as_slice().to_vec(), id).is_present() {
                throw CheckError(CheckPhase.Name, item.span, "duplicate type")
            }
            products.push(take header)
            continue
        }
        if item.kind.is(NodeKind.Enumeration) {
            let header = try enumeration(bytes, parsed, declaration, has_parent)
            let id = NominalType.Enumeration(EnumId(index, enumerations.len()))
            if type_names.insert(header.name.as_slice().to_vec(), id).is_present() {
                throw CheckError(CheckPhase.Name, item.span, "duplicate type")
            }
            enumerations.push(take header)
            continue
        }
        if item.kind.is(NodeKind.Interface) {
            let (identifier, slot) = try interface_table.declare(bytes, parsed, declaration, has_parent)
            if type_names.insert(take identifier, NominalType.Interface(interfaces.InterfaceId(index, slot))).is_present() {
                throw CheckError(CheckPhase.Name, item.span, "duplicate type")
            }
            continue
        }
        if item.kind.is(NodeKind.Extension) || item.kind.is(NodeKind.NegativeExtension) {
            extensions.push(declaration)
            continue
        }
        values.push(declaration)
    }
    var implementations = with_capacity<interfaces.Implementation>(extensions.len())
    var nominal_implementations = List<ActiveItem>()
    var inherent_extensions = List<ActiveItem>()
    for extension in extensions.as_slice() {
        let item = node(parsed, extension.id)
        if item.kind.is(NodeKind.NegativeExtension) {
            nominal_implementations.push(extension)
            continue
        }
        let marked_unsafe = interfaces.unsafe_extension(bytes, parsed, extension)
        let offset = extension.offset + (marked_unsafe as u32)
        if item.children.end - item.children.begin == offset + 2u32 &&
            node(parsed, child(parsed, item, offset + 1u32)).kind.is(NodeKind.Members) {
            if marked_unsafe {
                throw CheckError(CheckPhase.Type, item.span, "unsafe extend requires an unsafe interface or native property")
            }
            inherent_extensions.push(extension)
        } else {
            let target = node(parsed, child(parsed, item, offset))
            let contract = node(parsed, child(parsed, item, offset + 1u32))
            let head = if contract.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, contract, 0u32)) } else { contract }
            if target.kind.is(NodeKind.TypeName) && target.children.end - target.children.begin == 1u32 &&
                head.kind.is(NodeKind.TypeName) && head.children.end - head.children.begin == 1u32,
                let present(scalar) = primitive_scalar(read bytes[target.span.begin as usize..target.span.end as usize]),
                let present(binding) = type_names.get(try name(bytes, parsed, node(parsed, child(parsed, head, 0u32)))),
                let NominalType.Interface(_) = *binding {
                var early = true
                if contract.kind.is(NodeKind.TypeApply) {
                    let arguments = node(parsed, child(parsed, contract, 1u32))
                    for position in arguments.children.begin..arguments.children.end {
                        let argument = try generic_type_argument(parsed, parsed.children[position as usize])
                        early = early && primitive_scalar(read bytes[argument.span.begin as usize..argument.span.end as usize]).is_present()
                    }
                }
                let members = node(parsed, child(parsed, item, item.children.end - item.children.begin - 1u32))
                for position in members.children.begin..members.children.end {
                    let member = node(parsed, parsed.children[position as usize])
                    if !member.kind.is(NodeKind.AssociatedType) { continue }
                    if member.children.end - member.children.begin != 2u32 {
                        early = false
                        continue
                    }
                    let value = node(parsed, child(parsed, member, 1u32))
                    if !value.kind.is(NodeKind.DefaultType) { continue }
                    let ty = node(parsed, child(parsed, value, 0u32))
                    early = early && primitive_scalar(read bytes[ty.span.begin as usize..ty.span.end as usize]).is_present()
                }
                if early {
                    implementations.push(try interface_table.register(bytes, parsed, extension, interfaces.Target.Scalar(scalar), index))
                    continue
                }
            }
            nominal_implementations.push(extension)
        }
    }
    for declaration in values.as_slice() {
        let item = node(parsed, declaration.id)
        if item.kind.is(NodeKind.Foreign) {
            try foreign_functions(bytes, parsed, declaration, has_parent,
                mut headers, mut parameters, mut names, constant_names)
            continue
        }
        if item.kind.is(NodeKind.Constant) || item.kind.is(NodeKind.Static) {
            let static_storage = item.kind.is(NodeKind.Static)
            let first = node(parsed, child(parsed, item, declaration.offset))
            let visibility = try item_visibility(bytes, parsed, first, has_parent, item.span)
            let offset = declaration.offset + (first.kind.is(NodeKind.Visibility) as u32)
            let binding = node(parsed, child(parsed, item, offset))
            if static_storage && (binding.kind.is(NodeKind.Modifier) || item.children.end - item.children.begin != offset + 3u32 ||
                declaration.offset != 0u32) { throw unsupported(item.span) }
            let identifier = try name(bytes, parsed, binding)
            if names.contains_key(identifier) || constant_names.insert(take identifier, constants.len()).is_present() {
                throw CheckError(CheckPhase.Name, item.span, "duplicate value")
            }
            let annotation = node(parsed, child(parsed, item, offset + 1u32))
            let initializer = child(parsed, item, offset + 2u32)
            if static_storage && !annotation.kind.is(NodeKind.TypeArray) {
                if let present(payload) = try optional_cell_annotation(sources, mounts, libraries, index, annotation) {
                    constants.push(Constant(index, initializer, ConstantType.StaticOptionalCell(payload, static_count), visibility, none))
                    static_count += 1usize
                    continue
                }
                if let present(scalar) = try atomic_annotation(sources, mounts, libraries, index, annotation) {
                    constants.push(Constant(index, initializer, ConstantType.StaticAtomic(scalar, static_count), visibility, none))
                    static_count += 1usize
                    continue
                }
                if let present(scalar) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]),
                    annotation.kind.is(NodeKind.TypeName) {
                    if !scalar.has_scalar_storage() { throw unsupported(annotation.span) }
                    constants.push(Constant(index, initializer, ConstantType.StaticScalar(scalar, static_count), visibility, none))
                    static_count += 1usize
                    continue
                }
                if annotation.kind.is(NodeKind.TypeName) || annotation.kind.is(NodeKind.TypeApply) {
                    constants.push(Constant(index, initializer, ConstantType.StaticProduct(child(parsed, item, offset + 1u32), static_count), visibility, none))
                    static_count += 1usize
                    continue
                }
                throw unsupported(annotation.span)
            }
            if annotation.kind.is(NodeKind.TypeArray) {
                let element = node(parsed, child(parsed, annotation, 0u32))
                let extent = node(parsed, child(parsed, annotation, 1u32))
                let array = node(parsed, initializer)
                if !extent.kind.is(NodeKind.Integer) || !array.kind.is(NodeKind.Array) { throw unsupported(annotation.span) }
                let scalar = try scalar_type(bytes, element)
                if !scalar.has_scalar_storage() { throw unsupported(element.span) }
                let (suffix, length) = try integer(read bytes[extent.span.begin as usize..extent.span.end as usize], extent.span)
                if let present(kind) = suffix {
                    let limit = kind.integer_mask() >> (kind.is_signed() as u32)
                    if length > limit { throw CheckError(CheckPhase.Type, extent.span, "integer literal is outside its type") }
                }
                let count = (array.children.end - array.children.begin) as usize
                if length != count as u128 {
                    throw CheckError(CheckPhase.Constant, array.span, "constant aggregate length does not match")
                }
                constants.push(Constant(index, initializer, ConstantType.Scalar(scalar), visibility,
                    present(ConstantArrayElements(constants.len() + 1usize, count, item.span, static_storage))))
                for position in array.children.begin..array.children.end {
                    constants.push(Constant(index, parsed.children[position as usize], ConstantType.Scalar(scalar), ModuleVisibility.Private, none))
                }
                continue
            }
            if let present(pointee) = try static_read_pointee(bytes, parsed, annotation), pointee.kind.is(NodeKind.TypeName) {
                constants.push(Constant(index, initializer, ConstantType.StaticText(child(parsed, item, offset + 1u32)), visibility, none))
                continue
            }
            if annotation.kind.is(NodeKind.TypeTuple) ||
                (annotation.kind.is(NodeKind.TypeName) && primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]).is_none()) ||
                annotation.kind.is(NodeKind.TypeApply) {
                constants.push(Constant(index, initializer, ConstantType.Deferred(child(parsed, item, offset + 1u32)), visibility, none))
                continue
            }
            let scalar = try scalar_type(bytes, annotation)
            if scalar.is(Scalar.Unit) {
                throw CheckError(CheckPhase.Feature, annotation.span, "unsupported type in native required constant")
            }
            constants.push(Constant(index, initializer, ConstantType.Scalar(scalar), visibility, none))
            continue
        }
        let (identifier, header, scope) = try signature_header(bytes, parsed, declaration, has_parent)
        let position = headers.len()
        if constant_names.contains_key(identifier) {
            throw CheckError(CheckPhase.Name, item.span, "duplicate value")
        }
        if names.insert(take identifier, position).is_present() {
            throw CheckError(CheckPhase.Name, item.span, "duplicate function")
        }
        headers.push(take header)
        parameters.push(take scope)
    }
    Declarations(List<Function>(), Map<(usize, u32), FunctionId>(), take headers, List<usize?>(), List<usize>(),
        take products, Map<u32, ProductId>(), Map<u32, EnumId>(), Map<(usize, (usize, usize, usize)), ProductId>(), Map<BinaryProductKey, ProductId>(),
        Map<(usize, usize, usize), ProductId>(),
        take enumerations, take aliases, take type_names, Map<u32, usize>(), List<CallableSignature>(), take names, take constant_names,
        take parameters, Map<List<u8>, Imported>(), take imports, take macros, take interface_table, take implementations,
        take nominal_implementations, take inherent_extensions, Map<(bool, usize, List<u8>), FunctionDeclaration>(),
        Map<usize, FunctionDeclaration>(), Map<usize, (interfaces.InterfaceId, usize)>())
}

fn macro_binding(read declarations: List<Declarations>, scope: usize, read spelling: List<u8>): MacroLink? {
    if let present(target) = declarations[scope].macros.get(spelling) {
        return present(MacroLink(*target, target.exported))
    }
    if let present(binding) = declarations[scope].imports.get(spelling) { return binding.macro_link }
    none
}

fn macro_target(read sources: List<SourceModule>, read declarations: List<Declarations>,
    scope: usize, from: usize, read spelling: List<u8>): MacroId? {
    let present(link) = macro_binding(declarations, scope, spelling) else { return none }
    if link.exported || inside_module(sources, from, scope) { present(link.target) } else { none }
}

fn import_scope(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>,
    read libraries: Map<List<u8>, usize>, from: usize,
    path: SyntaxNode, end: u32): usize? throws CheckError {
    let source = source_file(sources, from)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var scope = from
    var relative = true
    for index in path.children.begin..end {
        let component = node(parsed, parsed.children[index as usize])
        let spelling = try name(bytes, parsed, component)
        let raw = read bytes[component.span.begin as usize..component.span.end as usize]
        if index == path.children.begin {
            if let present(mount) = implicit_module(sources, declarations, from, mounts, libraries, spelling) {
                scope = mount
                relative = false
                continue
            }
            if raw == b"self" { continue }
        }
        if relative && raw == b"super" {
            scope = try parent_scope(sources, scope, path.span)
            continue
        }
        relative = false
        let link = if let present(link) = declared_module(sources, scope, spelling) {
            present(link)
        } else { imported_module(declarations, scope, spelling) }
        let present(link) = link else { return none }
        if !visible_at(sources, scope, from, link.visibility) { return none }
        scope = link.index
    }
    present(scope)
}

fn import_binding(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read constants: List<Constant>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, from: usize, scope: usize, bare: bool,
    selector: SyntaxNode, renamed: SyntaxNode?, exported: bool,
    origin: u32, span: Span): (bool, bool) throws CheckError {
    let source = source_file(sources, from)
    let spelling = try name(source.bytes.as_slice(), source.syntax, selector)
    var namespace: usize? = none
    var function: FunctionDeclaration? = none
    var nominal: NominalType? = none
    var constant: usize? = none
    var namespace_public = true
    var function_public = true
    var nominal_public = true
    var constant_public = true
    let accessible = inside_module(sources, from, scope)
    if bare {
        namespace = mounted_module(sources, from, mounts, libraries, spelling)
    }
    if namespace.is_none() {
        if let present(link) = declared_module(sources, scope, spelling) {
            if visible_at(sources, scope, from, link.visibility) {
                namespace = present(link.index)
                namespace_public = if let ModuleVisibility.Public = link.visibility { true } else { false }
            }
        } else if let present(imported) = declarations[scope].imports.get(spelling) {
            if imported.namespace_exported || accessible {
                namespace = imported.namespace
                namespace_public = imported.namespace_public_target
            }
        }
    }
    if let present(index) = declarations[scope].names.get(spelling) {
        let visibility = declarations[scope].function_headers[*index].visibility
        function_public = visibility.exported()
        if visible_at(sources, scope, from, visibility) {
            function = present(FunctionDeclaration(scope, *index))
        }
    } else if let present(imported) = declarations[scope].imports.get(spelling) {
        let imported = *imported
        if accessible || imported.function_exported {
            if let present(target) = imported.function {
                function = present(target)
                function_public = declarations[target.module_index].function_headers[target.index].visibility.exported()
            }
        }
    }
    if let present(target) = declarations[scope].type_names.get(spelling) {
        let visibility = target.visibility(declarations)
        nominal_public = visibility.exported()
        if visible_at(sources, scope, from, visibility) { nominal = present(*target) }
    } else if let present(imported) = declarations[scope].imports.get(spelling) {
        let binding = *imported
        if accessible || binding.nominal_exported {
            if let present(target) = binding.nominal {
                nominal = present(target)
                nominal_public = target.visibility(declarations).exported()
            }
        }
    }
    if let present(index) = declarations[scope].constant_names.get(spelling) {
        let visibility = constants[*index].visibility
        constant_public = visibility.exported()
        if visible_at(sources, scope, from, visibility) { constant = present(*index) }
    } else if let present(imported) = declarations[scope].imports.get(spelling) {
        if (accessible || imported.constant_exported), let present(index) = imported.constant {
            constant = present(index)
            constant_public = constants[index].visibility.exported()
        }
    }
    let macro_definition = macro_target(sources, declarations, scope, from, spelling)
    if namespace.is_none() && function.is_none() && nominal.is_none() && constant.is_none() && macro_definition.is_none() {
        return (false, false)
    }
    if exported, let present(target) = macro_definition, !target.exported {
        throw CheckError(CheckPhase.Name, span, "cannot reexport private or restricted item")
    }
    if exported && ((namespace.is_present() && !namespace_public) || (function.is_present() && !function_public) ||
                    (nominal.is_present() && !nominal_public) || (constant.is_present() && !constant_public)) {
        throw CheckError(CheckPhase.Name, span, "cannot reexport private or restricted item")
    }
    let bound = if let present(renaming) = renamed {
        try name(source.bytes.as_slice(), source.syntax, node(source.syntax, child(source.syntax, renaming, 0)))
    } else { take spelling }
    var binding = if let present(previous) = declarations[from].imports.get(bound) {
        *previous
    } else { Imported(none, none, none, none, 0u32, 0u32, 0u32, 0u32, false, false, false, false, false, none, 0u32) }
    var changed = false
    if let present(target) = namespace {
        let conflict = if let present(prior) = binding.namespace {
            binding.namespace_origin != origin || prior != target
        } else { sources[from].modules.contains_key(bound) }
        if conflict { throw CheckError(CheckPhase.Name, span, "duplicate explicit import binding") }
        changed = binding.namespace.is_none()
        binding.namespace = present(target)
        binding.namespace_origin = origin
        binding.namespace_exported = exported
        binding.namespace_public_target = namespace_public
    }
    if let present(target) = function {
        let conflict = if let present(prior) = binding.function {
            binding.function_origin != origin || prior.module_index != target.module_index || prior.index != target.index
        } else { binding.constant.is_present() || declarations[from].names.contains_key(bound) ||
            declarations[from].constant_names.contains_key(bound) }
        if conflict { throw CheckError(CheckPhase.Name, span, "duplicate explicit import binding") }
        changed = changed || binding.function.is_none()
        binding.function = present(target)
        binding.function_origin = origin
        binding.function_exported = exported
    }
    if let present(target) = nominal {
        let conflict = if let present(prior) = binding.nominal {
            binding.nominal_origin != origin || !prior.is(target)
        } else { declarations[from].type_names.contains_key(bound) }
        if conflict { throw CheckError(CheckPhase.Name, span, "duplicate explicit import binding") }
        changed = changed || binding.nominal.is_none()
        binding.nominal = present(target)
        binding.nominal_origin = origin
        binding.nominal_exported = exported
    }
    if let present(target) = constant {
        let conflict = if let present(prior) = binding.constant {
            binding.constant_origin != origin || prior != target
        } else { binding.function.is_present() || declarations[from].names.contains_key(bound) ||
            declarations[from].constant_names.contains_key(bound) }
        if conflict { throw CheckError(CheckPhase.Name, span, "duplicate explicit import binding") }
        changed = changed || binding.constant.is_none()
        binding.constant = present(target)
        binding.constant_origin = origin
        binding.constant_exported = exported
    }
    if let present(target) = macro_definition {
        let conflict = if let present(prior) = binding.macro_link {
            binding.macro_origin != origin || prior.target.module_index != target.module_index ||
                prior.target.declaration.index != target.declaration.index
        } else { declarations[from].macros.contains_key(bound) }
        if conflict { throw CheckError(CheckPhase.Name, span, "duplicate explicit import binding") }
        changed = changed || binding.macro_link.is_none()
        binding.macro_origin = origin
        binding.macro_link = present(MacroLink(target, exported))
    }
    if changed { let _ = declarations[from].imports.insert(take bound, take binding) }
    (true, changed)
}

fn resolve_imports(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read constants: List<Constant>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, from: usize): (bool, Span?) throws CheckError {
    let parsed = read source_file(sources, from).syntax
    var changed = false
    var unresolved: Span? = none
    for index in 0usize..declarations[from].import_items.len() {
        let declaration = declarations[from].import_items[index]
        let item = node(parsed, declaration.id)
        let path = node(parsed, child(parsed, item, declaration.offset))
        if item.children.end - item.children.begin > declaration.offset + 1u32 {
            let selection = node(parsed, child(parsed, item, declaration.offset + 1u32))
            if selection.kind.is(NodeKind.ImportGroup) {
                let present(scope) = try import_scope(sources, declarations, mounts, libraries, from, path, path.children.end) else {
                    if unresolved.is_none() { unresolved = present(item.span) }
                    continue
                }
                for index in selection.children.begin..selection.children.end {
                    let entry = node(parsed, parsed.children[index as usize])
                    let renamed = if entry.children.end - entry.children.begin == 2u32 {
                        present(node(parsed, child(parsed, entry, 1)))
                    } else { none }
                    let (found, added) = try import_binding(sources, mut declarations, constants, mounts, libraries, from, scope, false,
                        node(parsed, child(parsed, entry, 0)), renamed, declaration.exported, item.span.begin, entry.span)
                    changed = changed || added
                    if !found && unresolved.is_none() { unresolved = present(entry.span) }
                }
                continue
            }
        }
        let end = path.children.end - 1u32
        let present(scope) = try import_scope(sources, declarations, mounts, libraries, from, path, end) else {
            if unresolved.is_none() { unresolved = present(item.span) }
            continue
        }
        let renamed = if item.children.end - item.children.begin > declaration.offset + 1u32 {
            present(node(parsed, child(parsed, item, declaration.offset + 1u32)))
        } else { none }
        let (found, added) = try import_binding(sources, mut declarations, constants, mounts, libraries, from, scope, end == path.children.begin,
            node(parsed, parsed.children[end as usize]), renamed, declaration.exported, item.span.begin, item.span)
        changed = changed || added
        if !found && unresolved.is_none() { unresolved = present(item.span) }
    }
    (changed, unresolved)
}

fn check_body<region r>(read context: Context<region r>, root: NodeId, expected: ValueType,
    required_constant: bool, unsafe_context: bool): CheckedDefinition throws CheckError {
    let parsed = read context.source.syntax
    let result_source = if required_constant { none }
        else { context.declarations[context.owner.module_index].functions[context.owner.index].result_source }
    let slice_result = if let ValueType.BorrowedBytes = expected { true } else { false }
    let byte_result = if let ValueType.ReadByteProduct(_) = expected { true } else { slice_result }
    let cell_result = if let present(source) = result_source {
        if let DataType.ReadOptionalCell(_) = context.declarations[context.owner.module_index].functions[context.owner.index].parameters[source] { true }
        else { false }
    } else { false }
    let cell_return_match = if cell_result { cell_result_match(parsed, root) } else { none }
    if (expected.receiver_borrow_operand().is_present() || slice_result) && result_source.is_none() {
        let block = node(parsed, root)
        if !block.kind.is(NodeKind.Block) || block.children.end - block.children.begin != 1u32 {
            throw unsupported(block.span)
        }
        let mut_result = node(parsed, child(parsed, block, 0u32))
        let result = if mut_result.kind.is(NodeKind.Return) && mut_result.children.end - mut_result.children.begin == 1u32 {
            child(parsed, mut_result, 0u32)
        } else { child(parsed, block, 0u32) }
        let operand = node(parsed, ungroup(parsed, result))
        if !byte_result || !operand.kind.is(NodeKind.Call) {
            if !operand.kind.is(NodeKind.Unary) { throw unsupported(operand.span) }
            let access = try operator_span(parsed, operand)
            if read context.source.bytes.as_slice()[access.begin as usize..access.end as usize] != b"read" {
                throw unsupported(access)
            }
        }
    }
    var first = root
    while node(parsed, first).children.begin != node(parsed, first).children.end {
        first = child(parsed, node(parsed, first), 0u32)
    }
    let begin = first.index as usize
    let count = root.index as usize - begin + 1usize
    if result_source.is_present() && !cell_result {
        let bytes = context.source.bytes.as_slice()
        for index in begin..(begin + count) {
            let item = parsed.nodes[index]
            match item.kind {
                NodeKind.If | NodeKind.While | NodeKind.Loop | NodeKind.For | NodeKind.Match | NodeKind.Try | NodeKind.Capture | NodeKind.Coalesce | NodeKind.OptionalField | NodeKind.Projection =>
                    { throw unsupported(item.span) },
                NodeKind.Binary => {
                    let op = try operator_span(parsed, item)
                    let spelling = read bytes[op.begin as usize..op.end as usize]
                    if spelling == b"&&" || spelling == b"||" { throw unsupported(op) }
                },
                _ => {}
            }
        }
    }
    var body = Body(begin, List<Fact?>(), IntegerTypes(List<IntegerType>()), List<Literal>(), List<NodeId>(),
        List<(Span, ValueType)>(), List<Specialization>(), none, none,
        cell_return_match, Map<usize, usize>(),
        Map<List<u8>, usize>(), List<usize>(), List<Local>(), List<Shadow>(), List<NodeId>(),
        List<LoopScope>(), none, 0usize, required_constant, unsafe_context, node(parsed, root).kind.is(NodeKind.DefaultValue),
        LoanIndex.new(), none, Set<usize>(), none, Map<u32, List<usize>>(), Map<u32, MutArgument>(),
        Set<usize>(), Set<usize>(), Set<(bool, usize)>(), false, none)
    body.expressions.reserve_exact(count)
    for _ in 0usize..count { body.expressions.push(none) }
    let result = match take capture expression(context, mut body, root, true, expected.is_byte_view(), false, present(expected)) {
        success(result) => result,
        failure(error) => {
            match take core.mem.replace(mut body.product_demand, none) {
                present(request) => { return CheckedDefinition.Product(take request) },
                none => {}
            }
            if let present(request) = body.closure_demand { return CheckedDefinition.Closure(request) }
            throw error
        }
    }
    let span = node(parsed, root).span
    if required_constant || match expected {
        ValueType.RegionProduct(_, _) | ValueType.NamedText(_) | ValueType.StaticText | ValueType.TrackedSlice(_, _) => true,
        _ => false
    } {
        try require_type(mut body, result, expected, span)
    } else if let present(value) = result, !body.integers.unify(value, expected) {
        if let present(payload) = expected.optional(), body.integers.unify(value, ValueType.from_data(payload.value_type())) {
            throw unsupported(span)
        }
        let borrowed_static_mismatch = match (value, expected) {
            (ValueType.BorrowedBytes, ValueType.StaticBytes) => true,
            _ => false
        }
        if borrowed_static_mismatch {
            try require_type(mut body, result, expected, span)
        }
        throw CheckError(CheckPhase.Type, span, "function body does not match its declared result type")
    }
    if result.is_present() && byte_result {
        try require_byte_result_source(context, body, root, result_source)
    }
    if result.is_present() && cell_result, let present(source) = result_source {
        try require_cell_result_source(parsed, body, root, source)
    }
    let locals = body.local_count
    var integers = take body.integers
    for (span, value) in body.c_varargs.as_slice() {
        let eligible = if let ValueType.Pointer(pointer) = value {
            DataType.Pointer(pointer).is_c_vararg()
        } else if let ValueType.Concrete(_) | ValueType.Integer(_) = value {
            DataType.Scalar(integers.known(value).or(Scalar.I32)).is_c_vararg()
        } else { false }
        if !eligible { throw CheckError(CheckPhase.Signature, span, "native variadic argument requires a C scalar or thin pointer") }
    }
    let drafts = take body.expressions
    let literals = take body.literals
    let negations = take body.negations
    var expressions = List<Expression?>()
    expressions.reserve_exact(count)
    for draft in take drafts {
        let expression = if let present(fact) = draft {
            let (scalar, product, slice, pointer, enumeration) = match fact.scalar {
                present(ValueType.Product(id)) => {
                    if context.declarations[id.module_index].constructors.contains_key(id.index) {
                        (none, none, present(DataType.ProductPlace(id)), none, none)
                    } else { (none, present(id), none, none, none) }
                },
                present(ValueType.Array(array)) => (none, none, present(DataType.Array(array)), none, none),
                present(ValueType.RegionProduct(id, backing)) => (none, none, present(DataType.RegionProduct(id, backing)), none, none),
                present(ValueType.ReadProduct(id)) => (none, none, present(DataType.ReadProductPlace(id)), none, none),
                present(ValueType.MutReceiverResult(id)) => (none, none, present(DataType.ProductPlace(id)), none, none),
                present(ValueType.ReadByteProduct(id)) => (none, none, present(DataType.ReadByteProduct(id)), none, none),
                present(ValueType.RawBytePointer(id, _)) => (none, none, present(DataType.RawBytePointer(id)), none, none),
                present(ValueType.Enumeration(id)) => (none, none, none, none, present(id)),
                present(ValueType.StaticBytes) | present(ValueType.ByteArray(_)) => (none, none, present(DataType.StaticBytes), none, none),
                present(ValueType.BorrowedBytes) => (none, none, present(DataType.BorrowedBytes), none, none),
                present(ValueType.MutableBytes(backing)) => (none, none, present(DataType.MutableBytes(backing)), none, none),
                present(ValueType.ExclusiveByteDescriptor(id, backing)) => (none, none, present(DataType.ExclusiveByteDescriptor(id, backing)), none, none),
                present(ValueType.TrackedSlice(element, backing)) => (none, none, present(DataType.TrackedSlice(element, backing)), none, none),
                present(ValueType.StaticText) => (none, none, present(DataType.StaticText), none, none),
                present(ValueType.BorrowedText) => (none, none, present(DataType.BorrowedText), none, none),
                present(ValueType.NamedText(index)) => (none, none, present(DataType.NamedText(index)), none, none),
                present(ValueType.BorrowedProducts(id)) => (none, none, present(DataType.BorrowedProducts(id)), none, none),
                present(ValueType.Pointer(pointer)) => (none, none, none, present(pointer), none),
                present(ValueType.AtomicPlace(scalar)) => (none, none, present(DataType.ReadAtomicPointer(scalar)), none, none),
                present(ValueType.AtomicOrdering) => (none, none, present(DataType.AtomicOrdering), none, none),
                present(ValueType.ByteSlicePointer(access)) => (none, none, present(DataType.ByteSlicePointer(access)), none, none),
                present(ValueType.Outcome(_)) | present(ValueType.Optional(_)) | present(ValueType.Callable(_)) | present(ValueType.ConstantArray(_)) =>
                    (none, none, none, none, none),
                present(value) => (present(integers.known(value).or(Scalar.I32)), none, none, none, none),
                none => (none, none, none, none, none)
            }
            let integer = fact.integer
            let outcome = if let present(value) = fact.scalar { value.outcome() } else { none }
            let optional = if let present(value) = fact.scalar { value.optional() } else { none }
            let callable = if let present(ValueType.Callable(id)) = fact.scalar { present(id) } else { none }
            present(Expression(scalar, fact.binding, integer, product, slice, pointer, enumeration, outcome, optional, callable))
        } else { none }
        expressions.push(expression)
    }
    for id in take negations {
        let present(fact) = expressions[id.index as usize - begin] else { panic("missing checked negation") }
        let present(scalar) = fact.scalar else { panic("missing checked negation type") }
        if !scalar.is_signed() && !scalar.is_float() {
            throw CheckError(CheckPhase.Type, node(parsed, id).span, "operator is not available for this scalar type")
        }
    }
    for literal in take literals {
        let index = literal.id.index as usize - begin
        let expression = expressions[index]
        let present(fact) = expression else { panic("missing checked literal") }
        let present(scalar) = fact.scalar else { panic("missing checked literal type") }
        let width = scalar.integer_width()
        let magnitude = literal.magnitude
        let negative = literal.id.index != literal.operand.index
        let limit = if scalar.is_signed() {
            let minimum_magnitude = 1u128 << (width - 1u32)
            if negative { minimum_magnitude } else { minimum_magnitude - 1u128 }
        } else if negative { 0u128 }
        else { scalar.integer_mask() }
        if magnitude > limit {
            let message = match scalar {
                Scalar.I8 => "integer literal is outside the i8 range",
                Scalar.I16 => "integer literal is outside the i16 range",
                Scalar.I32 => "integer literal is outside the i32 range",
                Scalar.I64 => "integer literal is outside the i64 range",
                Scalar.I128 => "integer literal is outside the i128 range",
                Scalar.Isize => "integer literal is outside the isize range",
                Scalar.U8 => "integer literal is outside the u8 range",
                Scalar.U16 => "integer literal is outside the u16 range",
                Scalar.U32 => "integer literal is outside the u32 range",
                Scalar.U64 => "integer literal is outside the u64 range",
                Scalar.U128 => "integer literal is outside the u128 range",
                Scalar.Usize => "integer literal is outside the usize range",
                _ => panic("literal inferred as a non-integer")
            }
            throw CheckError(CheckPhase.Type, node(parsed, literal.operand).span, message)
        }
        let bits = if negative && magnitude != 0u128 { scalar.integer_mask() - magnitude + 1u128 } else { magnitude }
        expressions[index] = present(Expression(present(scalar), fact.binding, present(bits), none, none, none, none, none, none, none))
    }
    CheckedDefinition.Body(BodyFacts(begin, take expressions, take body.mutable_arguments, take body.addressed_locals, take body.addressed_parameters,
        take body.taken_places),
        locals, take body.specializations)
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
    read libraries: Map<List<u8>, usize>, id: EnumId): (ObjectLayout, List<List<DataType>>) throws CheckError {
    let source = source_file(sources, id.module_index)
    let item = read declarations[id.module_index].enumerations[id.index]
    let package_mounts = read mounts[sources[id.module_index].package_index]
    var layout = ProductLayout.new()
    let _ = layout.append(item.representation.hosted_layout())
    var variants = with_capacity<List<DataType>>(item.variants.len())
    if item.application.is_present() {
        let span = node(source.syntax, item.declaration).span
        for variant in item.variants.as_slice() {
            var types = with_capacity<DataType>(variant.types.len())
            for field in variant.types.as_slice() {
                let field_type = match field {
                    DataType.Scalar(scalar) => FieldType.Scalar(scalar),
                    DataType.Product(target) => {
                        if item.copyable && !declarations[target.module_index].products[target.index].copyable {
                            throw CheckError(CheckPhase.Type, span, "Copy enum payload is not Copy")
                        }
                        if item.copyable && !layouts[target.module_index][target.index].value_eligible {
                            throw unsupported(span)
                        }
                        FieldType.Product(target)
                    },
                    DataType.Enumeration(target) => {
                        let payload = read declarations[target.module_index].enumerations[target.index]
                        if item.copyable && !payload.copyable {
                            throw CheckError(CheckPhase.Type, span, "Copy enum payload is not Copy")
                        }
                        if payload.variants.is_empty() { throw unsupported(span) }
                        FieldType.Enumeration(target)
                    },
                    DataType.Pointer(pointer) => FieldType.ThinPointer(pointer.access, pointer.pointee),
                    _ => { throw unsupported(span) }
                }
                let present(_) = layout.append(try field_layout(layouts, declarations, field_type, span)) else {
                    throw CheckError(CheckPhase.Type, span, "enum size exceeds target address space")
                }
                types.push(field)
            }
            variants.push(take types)
        }
        return (layout.finish(), take variants)
    }
    for variant in item.variants.as_slice() {
        let fields = variant.fields
        var types = with_capacity<DataType>((fields.end - fields.begin) as usize)
        for field in fields.begin..fields.end {
            let annotation = node(source.syntax, source.syntax.children[field as usize])
            if let present(pointee) = try enum_borrow_payload(source.bytes.as_slice(), source.syntax, item, annotation) {
                let target = try product_pointee(sources, declarations, package_mounts, libraries, id.module_index, none, pointee)
                let Pointee.Product(product) = target else { throw unsupported(pointee.span) }
                let fat = has_byte_tail(layouts[product.module_index][product.index])
                let present(_) = layout.append(ObjectLayout(if fat { 16u64 } else { 8u64 }, 8u64)) else {
                    throw CheckError(CheckPhase.Type, annotation.span, "enum size exceeds target address space")
                }
                types.push(if fat { DataType.ReadByteProduct(product) } else { DataType.ReadProductPlace(product) })
                continue
            }
            let ty = try product_field_type(sources, declarations, package_mounts, libraries, id.module_index, none, annotation)
            let field_type = match ty {
                FieldType.Scalar(scalar) => {
                    if scalar.is(Scalar.Never) { throw unsupported(annotation.span) }
                    DataType.Scalar(scalar)
                },
                FieldType.Enumeration(target) => {
                    let payload = read declarations[target.module_index].enumerations[target.index]
                    if item.copyable && !payload.copyable {
                        throw CheckError(CheckPhase.Type, annotation.span, "Copy enum payload is not Copy")
                    }
                    if payload.variants.is_empty() { throw unsupported(annotation.span) }
                    DataType.Enumeration(target)
                },
                FieldType.Product(target) => {
                    if item.copyable && !declarations[target.module_index].products[target.index].copyable {
                        throw CheckError(CheckPhase.Type, annotation.span, "Copy enum payload is not Copy")
                    }
                    if item.copyable && !layouts[target.module_index][target.index].value_eligible {
                        throw unsupported(annotation.span)
                    }
                    DataType.Product(target)
                },
                FieldType.Optional(payload) => {
                    if let mettle_types.CopyPayload.Product(target) = payload,
                        !layouts[target.module_index][target.index].value_eligible { throw unsupported(annotation.span) }
                    DataType.Optional(payload)
                },
                FieldType.StaticText => DataType.StaticText,
                FieldType.StaticBytes => DataType.StaticBytes,
                FieldType.ThinPointer(access, Pointee.Scalar(scalar)) => {
                    if !scalar.has_scalar_storage() { throw unsupported(annotation.span) }
                    DataType.Pointer(mettle_types.ThinPointer(access, Pointee.Scalar(scalar)))
                },
                _ => { throw unsupported(annotation.span) }
            }
            let present(_) = layout.append(try field_layout(layouts, declarations, ty, annotation.span)) else {
                throw CheckError(CheckPhase.Type, annotation.span, "enum size exceeds target address space")
            }
            types.push(field_type)
        }
        variants.push(take types)
    }
    (layout.finish(), take variants)
}

type ProductState {
    fields: List<ProductField>
    layout: ObjectLayout?
    entered: bool
    value_eligible: bool
    read_eligible: bool
    region_field: usize?
}

fn has_byte_tail(read state: ProductState): bool {
    !state.fields.is_empty() && match state.fields[0usize].field_type {
        FieldType.ByteTail => true,
        _ => false
    }
}

fn ref_cell_payload(read declarations: List<Declarations>, read layouts: List<List<ProductState>>, id: ProductId): Pointee? {
    let cells = read declarations[id.module_index].ref_cells
    if cells.is_empty() { return none }
    let fields = read layouts[id.module_index][id.index].fields
    if fields.len() != 2usize { return none }
    let payload = match fields[1usize].field_type {
        FieldType.Scalar(scalar) => Pointee.Scalar(scalar),
        FieldType.Product(product) => Pointee.Product(product),
        FieldType.Enumeration(enumeration) => Pointee.Enumeration(enumeration),
        _ => { return none }
    }
    if let present(cell) = cells.get(payload.identity_key()), cell.is(id) { present(payload) } else { none }
}

fn ref_cell_instance(read declarations: List<Declarations>, owner: usize, argument: GenericArgument): ProductId? {
    let GenericArgument.Named(payload) = argument else { return none }
    let present(cell) = declarations[owner].ref_cells.get(payload.identity_key()) else { return none }
    present(*cell)
}

fn owned_effect_payload(read declarations: List<Declarations>, read layouts: List<List<ProductState>>,
    payload: EffectPayload, structural: bool, mut seen: Set<(usize, usize)>, mut pending: List<ProductId>): bool {
    match payload {
        EffectPayload.Scalar(scalar) => !scalar.is(Scalar.Never),
        EffectPayload.OptionalScalar(_) | EffectPayload.OptionalProduct(_) | EffectPayload.OptionalEnumeration(_) | EffectPayload.Pointer(_) => true,
        EffectPayload.Product(target) => {
            if layouts[target.module_index][target.index].value_eligible { true }
            else if structural {
                if seen.insert((target.module_index, target.index)) { pending.push(target) }
                true
            } else { false }
        },
        EffectPayload.Enumeration(target) => declarations[target.module_index].enumerations[target.index].copyable &&
            declarations[target.module_index].enumerations[target.index].value_eligible
    }
}

fn owned_product_value(read declarations: List<Declarations>, read layouts: List<List<ProductState>>, id: ProductId): bool {
    var pending = List<ProductId>()
    var seen = Set<(usize, usize)>()
    var product = id
    while true {
        let header = read declarations[product.module_index].products[product.index]
        let state = read layouts[product.module_index][product.index]
        if header.copyable || !state.read_eligible || state.layout.is_none() { return false }
        let structural = (header.application.is_present() && header.destructor.is_none()) ||
            header.members.kind.is(NodeKind.TypeTuple) ||
            ref_cell_payload(declarations, layouts, product).is_present()
        for member in state.fields.as_slice() {
            let supported = match member.field_type {
                FieldType.Scalar(scalar) => !scalar.is(Scalar.Never),
                FieldType.StaticBytes | FieldType.StaticText | FieldType.Callable(_) | FieldType.Optional(_) => true,
                FieldType.ThinPointer(_, Pointee.Scalar(Scalar.U8) | Pointee.Product(_)) => true,
                FieldType.Product(target) => {
                    if layouts[target.module_index][target.index].value_eligible { true }
                    else if structural {
                        if seen.insert((target.module_index, target.index)) { pending.push(target) }
                        true
                    } else { false }
                },
                FieldType.Outcome(outcome) =>
                    owned_effect_payload(declarations, layouts, outcome.ok, structural, mut seen, mut pending) &&
                    owned_effect_payload(declarations, layouts, outcome.err, structural, mut seen, mut pending),
                FieldType.Enumeration(target) => declarations[target.module_index].enumerations[target.index].copyable &&
                    declarations[target.module_index].enumerations[target.index].value_eligible,
                _ => false
            }
            if !supported { return false }
        }
        let present(next) = pending.pop() else { return true }
        product = next
    }
}

fn materialize_binary_product(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut applications: ProductApplications, request: BinaryProductDemand): Unit throws CheckError {
    let origin = request.origin
    let owner = origin.module_index
    let first = Pointee.Product(request.first)
    let second = Pointee.Product(request.second)
    let key = binary_product_key(origin, first, second)
    let arguments = alloc.vec.from_array([TypeIdentity.Named(first), TypeIdentity.Named(second)])
    let id = intern_product_application(declarations, mut applications, origin, take arguments, request.span, 0usize)
    let present((product, depth)) = applications.fields.pop() else { throw unsupported(request.span) }
    try resolve_application_fields(sources, mut declarations, mounts, libraries, mut applications, product, depth)
    if !applications.fields.is_empty() { throw unsupported(request.span) }
    let present(header) = applications.pending[owner].pop() else { throw unsupported(request.span) }
    var header = take header
    let fields = product_application_fields(mut header)
    declarations[owner].products.push(take header)
    layouts[owner].push(ProductState(take fields, none, false, false, true, none))
    var work = alloc.vec.from_array([LayoutWork.StartProduct(id, request.span)])
    var enum_entered = List<List<bool>>()
    try finish_product_layouts(sources, mut declarations, mounts, libraries, mut layouts, mut enum_entered, mut work)
    let _ = declarations[owner].binary_product_instances.insert(take key, id)
}

fn materialize_ref_cell(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, owner: usize, payload: Pointee, span: Span): Unit throws CheckError {
    var header = ref_cell_header(sources, owner, payload)
    let fields = core.mem.replace(mut header.tuple_fields, none).or_panic()
    let id = ProductId(owner, declarations[owner].products.len())
    declarations[owner].products.push(take header)
    layouts[owner].push(ProductState(take fields, none, false, false, true, none))
    var work = alloc.vec.from_array([LayoutWork.StartProduct(id, span)])
    var enum_entered = List<List<bool>>()
    try finish_product_layouts(sources, mut declarations, mounts, libraries, mut layouts, mut enum_entered, mut work)
    let key = payload.identity_key()
    let _ = declarations[owner].ref_cells.insert(take key, id)
}

fn materialize_tuple(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut applications: ProductApplications,
    owner: usize, annotation: NodeId, read components: [TupleComponent]): Unit throws CheckError {
    let parsed = read source_file(sources, owner).syntax
    let tuple = node(parsed, annotation)
    let id = try intern_tuple(declarations, mut applications, parsed, owner, tuple, components)
    var header = applications.pending[owner].pop().or_panic()
    let copyable = header.copyable
    let fields = core.mem.replace(mut header.tuple_fields, none).or_panic()
    declarations[owner].products.push(take header)
    layouts[owner].push(ProductState(take fields, none, false, copyable, true, none))
    var work = alloc.vec.from_array([LayoutWork.StartProduct(id, tuple.span)])
    var enum_entered = List<List<bool>>()
    try finish_product_layouts(sources, mut declarations, mounts, libraries, mut layouts, mut enum_entered, mut work)
}

fn read_product_type(id: ProductId, read state: ProductState): DataType {
    if has_byte_tail(state) { DataType.ReadByteProduct(id) } else { DataType.ReadProductPlace(id) }
}

copy type LayoutFrame {
    id: ProductId
    next: usize
    layout: ProductLayout
}

copy enum LayoutWork {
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

fn prune_product_storage(mut states: List<List<ProductState>>, mut declarations: List<Declarations>): Unit {
    var invalid = List<StorageUser>()
    for owner in 0usize..states.len() {
        for index in 0usize..states[owner].len() {
            let state = read states[owner][index]
            if !state.value_eligible && !state.read_eligible && state.region_field.is_none() { continue }
            for field in state.fields.as_slice() {
                if let FieldType.ThinPointer(_, Pointee.Product(target)) = field.field_type,
                    !thin_pointee(Pointee.Product(target), states) {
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
                match field.field_type {
                    FieldType.ThinPointer(_, Pointee.Product(target)) =>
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
                                EffectPayload.Product(target) => {
                                    add_storage_dependency(mut users, StorageGate.Value(target),
                                        StorageUser.Product(id, true, read_needs_value), states, declarations)
                                    if !read_needs_value && state.read_eligible {
                                        add_storage_dependency(mut users, StorageGate.Read(target),
                                            StorageUser.Product(id, false, true), states, declarations)
                                    }
                                },
                                EffectPayload.OptionalProduct(target) =>
                                    add_storage_dependency(mut users, StorageGate.Value(target), both, states, declarations),
                                EffectPayload.Enumeration(target) | EffectPayload.OptionalEnumeration(target) =>
                                    add_storage_dependency(mut users, StorageGate.Enumeration(target), both, states, declarations),
                                _ => {}
                            }
                        }
                    },
                    _ => {}
                }
            }
        }
        for index in 0usize..declarations[owner].enumerations.len() {
            let item = read declarations[owner].enumerations[index]
            if !item.value_eligible { continue }
            let user = StorageUser.Enumeration(EnumId(owner, index))
            for variant in item.variants.as_slice() {
                for field in variant.types.as_slice() {
                    let gate = match field {
                        DataType.Product(target) | DataType.Optional(mettle_types.CopyPayload.Product(target)) => StorageGate.Read(target),
                        DataType.Enumeration(target) | DataType.Optional(mettle_types.CopyPayload.Enumeration(target)) => StorageGate.Enumeration(target),
                        _ => { continue }
                    }
                    add_storage_dependency(mut users, gate, user, states, declarations)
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

fn layout_products(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>): List<List<ProductState>> throws CheckError {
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
                    none => try product_fields(sources, declarations, package_mounts, libraries, ProductId(module_index, index))
                }
            }
            let header = read declarations[module_index].products[index]
            let concrete_destructor = if let present(application) = header.application.as_view() {
                application.destructor_body.is_present()
            } else {
                header.destructor.is_present() && header.parameters.is_empty() && header.regions.is_empty() && !header.c_layout
            }
            if header.parameters.is_empty() {
                work.push(LayoutWork.StartProduct(ProductId(module_index, index), node(parsed, header.declaration).span))
            }
            products.push(ProductState(take fields, none, false,
                header.copyable && !header.c_layout && header.regions.len() <= 1usize && header.parameters.is_empty(),
                !header.c_layout && header.regions.is_empty() && header.parameters.is_empty() &&
                    (header.destructor.is_none() || concrete_destructor),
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
    try finish_product_layouts(sources, mut declarations, mounts, libraries, mut states, mut enum_entered, mut work)
    prune_product_storage(mut states, mut declarations)
    for owner in 0usize..states.len() {
        for index in 0usize..states[owner].len() {
            if let present(field) = states[owner][index].region_field,
                let FieldType.RegionSlice(Pointee.Product(element), _) = states[owner][index].fields[field].field_type,
                !states[element.module_index][element.index].value_eligible {
                states[owner][index].region_field = none
            }
        }
    }
    states
}

fn product_application_fields(mut header: ProductHeader): List<ProductField> {
    let application = core.mem.replace(mut header.application, none).or_panic()
    let fields = take application.fields
    header.application = present(ProductApplication(application.origin, take application.arguments,
        List<ProductField>(), application.span, application.destructor_body))
    fields
}

fn finish_product_layouts(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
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
                    throw CheckError(CheckPhase.Type, span, "recursive by-value enum has no finite layout")
                }
                enum_entered[id.module_index][id.index] = true
                work.push(LayoutWork.FinishEnum(id))
                if item.application.is_present() {
                    for variant in item.variants.as_slice() {
                        for field in variant.types.as_slice() {
                            match field {
                                DataType.Product(target) | DataType.Optional(mettle_types.CopyPayload.Product(target)) =>
                                    work.push(LayoutWork.StartProduct(target, span)),
                                DataType.Enumeration(target) => {
                                    if declarations[target.module_index].enumerations[target.index].has_payloads {
                                        work.push(LayoutWork.StartEnum(target, span))
                                    }
                                },
                                _ => {}
                            }
                        }
                    }
                    continue
                }
                let source = source_file(sources, id.module_index)
                let parsed = read source.syntax
                let package_mounts = read mounts[sources[id.module_index].package_index]
                for variant in item.variants.as_slice() {
                    for field in variant.fields.begin..variant.fields.end {
                        let annotation = node(parsed, parsed.children[field as usize])
                        if (try enum_borrow_payload(source.bytes.as_slice(), parsed, item, annotation)).is_present() { continue }
                        match try product_field_type(sources, declarations, package_mounts, libraries,
                            id.module_index, none, annotation) {
                            FieldType.Product(target) | FieldType.Optional(mettle_types.CopyPayload.Product(target)) =>
                                work.push(LayoutWork.StartProduct(target, annotation.span)),
                            FieldType.Enumeration(target) => {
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
                let (layout, variants) = try payload_enum_layout(sources, declarations, states, mounts, libraries, id)
                var eligible = declarations[id.module_index].enumerations[id.index].regions.is_empty()
                for types in variants.as_slice() {
                    for field in types.as_slice() {
                        if let DataType.Product(target) | DataType.Optional(mettle_types.CopyPayload.Product(target)) = field {
                            let state = read states[target.module_index][target.index]
                            if !state.read_eligible || state.layout.is_none() { eligible = false }
                        }
                        if let DataType.Enumeration(target) | DataType.Optional(mettle_types.CopyPayload.Enumeration(target)) = field,
                            !declarations[target.module_index].enumerations[target.index].value_eligible { eligible = false }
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
                    states[id.module_index][id.index].layout = present(frame.layout.finish())
                    if !states[id.module_index][id.index].value_eligible {
                        states[id.module_index][id.index].region_field = none
                    }
                    if !declarations[id.module_index].products[id.index].regions.is_empty() {
                        states[id.module_index][id.index].value_eligible = false
                    }
                    continue
                }
                let field_type = states[id.module_index][id.index].fields[next].field_type
                let declaration = states[id.module_index][id.index].fields[next].declaration
                let parsed = read source_file(sources, id.module_index).syntax
                let span = node(parsed, declaration).span
                let dependency = match field_type {
                    FieldType.Product(target) | FieldType.Optional(mettle_types.CopyPayload.Product(target)) => present(target),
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
                        throw CheckError(CheckPhase.Type, span, "Copy product field is not Copy")
                    }
                    if let FieldType.Optional(_) = field_type, !target_state.value_eligible { throw unsupported(span) }
                }
                if let FieldType.Outcome(outcome) = field_type {
                    var waiting = false
                    for arm in [outcome.ok, outcome.err] {
                        match arm {
                            EffectPayload.Product(target) | EffectPayload.OptionalProduct(target) => {
                                let target_state = read states[target.module_index][target.index]
                                if has_byte_tail(target_state) { throw unsupported(span) }
                                if target_state.layout.is_none() {
                                    if !waiting { work.push(LayoutWork.Product(frame)) }
                                    work.push(LayoutWork.StartProduct(target, span))
                                    waiting = true
                                } else {
                                    if declarations[id.module_index].products[id.index].copyable &&
                                        !declarations[target.module_index].products[target.index].copyable {
                                        throw CheckError(CheckPhase.Type, span, "Copy product field is not Copy")
                                    }
                                    if let EffectPayload.OptionalProduct(_) = arm, !target_state.value_eligible {
                                        throw unsupported(span)
                                    }
                                }
                            },
                            EffectPayload.Enumeration(target) | EffectPayload.OptionalEnumeration(target) => {
                                let enumeration = read declarations[target.module_index].enumerations[target.index]
                                if declarations[id.module_index].products[id.index].copyable && !enumeration.copyable {
                                    throw CheckError(CheckPhase.Type, span, "Copy product field is not Copy")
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
                if let FieldType.Enumeration(target) = field_type {
                    let enumeration = read declarations[target.module_index].enumerations[target.index]
                    if declarations[id.module_index].products[id.index].copyable && !enumeration.copyable {
                        throw CheckError(CheckPhase.Type, span, "Copy product field is not Copy")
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
                        FieldType.StaticBytes | FieldType.StaticText | FieldType.Optional(_) | FieldType.Callable(_) | FieldType.ByteSlicePointer(_) => true,
                        FieldType.ThinPointer(_, Pointee.Scalar(Scalar.U8) | Pointee.Product(_)) => true,
                        FieldType.Outcome(outcome) =>
                            effect_payload_value_eligible(outcome.ok, states, declarations) &&
                            effect_payload_value_eligible(outcome.err, states, declarations),
                        FieldType.RegionSlice(pointee, 0usize) => {
                            if states[id.module_index][id.index].region_field.is_present() ||
                                SliceElement.from_pointee(pointee).is_none() { false }
                            else {
                                states[id.module_index][id.index].region_field = present(next)
                                true
                            }
                        },
                        _ => false
                    }
                }
                let layout = try field_layout(states, declarations, field_type, span)
                let present(offset) = frame.layout.append(layout) else {
                    throw CheckError(CheckPhase.Type, span, "product size exceeds target address space")
                }
                if !eligible { states[id.module_index][id.index].value_eligible = false }
                let readable = if declarations[id.module_index].products[id.index].destructor.is_present() {
                    eligible && if let FieldType.RegionSlice(_, _) = field_type { false } else { true }
                } else if let present(target) = dependency { states[target.module_index][target.index].read_eligible }
                    else if let FieldType.Outcome(outcome) = field_type {
                        effect_payload_read_eligible(outcome.ok, states, declarations) &&
                        effect_payload_read_eligible(outcome.err, states, declarations)
                    }
                    else if let FieldType.RegionSlice(_, _) = field_type { false }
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

fn collect_scopes(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, macro_only: bool): (List<Declarations>, List<Constant>) throws CheckError {
    var declarations = List<Declarations>()
    var constant_items = List<Constant>()
    var static_count = 0usize
    for index in 0usize..sources.len() {
        declarations.push(try collect(sources, index, mut constant_items, mut static_count, mounts[sources[index].package_index], libraries, macro_only))
    }
    while true {
        var changed = false
        var unresolved: Span? = none
        for index in 0usize..sources.len() {
            let (added, missing) = try resolve_imports(sources, mut declarations, constant_items, mounts[sources[index].package_index], libraries, index)
            changed = changed || added
            if unresolved.is_none() { unresolved = missing }
        }
        if !changed {
            if !macro_only, let present(span) = unresolved {
                throw CheckError(CheckPhase.Name, span, "unresolved or inaccessible import")
            }
            break
        }
    }
    (take declarations, take constant_items)
}

copy enum TypeBindings { Empty, Outer, Local(usize) }

copy type ApplicationFrame {
    origin: ProductId
    is_enum: bool
    scope: usize
    actuals: SyntaxNode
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

fn effect_payload_value_eligible(payload: EffectPayload, read states: List<List<ProductState>>,
    read declarations: List<Declarations>): bool {
    match payload {
        EffectPayload.Scalar(scalar) => !scalar.is(Scalar.Never),
        EffectPayload.Product(target) => states[target.module_index][target.index].value_eligible,
        EffectPayload.Enumeration(target) => declarations[target.module_index].enumerations[target.index].copyable &&
            declarations[target.module_index].enumerations[target.index].value_eligible,
        EffectPayload.OptionalScalar(_) | EffectPayload.OptionalProduct(_) | EffectPayload.OptionalEnumeration(_) | EffectPayload.Pointer(_) => true
    }
}

fn effect_payload_read_eligible(payload: EffectPayload, read states: List<List<ProductState>>,
    read declarations: List<Declarations>): bool {
    match payload {
        EffectPayload.Scalar(scalar) => !scalar.is(Scalar.Never),
        EffectPayload.Product(target) => states[target.module_index][target.index].read_eligible,
        EffectPayload.Enumeration(target) => declarations[target.module_index].enumerations[target.index].copyable &&
            declarations[target.module_index].enumerations[target.index].value_eligible,
        EffectPayload.OptionalScalar(_) | EffectPayload.OptionalProduct(_) | EffectPayload.OptionalEnumeration(_) | EffectPayload.Pointer(_) => true
    }
}

copy enum TypeWork {
    EnterAlias(AliasId, usize), LeaveAlias(AliasId),
    Target(usize, SyntaxNode, TypeBindings, usize, bool), Tuple(usize, SyntaxNode),
    PushTuplePointee, FinishTupleOutcome(Span, bool, bool),
    Argument(ApplicationFrame), Bind(ApplicationFrame, TypeIdentity?), RefCell(usize)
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

fn tuple_key(read components: [TupleComponent]): List<(usize, usize, usize)> {
    var key = with_capacity<(usize, usize, usize)>(components.len())
    for component in components { component.append_key(mut key) }
    key
}

fn effect_payload_copyable(read declarations: List<Declarations>, read applications: ProductApplications,
    payload: EffectPayload): bool {
    match payload {
        EffectPayload.Product(id) => {
            let base = declarations[id.module_index].products.len()
            let header = if id.index < base { read declarations[id.module_index].products[id.index] }
                else { read applications.pending[id.module_index][id.index - base] }
            header.copyable
        },
        EffectPayload.Enumeration(id) => declarations[id.module_index].enumerations[id.index].copyable,
        _ => true
    }
}

fn effect_payload_from_pointee(value: Pointee, optional: bool, span: Span): EffectPayload throws CheckError {
    match value {
        Pointee.Scalar(Scalar.Never) => { throw unsupported(span) },
        Pointee.Scalar(scalar) => if optional { EffectPayload.OptionalScalar(scalar) } else { EffectPayload.Scalar(scalar) },
        Pointee.Product(id) => if optional { EffectPayload.OptionalProduct(id) } else { EffectPayload.Product(id) },
        Pointee.Enumeration(id) => if optional { EffectPayload.OptionalEnumeration(id) } else { EffectPayload.Enumeration(id) }
    }
}

fn intern_tuple(read declarations: List<Declarations>, mut applications: ProductApplications,
    read parsed: Parsed, owner: usize, tuple: SyntaxNode, read components: [TupleComponent]): ProductId throws CheckError {
    let key = tuple_key(components)
    if let present(existing) = applications.tuples.get(key) { return *existing }
    let count = components.len()
    var name = b"(".to_vec()
    var fields = with_capacity<ProductField>(count)
    var copyable = true
    for index in 0usize..count {
        let component = components[index]
        if index != 0usize { name.extend_from_slice(b", ") }
        let field = match component {
            TupleComponent.Pointee(Pointee.Scalar(scalar)) => {
                name.extend_from_slice(scalar.spelling().as_bytes())
                FieldType.Scalar(scalar)
            },
            TupleComponent.Pointee(Pointee.Product(id)) => {
                let base = declarations[id.module_index].products.len()
                let header = if id.index < base { read declarations[id.module_index].products[id.index] }
                    else { read applications.pending[id.module_index][id.index - base] }
                if header.members.kind.is(NodeKind.TypeTuple) || !header.regions.is_empty() {
                    throw unsupported(node(parsed, child(parsed, tuple, index as u32)).span)
                }
                name.extend_from_slice(header.name.as_slice())
                copyable = copyable && header.copyable
                FieldType.Product(id)
            },
            TupleComponent.Pointee(Pointee.Enumeration(id)) => {
                let header = read declarations[id.module_index].enumerations[id.index]
                name.extend_from_slice(header.name.as_slice())
                copyable = copyable && header.copyable
                FieldType.Enumeration(id)
            },
            TupleComponent.Outcome(outcome) => {
                name.extend_from_slice(b"Outcome")
                copyable = copyable &&
                    effect_payload_copyable(declarations, applications, outcome.ok) &&
                    effect_payload_copyable(declarations, applications, outcome.err)
                FieldType.Outcome(outcome)
            }
        }
        fields.push(ProductField(tuple_field_name(index), field, 0u64, true,
            child(parsed, tuple, index as u32)))
    }
    name.push(b')')
    let product = ProductId(owner, declarations[owner].products.len() + applications.pending[owner].len())
    let declaration = child(parsed, tuple, 0u32)
    applications.pending[owner].push(ProductHeader(declaration, take name, tuple, Map<List<u8>, usize>(),
        List<ProductParameter>(), none, none, false, copyable, ModuleVisibility.Private, none, present(take fields), 0u8))
    let stored = product
    let _ = applications.tuples.insert(take key, take stored)
    product
}

fn resolve_concrete_type(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, mut applications: ProductApplications,
    read outer: Map<List<u8>, TypeIdentity>, first: TypeWork): Pointee throws CheckError {
    var work = List<TypeWork>()
    var values = List<Pointee>()
    var tuple_components = List<TupleComponent>()
    var environments = List<ApplicationBindings>()
    work.push(first)
    while let present(step) = work.pop() {
        match step {
            TypeWork.EnterAlias(id, depth) => {
                let header = declarations[id.module_index].aliases[id.index]
                let parsed = read source_file(sources, id.module_index).syntax
                match header.state {
                    AliasState.Resolved(value) => { values.push(value) },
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
            TypeWork.Target(scope, annotation, bindings, depth, alias_rhs) => {
                let source = source_file(sources, scope)
                let parsed = read source.syntax
                let package_mounts = read mounts[sources[scope].package_index]
                if let present((core, payload)) = try ref_cell_application(sources, declarations, package_mounts, libraries, scope, annotation) {
                    work.push(TypeWork.RefCell(core))
                    work.push(TypeWork.Target(scope, payload, bindings, depth, alias_rhs))
                } else if annotation.kind.is(NodeKind.TypeGroup) && alias_rhs {
                    work.push(TypeWork.Target(scope, node(parsed, child(parsed, annotation, 0u32)), bindings, depth, true))
                } else if annotation.kind.is(NodeKind.TypeTuple) && alias_rhs {
                    work.push(TypeWork.Tuple(scope, annotation))
                    var position = annotation.children.end
                    while position > annotation.children.begin {
                        position -= 1u32
                        let member = node(parsed, parsed.children[position as usize])
                        if member.kind.is(NodeKind.TypeOutcome) {
                            let arguments = node(parsed, child(parsed, member, 1u32))
                            if arguments.children.end - arguments.children.begin != 2u32 { throw unsupported(member.span) }
                            let ok_raw = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
                            let err_raw = try generic_type_argument(parsed, child(parsed, arguments, 1u32))
                            let ok_opt = ok_raw.kind.is(NodeKind.TypeOptional)
                            let err_opt = err_raw.kind.is(NodeKind.TypeOptional)
                            let ok_target = if ok_opt { node(parsed, child(parsed, ok_raw, 0u32)) } else { ok_raw }
                            let err_target = if err_opt { node(parsed, child(parsed, err_raw, 0u32)) } else { err_raw }
                            work.push(TypeWork.FinishTupleOutcome(member.span, ok_opt, err_opt))
                            work.push(TypeWork.Target(scope, err_target, bindings, depth, true))
                            work.push(TypeWork.Target(scope, ok_target, bindings, depth, true))
                        } else {
                            work.push(TypeWork.PushTuplePointee)
                            work.push(TypeWork.Target(scope, member, bindings, depth, true))
                        }
                    }
                } else if annotation.kind.is(NodeKind.TypeApply) {
                    if depth >= 128usize {
                        throw CheckError(CheckPhase.Limit, annotation.span, "generic type expansion limit exceeded")
                    }
                    let base = node(parsed, child(parsed, annotation, 0u32))
                    if !base.kind.is(NodeKind.TypeName) { throw unsupported(base.span) }
                    let present(target) = try annotation_nominal(sources, declarations, package_mounts,
                        libraries, scope, base) else {
                        if alias_rhs { throw CheckError(CheckPhase.Name, base.span, "unresolved type alias target") }
                        throw unsupported(base.span)
                    }
                    let (origin, is_enum, param_count) = match target {
                        NominalType.Product(origin) => {
                            let header = read declarations[origin.module_index].products[origin.index]
                            if header.parameters.is_empty() || !header.regions.is_empty() || header.c_layout { throw unsupported(base.span) }
                            (origin, false, header.parameters.len())
                        },
                        NominalType.Enumeration(origin) => {
                            let header = read declarations[origin.module_index].enumerations[origin.index]
                            if header.parameters.is_empty() || !header.regions.is_empty() { throw unsupported(base.span) }
                            (ProductId(origin.module_index, origin.index), true, header.parameters.len())
                        },
                        _ => { throw unsupported(base.span) }
                    }
                    let actuals = node(parsed, child(parsed, annotation, 1u32))
                    if (actuals.children.end - actuals.children.begin) as usize > param_count {
                        throw CheckError(CheckPhase.Type, actuals.span, "excess generic type arguments")
                    }
                    let environment = environments.len()
                    environments.push(ApplicationBindings(Map<List<u8>, TypeIdentity>(), with_capacity<TypeIdentity>(param_count)))
                    work.push(TypeWork.Argument(ApplicationFrame(origin, is_enum, scope, actuals, bindings, environment,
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
                            let TypeIdentity.Named(ty) = value else { throw unsupported(annotation.span) }
                            values.push(ty)
                            continue
                        }
                        if let present(scalar) = primitive_scalar(spelling.as_slice()) { values.push(Pointee.Scalar(scalar)); continue }
                    }
                    let present(target) = try annotation_nominal(sources, declarations, package_mounts,
                        libraries, scope, annotation) else {
                        if alias_rhs { throw CheckError(CheckPhase.Name, annotation.span, "unresolved type alias target") }
                        throw unsupported(annotation.span)
                    }
                    if let NominalType.Alias(id) = target {
                        work.push(TypeWork.EnterAlias(id, depth))
                    } else { values.push(try concrete_nominal(declarations, target, annotation.span)) }
                } else {
                    values.push(try product_pointee(sources, declarations, package_mounts, libraries, scope, none, annotation))
                }
            },
            TypeWork.PushTuplePointee => {
                let value = values.pop().or_panic()
                tuple_components.push(TupleComponent.Pointee(value))
            },
            TypeWork.FinishTupleOutcome(span, ok_opt, err_opt) => {
                let err_pointee = values.pop().or_panic()
                let ok_pointee = values.pop().or_panic()
                let ok = try effect_payload_from_pointee(ok_pointee, ok_opt, span)
                let err = try effect_payload_from_pointee(err_pointee, err_opt, span)
                tuple_components.push(TupleComponent.Outcome(OutcomeType(ok, err)))
            },
            TypeWork.Tuple(scope, tuple) => {
                let count = (tuple.children.end - tuple.children.begin) as usize
                let mark = tuple_components.len() - count
                let id = try intern_tuple(declarations, mut applications, source_file(sources, scope).syntax,
                    scope, tuple, read tuple_components.as_slice()[mark..])
                tuple_components.truncate(mark)
                values.push(Pointee.Product(id))
            },
            TypeWork.RefCell(core) => {
                let payload = values.pop().or_panic()
                values.push(Pointee.Product(intern_ref_cell(sources, mut declarations, mut applications, core, payload)))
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
                        values.push(Pointee.Enumeration(intern_enum_application(declarations, mut applications,
                            EnumId(frame.origin.module_index, frame.origin.index), take environment.arguments, frame.span, frame.depth)))
                    } else {
                        values.push(Pointee.Product(intern_product_application(declarations, mut applications,
                            frame.origin, take environment.arguments, frame.span, frame.depth)))
                    }
                } else {
                    if frame.index < (frame.actuals.children.end - frame.actuals.children.begin) as usize {
                        let source = source_file(sources, frame.scope)
                        let parsed = read source.syntax
                        let actual = try generic_type_argument(parsed, child(parsed, frame.actuals, frame.index as u32))
                        if byte_slice_annotation(source.bytes.as_slice(), parsed, actual) {
                            if !parameters[frame.index].unsized {
                                throw CheckError(CheckPhase.Type, actual.span, "generic type argument must be sized")
                            }
                            work.push(TypeWork.Bind(frame, present(TypeIdentity.Slice(Pointee.Scalar(Scalar.U8)))))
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
                let argument = if let present(value) = resolved { value } else { TypeIdentity.Named(values.pop().or_panic()) }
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

fn callable_signature(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, item: SyntaxNode): CallableSignature? throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let count = item.children.end - item.children.begin
    if count < 2u32 || count > 3u32 { return none }
    let list = node(parsed, child(parsed, item, 0u32))
    if !list.kind.is(NodeKind.TypeParameters) { return none }
    let present(result) = callable_scalar(source, node(parsed, child(parsed, item, 1u32))) else { return none }
    let error = if count == 3u32 {
        let effect = node(parsed, child(parsed, item, 2u32))
        if !effect.kind.is(NodeKind.TypeEffect) { return none }
        let annotation = node(parsed, child(parsed, effect, 0u32))
        if !annotation.kind.is(NodeKind.TypeName) { return none }
        match try product_pointee(sources, declarations, mounts, libraries, owner, none, annotation) {
            Pointee.Scalar(scalar) => present(mettle_types.CopyPayload.Scalar(scalar)),
            Pointee.Product(id) => {
                let header = read declarations[id.module_index].products[id.index]
                if !header.copyable || header.c_layout || !header.regions.is_empty() { return none }
                present(mettle_types.CopyPayload.Product(id))
            },
            Pointee.Enumeration(id) => {
                if !declarations[id.module_index].enumerations[id.index].copyable { return none }
                present(mettle_types.CopyPayload.Enumeration(id))
            }
        }
    } else { none }
    var parameters = List<DataType>()
    for index in list.children.begin..list.children.end {
        let parameter = node(parsed, parsed.children[index as usize])
        if !parameter.kind.is(NodeKind.TypeParameter) { return none }
        let annotation = node(parsed, child(parsed, parameter, 0u32))
        let value = if let present(operation) = parameter.operation {
            if !annotation.kind.is(NodeKind.TypeName) { return none }
            let span = parsed.tokens[operation as usize].span
            let mode = read bytes[span.begin as usize..span.end as usize]
            if mode == b"read" {
                let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts, libraries, owner, annotation) else { return none }
                DataType.BorrowedText
            } else if mode == b"mut" {
                let Pointee.Product(id) = try product_pointee(sources, declarations, mounts, libraries, owner, none, annotation) else { return none }
                let header = read declarations[id.module_index].products[id.index]
                if !header.copyable || header.c_layout || !header.regions.is_empty() { return none }
                DataType.ProductPlace(id)
            } else { return none }
        } else if annotation.kind.is(NodeKind.TypePointer) {
            let FieldType.ThinPointer(access, Pointee.Scalar(Scalar.U8)) =
                try product_field_type(sources, declarations, mounts, libraries, owner, none, annotation) else { return none }
            DataType.Pointer(mettle_types.ThinPointer(access, Pointee.Scalar(Scalar.U8)))
        } else {
            let present(scalar) = callable_scalar(source, annotation) else { return none }
            DataType.Scalar(scalar)
        }
        parameters.push(value)
    }
    present(CallableSignature(take parameters, result, error))
}

fn append_callable_key(mut key: List<usize>, value: DataType): Unit {
    match value {
        DataType.Scalar(scalar) => { key.push(0usize); key.push(scalar as usize) },
        DataType.Pointer(pointer) => { key.push(1usize); key.push(pointer.access as usize) },
        DataType.BorrowedText => key.push(2usize),
        DataType.ProductPlace(id) => { key.push(3usize); key.push(id.module_index); key.push(id.index) },
        DataType.Product(id) => { key.push(4usize); key.push(id.module_index); key.push(id.index) },
        DataType.Enumeration(id) => { key.push(5usize); key.push(id.module_index); key.push(id.index) },
        _ => core.panic.panic("unsupported callable key")
    }
}

fn collect_callable_types(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>): Unit {
    var interned = Map<List<usize>, usize>()
    var callables = List<CallableSignature>()
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let package_index = sources[owner].package_index
        for item in source.syntax.nodes.as_slice() {
            if !item.kind.is(NodeKind.TypeCallable) { continue }
            let success(present(signature)) = take capture callable_signature(sources, declarations,
                mounts[package_index], libraries, owner, item) else { continue }
            var key = List<usize>()
            key.push(signature.result as usize)
            if let present(error) = signature.error { append_callable_key(mut key, error.value_type()) }
            else { key.push(6usize) }
            for parameter in signature.parameters.as_slice() { append_callable_key(mut key, parameter) }
            let id = if let present(id) = interned.get(key) { *id } else {
                let _ = interned.insert(take key, callables.len())
                callables.push(take signature)
                callables.len() - 1usize
            }
            let _ = declarations[owner].callable_types.insert(item.span.begin, id)
        }
    }
    declarations[0usize].callables = take callables
}

fn canonical_format_message(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, annotation: SyntaxNode, span: Span): ProductId throws CheckError {
    let invalid = CheckError(CheckPhase.Signature, span, "a 'format' parameter must have type core.fmt.Message")
    if !annotation.kind.is(NodeKind.TypeName) { throw invalid }
    let present(NominalType.Product(product)) = try annotation_nominal(sources, declarations,
        mounts, libraries, owner, annotation) else { throw invalid }
    let present(core) = libraries.get(b"core".to_vec()) else { throw invalid }
    let present(fmt) = declared_module(sources, *core, b"fmt".to_vec()) else { throw invalid }
    if fmt.index != product.module_index ||
        declarations[fmt.index].products[product.index].name.as_slice() != b"Message" { throw invalid }
    product
}

fn region_product_type(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, annotation: SyntaxNode, binder: NodeId?, source: usize?, exclusive: bool = false): DataType? throws CheckError {
    if !annotation.kind.is(NodeKind.TypeApply) { return none }
    let file = source_file(sources, owner)
    let parsed = read file.syntax
    let bytes = file.bytes.as_slice()
    let arguments = node(parsed, child(parsed, annotation, 1u32))
    if arguments.children.end - arguments.children.begin != 1u32 { return none }
    let actual = node(parsed, child(parsed, arguments, 0u32))
    if !actual.kind.is(NodeKind.TypeRegionArgument) || actual.children.end - actual.children.begin != 1u32 { return none }
    let base = node(parsed, child(parsed, annotation, 0u32))
    let present(NominalType.Product(product)) = try annotation_nominal(sources, declarations,
        mounts, libraries, owner, base) else { return none }
    let state = read layouts[product.module_index][product.index]
    if exclusive {
        if state.fields.len() != 1usize { return none }
        let FieldType.MutableRegionBytes = state.fields[0usize].field_type else { return none }
    } else if state.region_field.is_none() { return none }
    let origin = node(parsed, child(parsed, actual, 0u32))
    let backing = if read bytes[origin.span.begin as usize..origin.span.end as usize] == b"static" {
        SliceBacking.Static
    } else if let present(binder_id) = binder, let present(index) = source,
        (try name(bytes, parsed, origin)).as_slice() == (try name(bytes, parsed, node(parsed, binder_id))).as_slice() {
        SliceBacking.Parameter(index)
    } else {
        throw CheckError(CheckPhase.Region, origin.span, "unknown region or view source")
    }
    if exclusive {
        let SliceBacking.Parameter(_) = backing else { throw unsupported(origin.span) }
        return present(DataType.ExclusiveByteDescriptor(product, SliceBacking.Anonymous))
    }
    present(DataType.RegionProduct(product, backing))
}

fn thin_pointee(target: Pointee, read layouts: List<List<ProductState>>): bool {
    match target {
        Pointee.Scalar(_) => true,
        Pointee.Product(id) => {
            let state = read layouts[id.module_index][id.index]
            state.layout.is_present() && (state.value_eligible || state.read_eligible) && state.region_field.is_none()
        },
        Pointee.Enumeration(_) => false
    }
}

fn signature_type(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    module_index: usize, annotation: SyntaxNode, permits_aggregate: bool, result: bool,
    implicit_read: bool = false, allow_owned: bool = false): DataType throws CheckError {
    let source = source_file(sources, module_index)
    let bytes = source.bytes.as_slice()
    if (try atomic_name(sources, mounts, libraries, module_index, annotation, b"Ordering")) &&
        imported_module(declarations, module_index, b"core".to_vec()).is_none() {
        return DataType.AtomicOrdering
    }
    if permits_aggregate && annotation.kind.is(NodeKind.TypeCallable) {
        let present(id) = declarations[module_index].callable_types.get(annotation.span.begin) else {
            throw unsupported(annotation.span)
        }
        return DataType.Callable(*id)
    }
    if permits_aggregate && annotation.kind.is(NodeKind.TypeOptional) {
        let syntax = node(source.syntax, child(source.syntax, annotation, 0u32))
        if syntax.kind.is(NodeKind.TypeOptional) || syntax.kind.is(NodeKind.TypeOutcome) { throw unsupported(annotation.span) }
        let inner = try signature_type(sources, declarations, layouts, mounts, libraries, module_index, syntax, true, false, false, allow_owned)
        let present(payload) = inner.copy_payload() else { throw unsupported(syntax.span) }
        return DataType.Optional(payload)
    }
    if permits_aggregate && annotation.kind.is(NodeKind.TypeOutcome) {
        let parsed = read source.syntax
        let arguments = node(parsed, child(parsed, annotation, 1u32))
        if arguments.children.end - arguments.children.begin != 2u32 { throw unsupported(annotation.span) }
        let ok_syntax = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
        let err_syntax = try generic_type_argument(parsed, child(parsed, arguments, 1u32))
        if ok_syntax.kind.is(NodeKind.TypeOutcome) || err_syntax.kind.is(NodeKind.TypeOutcome) {
            throw unsupported(annotation.span)
        }
        let ok = try signature_type(sources, declarations, layouts, mounts, libraries, module_index, ok_syntax, true, false, false, allow_owned)
        let err = try signature_type(sources, declarations, layouts, mounts, libraries, module_index, err_syntax, true, false, false, allow_owned)
        let present(ok_payload) = ok.effect_payload() else { throw unsupported(ok_syntax.span) }
        let present(err_payload) = err.effect_payload() else { throw unsupported(err_syntax.span) }
        return DataType.Outcome(OutcomeType(ok_payload, err_payload))
    }
    if result && annotation.kind.is(NodeKind.TypeName) &&
        read bytes[annotation.span.begin as usize..annotation.span.end as usize] == b"Never" {
        return DataType.Scalar(Scalar.Never)
    }
    if permits_aggregate, let present(pointee) = try static_read_pointee(bytes, source.syntax, annotation) {
        if byte_slice_annotation(bytes, source.syntax, pointee) { return DataType.StaticBytes }
        if result && pointee.kind.is(NodeKind.TypeName),
            let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts, libraries, module_index, pointee) {
            return DataType.StaticText
        }
    }
    if annotation.kind.is(NodeKind.TypePointer) {
        let parsed = read source.syntax
        let access = try thin_pointer_access(bytes, parsed, annotation)
        let pointee = node(parsed, child(parsed, annotation, 0u32))
        if byte_slice_annotation(bytes, parsed, pointee) { return DataType.ByteSlicePointer(access) }
        let target = if pointee.kind.is(NodeKind.TypeName) &&
            read bytes[pointee.span.begin as usize..pointee.span.end as usize] == b"Never" {
            Pointee.Scalar(Scalar.Never)
        } else { try product_pointee(sources, declarations, mounts, libraries, module_index, none, pointee) }
        if !thin_pointee(target, layouts) { throw unsupported(pointee.span) }
        return DataType.Pointer(mettle_types.ThinPointer(access, target))
    }
    let target = try product_pointee(sources, declarations, mounts, libraries, module_index, none, annotation)
    match target {
        Pointee.Scalar(scalar) => DataType.Scalar(scalar),
        Pointee.Product(id) => {
            if has_byte_tail(layouts[id.module_index][id.index]) {
                if implicit_read { return DataType.ReadByteProduct(id) }
                throw CheckError(CheckPhase.Type, annotation.span, "unsized product requires a readonly view")
            }
            if !permits_aggregate || (!layouts[id.module_index][id.index].value_eligible &&
                !(allow_owned && owned_product_value(declarations, layouts, id))) { throw unsupported(annotation.span) }
            DataType.Product(id)
        },
        Pointee.Enumeration(id) => {
            let enumeration = read declarations[id.module_index].enumerations[id.index]
            if !permits_aggregate || enumeration.variants.is_empty() ||
                (!enumeration.copyable && !(allow_owned && enumeration.value_eligible)) {
                throw unsupported(annotation.span)
            }
            DataType.Enumeration(id)
        }
    }
}

pub fn receiver_borrow_payload(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode): NodeId? throws CheckError {
    if !annotation.kind.is(NodeKind.TypeSources) || annotation.children.end - annotation.children.begin != 2u32 { return none }
    let lifetime = node(parsed, child(parsed, annotation, 1u32)).span
    if read bytes[lifetime.begin as usize..lifetime.end as usize] != b"self" { return none }
    try single_read_payload(bytes, parsed, annotation)
}

fn single_read_payload(read bytes: [u8], read parsed: Parsed, annotation: SyntaxNode): NodeId? throws CheckError {
    if !annotation.kind.is(NodeKind.TypeSources) || annotation.children.end - annotation.children.begin != 2u32 { return none }
    let view = node(parsed, child(parsed, annotation, 0u32))
    if !view.kind.is(NodeKind.TypeBorrow) || view.children.end - view.children.begin != 1u32 { return none }
    let access = try operator_span(parsed, view)
    if read bytes[access.begin as usize..access.end as usize] != b"read" { return none }
    present(child(parsed, view, 0u32))
}

fn receiver_borrow_product(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, product: ProductId?, inner: SyntaxNode): ProductId throws CheckError {
    let Pointee.Product(id) = try product_pointee(sources, declarations, mounts, libraries, owner, product, inner) else {
        throw unsupported(inner.span)
    }
    let target = read layouts[id.module_index][id.index]
    if !target.value_eligible && !has_byte_tail(target) { throw unsupported(inner.span) }
    id
}

fn inherited_read_contract(read declarations: List<Declarations>, bound: interfaces.InterfaceId,
    read method: List<u8>, span: Span): interfaces.InterfaceId throws CheckError {
    if declarations[bound.module_index].interfaces.read_contract(bound.index, method).is_present() { return bound }
    var pending = List<interfaces.InterfaceId>()
    for parent in declarations[bound.module_index].interfaces.parents(bound.index) { pending.push(parent.contract) }
    var visited = Set<(usize, usize)>()
    var selected: interfaces.InterfaceId? = none
    while let present(parent) = pending.pop() {
        if !visited.insert((parent.module_index, parent.index)) { continue }
        let table = read declarations[parent.module_index].interfaces
        if table.read_contract(parent.index, method).is_present() {
            if selected.is_present() {
                throw CheckError(CheckPhase.Type, span, "method is ambiguous across superinterfaces")
            }
            selected = present(parent)
        } else {
            for ancestor in table.parents(parent.index) { pending.push(ancestor.contract) }
        }
    }
    let present(result) = selected else {
        throw CheckError(CheckPhase.Type, span, "method is not declared by the interface bound")
    }
    result
}

fn resolve_superinterfaces(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    var roots = List<interfaces.InterfaceId>()
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let module_mounts = read mounts[sources[owner].package_index]
        for index in 0usize..declarations[owner].interfaces.declaration_count() {
            let (parents, static_bound, sized) = {
                let annotations = declarations[owner].interfaces.parent_annotations(index)
                var parents = with_capacity<interfaces.Parent>(annotations.len())
                var static_bound = false
                var sized = false
                var distinct = Set<(usize, usize, List<usize>)>()
                for id in annotations {
                    let bound = node(parsed, id)
                    let spelling = read bytes[bound.span.begin as usize..bound.span.end as usize]
                    if (spelling == b"Static" || spelling == b"Sized") &&
                        (try annotation_nominal(sources, declarations, module_mounts, libraries, owner, bound)).is_none() {
                        let is_static = spelling == b"Static"
                        if (is_static && static_bound) || (!is_static && sized) {
                            throw CheckError(CheckPhase.Type, bound.span, "duplicate interface bound")
                        }
                        if is_static { static_bound = true } else { sized = true }
                        continue
                    }
                    let applied = bound.kind.is(NodeKind.TypeApply)
                    let head = if applied { node(parsed, child(parsed, bound, 0u32)) } else { bound }
                    if !head.kind.is(NodeKind.TypeName) { throw unsupported(head.span) }
                    let present(NominalType.Interface(parent)) = try annotation_nominal(sources, declarations,
                        module_mounts, libraries, owner, head) else {
                        throw CheckError(CheckPhase.Name, head.span, "unresolved interface")
                    }
                    let table = read declarations[owner].interfaces
                    let parent_table = read declarations[parent.module_index].interfaces
                    let self_slot = table.self_slot(index)
                    var arguments = List<usize>()
                    if applied {
                        let list = node(parsed, child(parsed, bound, 1u32))
                        for position in list.children.begin..list.children.end {
                            let value = try generic_type_argument(parsed, parsed.children[position as usize])
                            if !value.kind.is(NodeKind.TypeName) || value.children.end - value.children.begin != 1u32 {
                                throw unsupported(value.span)
                            }
                            let spelling = try name(bytes, parsed, node(parsed, child(parsed, value, 0u32)))
                            let slot = if spelling.as_slice() == b"Self" { self_slot }
                                else if let present(parameter) = table.parameter_slot(index, spelling) { parameter }
                                else { throw unsupported(value.span) }
                            arguments.push(slot)
                        }
                    }
                    try parent_table.complete_bound_arguments(parent.index, self_slot, mut arguments, bound.span)
                    for position in 0usize..arguments.len() {
                        if parent_table.accepts_unsized_argument(parent.index, position) { continue }
                        let slot = arguments[position]
                        if slot == self_slot { throw unsupported(bound.span) }
                        if table.accepts_unsized_argument(index, slot) {
                            throw CheckError(CheckPhase.Type, bound.span, "interface type argument must be sized")
                        }
                    }
                    if !distinct.insert((parent.module_index, parent.index, arguments.as_slice().to_vec())) {
                        throw CheckError(CheckPhase.Type, bound.span, "duplicate interface bound")
                    }
                    parents.push(interfaces.Parent(parent, take arguments, bound.span))
                }
                (take parents, static_bound, sized)
            }
            if !parents.is_empty() { roots.push(interfaces.InterfaceId(owner, index)) }
            declarations[owner].interfaces.set_parents(index, take parents, static_bound, sized)
        }
    }
    var active = Set<(usize, usize)>()
    var checked = Set<(usize, usize)>()
    var pending = List<(interfaces.InterfaceId, Span, bool)>()
    for root in roots.as_slice() {
        pending.push((root, Span(0, 0, 0), false))
        while let present((current, span, leaving)) = pending.pop() {
            let key = (current.module_index, current.index)
            if leaving {
                let _ = active.remove(key)
                let _ = checked.insert(take key)
                continue
            }
            if checked.contains(key) { continue }
            if !active.insert(take key) {
                throw CheckError(CheckPhase.Type, span, "cyclic superinterface bounds")
            }
            pending.push((current, span, true))
            let table = read declarations[current.module_index].interfaces
            let parents = table.parents(current.index)
            var next = parents.len()
            while next > 0usize {
                next -= 1usize
                let edge = read parents[next]
                pending.push((edge.contract, edge.span, false))
            }
        }
    }
}

fn resolve_interface_contracts(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    for owner in 0usize..sources.len() {
        let parsed = read source_file(sources, owner).syntax
        let module_mounts = read mounts[sources[owner].package_index]
        let products = {
            let annotations = declarations[owner].interfaces.nominal_result_annotations()
            var products = with_capacity<DataType>(annotations.len())
            for (id, borrowed) in annotations {
                let annotation = node(parsed, id)
                if borrowed {
                    let product = try receiver_borrow_product(sources, declarations, layouts, module_mounts,
                        libraries, owner, none, annotation)
                    products.push(read_product_type(product, layouts[product.module_index][product.index]))
                } else {
                    let result = try signature_type(sources, declarations, layouts, module_mounts, libraries, owner, annotation, true, true)
                    let DataType.Product(_) | DataType.Enumeration(_) = result else { throw unsupported(annotation.span) }
                    products.push(result)
                }
            }
            take products
        }
        declarations[owner].interfaces.set_nominal_results(take products)
    }
}

copy enum UnwindMarker { UnwindSafe, RefUnwindSafe }

extend UnwindMarker {
    fn bit(): u8 {
        match self {
            UnwindMarker.UnwindSafe => 1u8,
            UnwindMarker.RefUnwindSafe => 2u8
        }
    }
}

fn unwind_marker(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read libraries: Map<List<u8>, usize>, contract: interfaces.InterfaceId): UnwindMarker? {
    let present(core) = libraries.get(b"core".to_vec()) else { return none }
    let present(marker) = declared_module(sources, *core, b"marker".to_vec()) else { return none }
    if marker.index != contract.module_index { return none }
    let names = read declarations[marker.index].type_names
    if let present(found) = names.get(b"UnwindSafe".to_vec()),
        let NominalType.Interface(id) = *found, id.index == contract.index {
        return present(UnwindMarker.UnwindSafe)
    }
    if let present(found) = names.get(b"RefUnwindSafe".to_vec()),
        let NominalType.Interface(id) = *found, id.index == contract.index {
        return present(UnwindMarker.RefUnwindSafe)
    }
    none
}

fn require_interface_proof(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read libraries: Map<List<u8>, usize>, contract: interfaces.InterfaceId,
    target: interfaces.Target, read equalities: Map<usize, Pointee>, span: Span): Unit throws CheckError {
    let present(marker) = unwind_marker(sources, declarations, libraries, contract) else {
        try declarations[contract.module_index].interfaces.require_instance(contract.index, target, equalities, span)
        return
    }
    if !equalities.is_empty() { throw unsupported(span) }
    let interfaces.Target.Product(product) = target else { return }
    let bit = marker.bit()
    let core = *libraries.get(b"core".to_vec()).or_panic()
    var pending = alloc.vec.from_array([product])
    var seen = Set<(usize, usize)>()
    while let present(id) = pending.pop() {
        if !seen.insert((id.module_index, id.index)) { continue }
        let header = read declarations[id.module_index].products[id.index]
        let origin = if let present(application) = header.application.as_view() { application.origin } else { id }
        if (declarations[origin.module_index].products[origin.index].unwind_denials & bit) != 0u8 {
            let message = match marker {
                UnwindMarker.UnwindSafe => "unsatisfied interface bound 'core.marker.UnwindSafe'",
                UnwindMarker.RefUnwindSafe => "unsatisfied interface bound 'core.marker.RefUnwindSafe'"
            }
            throw CheckError(CheckPhase.Type, span, message)
        }
        let state = read layouts[id.module_index][id.index]
        if state.layout.is_none() || header.application.is_present() || !header.regions.is_empty() ||
            !header.members.kind.is(NodeKind.Members) || inside_module(sources, id.module_index, core) {
            throw unsupported(span)
        }
        for field in state.fields.as_slice() {
            match field.field_type {
                FieldType.Scalar(_) => {},
                FieldType.Product(child) => pending.push(child),
                _ => { throw unsupported(span) }
            }
        }
    }
}

fn interface_application(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, owner: usize,
    contract: SyntaxNode): (interfaces.InterfaceId, List<Pointee>) throws CheckError {
    let parsed = read source_file(sources, owner).syntax
    let head = if contract.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, contract, 0u32)) } else { contract }
    if !head.kind.is(NodeKind.TypeName) { throw unsupported(head.span) }
    let present(NominalType.Interface(bound)) = try annotation_nominal(sources, declarations,
        mounts, libraries, owner, head) else { throw CheckError(CheckPhase.Name, head.span, "unresolved interface") }
    var supplied = List<Pointee>()
    if contract.kind.is(NodeKind.TypeApply) {
        let arguments = node(parsed, child(parsed, contract, 1u32))
        for offset in arguments.children.begin..arguments.children.end {
            let argument = try generic_type_argument(parsed, parsed.children[offset as usize])
            supplied.push(try product_pointee(sources, declarations, mounts, libraries, owner, none, argument))
        }
    }
    (bound, take supplied)
}

fn register_nominal_implementations(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let package_index = sources[owner].package_index
        let module_mounts = read mounts[package_index]
        for index in 0usize..declarations[owner].nominal_implementations.len() {
            let extension = declarations[owner].nominal_implementations[index]
            let item = node(parsed, extension.id)
            let marked_unsafe = interfaces.unsafe_extension(bytes, parsed, extension)
            let offset = extension.offset + (marked_unsafe as u32)
            let annotation = node(parsed, child(parsed, item, offset))
            if item.kind.is(NodeKind.NegativeExtension) {
                if item.children.end - item.children.begin != offset + 2u32 { throw unsupported(item.span) }
                let contract = node(parsed, child(parsed, item, offset + 1u32))
                let bound = try nominal_bound(sources, declarations, module_mounts, libraries, owner, contract)
                let present(marker) = unwind_marker(sources, declarations, libraries, bound) else { throw unsupported(item.span) }
                if marked_unsafe {
                    throw CheckError(CheckPhase.Type, item.span, "negative unwind marker declarations are safe")
                }
                let Pointee.Product(product) = try product_pointee(sources, declarations, module_mounts, libraries,
                    owner, none, annotation) else {
                    throw CheckError(CheckPhase.Type, annotation.span, "negative unwind marker requires a local nominal product")
                }
                if sources[product.module_index].package_index != package_index {
                    throw CheckError(CheckPhase.Type, item.span, "unwind marker declaration must belong to the type's package")
                }
                let header = mut declarations[product.module_index].products[product.index]
                if header.application.is_present() || !header.parameters.is_empty() || !header.regions.is_empty() ||
                    header.members.kind.is(NodeKind.TypeTuple) { throw unsupported(annotation.span) }
                let bit = marker.bit()
                if (header.unwind_denials & bit) != 0u8 {
                    throw CheckError(CheckPhase.Type, item.span, "overlapping unwind marker declarations")
                }
                header.unwind_denials = header.unwind_denials | bit
                continue
            }
            if item.children.end - item.children.begin != offset + 3u32 { throw unsupported(item.span) }
            let (target, receiver_product, byte_tail, owned_here) = match try product_pointee(sources, declarations, module_mounts, libraries,
                owner, none, annotation) {
                Pointee.Scalar(scalar) => (interfaces.Target.Scalar(scalar), none, false, false),
                Pointee.Product(product) => {
                    if declarations[product.module_index].products[product.index].members.kind.is(NodeKind.TypeTuple) {
                        throw unsupported(annotation.span)
                    }
                    let state = read layouts[product.module_index][product.index]
                    let tail = has_byte_tail(state)
                    if !state.value_eligible && !tail &&
                        !owned_product_value(declarations, layouts, product) { throw unsupported(annotation.span) }
                    (interfaces.Target.Product(product), present(product), tail,
                        sources[product.module_index].package_index == package_index)
                },
                _ => { throw unsupported(annotation.span) }
            }
            let contract = node(parsed, child(parsed, item, offset + 1u32))
            let (bound, arguments) = try interface_application(sources, declarations, module_mounts, libraries, owner, contract)
            if unwind_marker(sources, declarations, libraries, bound).is_present() { throw unsupported(contract.span) }
            let contract_package = sources[bound.module_index].package_index
            if !owned_here && contract_package != package_index {
                var native_owner = false
                var native_contract = false
                for root in libraries {
                    let root_package = sources[root.value].package_index
                    native_owner = native_owner || root_package == package_index
                    native_contract = native_contract || root_package == contract_package
                }
                if !native_owner || !native_contract {
                    throw CheckError(CheckPhase.Type, item.span, "orphan interface implementation has no local owner")
                }
            }
            let implementation = try declarations[bound.module_index].interfaces.register(bytes, parsed, extension,
                target, bound.module_index, present((bound.index, take arguments)))
            let definition = implementation.definition
            if byte_tail && declarations[definition.module_index].interfaces.sized_bound(definition.index) {
                throw CheckError(CheckPhase.Type, annotation.span, "interface implementation requires a Sized type")
            }
            let count = declarations[definition.module_index].interfaces.associated_count(definition.index)
            for slot in 0usize..count {
                let present(id) = declarations[definition.module_index].interfaces.deferred_associated_type(implementation.index, slot) else {
                    continue
                }
                let annotation = node(parsed, id)
                let ty = if let interfaces.Target.Scalar(scalar) = target,
                    read bytes[annotation.span.begin as usize..annotation.span.end as usize] == b"Self" { Pointee.Scalar(scalar) }
                    else { try product_pointee(sources, declarations, module_mounts, libraries, owner, receiver_product, annotation) }
                if declarations[definition.module_index].interfaces.associated_is_family(definition.index, slot) {
                    if let Pointee.Product(id) = ty {
                        let header = read declarations[id.module_index].products[id.index]
                        let state = read layouts[id.module_index][id.index]
                        if !header.regions.is_empty() || state.region_field.is_present() ||
                            (!state.value_eligible && !owned_product_value(declarations, layouts, id)) {
                            throw unsupported(annotation.span)
                        }
                    } else if let Pointee.Enumeration(id) = ty {
                        let header = read declarations[id.module_index].enumerations[id.index]
                        if !header.regions.is_empty() || !header.copyable { throw unsupported(annotation.span) }
                    }
                }
                declarations[definition.module_index].interfaces.resolve_associated_type(implementation.index, slot, ty)
            }
            declarations[owner].implementations.push(take implementation)
        }
    }
}

fn check_associated_bounds(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    var pending = Map<(usize, usize), List<AssociatedRequirement>>()
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let module_mounts = read mounts[sources[owner].package_index]
        let table = read declarations[owner].interfaces
        for index in 0usize..table.declaration_count() {
            let annotations = table.associated_bounds(index)
            if annotations.is_empty() { continue }
            var requirements = List<AssociatedRequirement>()
            for (slot, id) in annotations {
                let bounds = node(parsed, id)
                for position in bounds.children.begin..bounds.children.end {
                    let bound = node(parsed, parsed.children[position as usize])
                    if !bound.kind.is(NodeKind.TypeApply) { throw unsupported(bound.span) }
                    let head = node(parsed, child(parsed, bound, 0u32))
                    let contract = try nominal_bound(sources, declarations, module_mounts, libraries, owner, head)
                    let required = read declarations[contract.module_index].interfaces
                    let arguments = node(parsed, child(parsed, bound, 1u32))
                    var equalities = Map<usize, AssociatedEquality>()
                    for at in arguments.children.begin..arguments.children.end {
                        let argument = node(parsed, parsed.children[at as usize])
                        let (member, value) = try required.associated_equality(contract.index, bytes, parsed, argument)
                        let equality = if let present(subject) = try table.associated_projection(index, bytes, parsed, value) {
                            AssociatedEquality.Associated(subject)
                        } else { AssociatedEquality.Concrete(try product_pointee(sources, declarations, module_mounts,
                            libraries, owner, none, value)) }
                        if equalities.insert(member, equality).is_present() {
                            throw CheckError(CheckPhase.Type, argument.span, "duplicate associated type equality")
                        }
                    }
                    requirements.push(AssociatedRequirement(slot, contract, take equalities))
                }
            }
            let _ = pending.insert((owner, index), take requirements)
        }
    }
    if pending.is_empty() { return }
    for declaration in declarations.as_slice() {
        for implementation in declaration.implementations.as_slice() {
            let definition = implementation.definition
            let present(requirements) = pending.get((definition.module_index, definition.index)) else { continue }
            let table = read declarations[definition.module_index].interfaces
            for requirement in requirements.as_slice() {
                let bound = requirement.contract
                let target = match table.associated_type(implementation.index, requirement.slot) {
                    Pointee.Product(product) => interfaces.Target.Product(product),
                    Pointee.Scalar(scalar) => interfaces.Target.Scalar(scalar),
                    _ => { throw unsupported(implementation.span) }
                }
                var equalities = Map<usize, Pointee>()
                for equality in requirement.equalities {
                    let ty = match equality.value {
                        AssociatedEquality.Associated(slot) => table.associated_type(implementation.index, slot),
                        AssociatedEquality.Concrete(ty) => ty
                    }
                    let _ = equalities.insert(equality.key, ty)
                }
                try require_interface_proof(sources, declarations, layouts, libraries, bound, target, equalities, implementation.span)
            }
        }
    }
}

fn typed_interface_type(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    owner: usize, target: ProductId?, syntax: SyntaxNode, read access: [u8], result: bool): DataType throws CheckError {
    let source = source_file(sources, owner)
    if !result, let present(view) = byte_slice_parameter(source.bytes.as_slice(), source.syntax, syntax, access) {
        return view
    }
    if syntax.kind.is(NodeKind.TypeName) && syntax.children.end - syntax.children.begin == 1u32 &&
        read source.bytes[syntax.span.begin as usize..syntax.span.end as usize] == b"Self" {
        let present(product) = target else { throw unsupported(syntax.span) }
        if !layouts[product.module_index][product.index].value_eligible { throw unsupported(syntax.span) }
        if read access == b"read" { return DataType.ReadProductPlace(product) }
        if read access == b"mut" { return DataType.ProductPlace(product) }
        throw unsupported(syntax.span)
    }
    let ty = try signature_type(sources, declarations, layouts, mounts[sources[owner].package_index], libraries,
        owner, syntax, true, result)
    if let DataType.Product(id) = ty, layouts[id.module_index][id.index].region_field.is_present() {
        throw unsupported(syntax.span)
    }
    if read access == b"read", let present(place) = ty.as_read_place() {
        if let DataType.ReadEnumPlace(_) = place { throw unsupported(syntax.span) }
        return place
    }
    if read access == b"mut", let present(place) = ty.as_place() { return place }
    if !access.is_empty() { throw unsupported(syntax.span) }
    ty
}

fn consuming_self_constraint(read source: SourceFile, read shape: interfaces.MethodShape): Unit throws CheckError {
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let annotation = node(parsed, shape.result)
    if shape.unsafe_call || shape.region_binder.is_present() || shape.receiver_annotation.is_present() ||
        shape.error.is_present() {
        throw unsupported(annotation.span)
    }
    let present(constraints_id) = shape.constraints else { throw unsupported(annotation.span) }
    let constraints = node(parsed, constraints_id)
    if constraints.children.end - constraints.children.begin != 1u32 { throw unsupported(constraints.span) }
    let constraint = node(parsed, child(parsed, constraints, 0u32))
    if constraint.children.end - constraint.children.begin != 2u32 { throw unsupported(constraint.span) }
    let subject = node(parsed, child(parsed, constraint, 0u32))
    let bounds = node(parsed, child(parsed, constraint, 1u32))
    if bounds.children.end - bounds.children.begin != 1u32 ||
        read bytes[subject.span.begin as usize..subject.span.end as usize] != b"Self" { throw unsupported(constraint.span) }
    let sized = node(parsed, child(parsed, bounds, 0u32))
    if read bytes[sized.span.begin as usize..sized.span.end as usize] != b"Sized" { throw unsupported(sized.span) }
}

fn consuming_result_origin(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    owner: usize, read shape: interfaces.MethodShape): ProductId throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let annotation = node(parsed, shape.result)
    try consuming_self_constraint(source, shape)
    if !shape.parameters.is_empty() || !annotation.kind.is(NodeKind.TypeApply) { throw unsupported(annotation.span) }
    let base = node(parsed, child(parsed, annotation, 0u32))
    let arguments = node(parsed, child(parsed, annotation, 1u32))
    if arguments.children.end - arguments.children.begin != 1u32 { throw unsupported(annotation.span) }
    let argument = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
    if read bytes[argument.span.begin as usize..argument.span.end as usize] != b"Self" { throw unsupported(argument.span) }
    let present(NominalType.Product(origin)) = try annotation_nominal(sources, declarations,
        mounts[sources[owner].package_index], libraries, owner, base) else { throw unsupported(base.span) }
    let wrapper = read declarations[origin.module_index].products[origin.index]
    if wrapper.parameters.len() != 1usize || wrapper.parameters[0usize].bound.is_present() ||
        wrapper.copyable || wrapper.destructor.is_present() { throw unsupported(annotation.span) }
    origin
}

fn check_consuming_default(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    owner: usize, read shape: interfaces.MethodShape): Unit throws CheckError {
    let origin = try consuming_result_origin(sources, declarations, mounts, libraries, owner, shape)
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let result = node(parsed, shape.result)
    let present(body) = shape.body else { throw unsupported(result.span) }
    let block = node(parsed, body)
    if block.children.end - block.children.begin != 1u32 { throw unsupported(block.span) }
    let call = node(parsed, child(parsed, block, 0u32))
    if !call.kind.is(NodeKind.Call) || call.semicolon { throw unsupported(call.span) }
    let callee = node(parsed, child(parsed, call, 0u32))
    let base = node(parsed, child(parsed, result, 0u32))
    if !callee.kind.is(NodeKind.Name) || base.children.end - base.children.begin != 1u32 ||
        read bytes[callee.span.begin as usize..callee.span.end as usize] != read bytes[base.span.begin as usize..base.span.end as usize] {
        throw unsupported(callee.span)
    }
    let arguments = node(parsed, child(parsed, call, 1u32))
    if arguments.children.end - arguments.children.begin != 1u32 { throw unsupported(arguments.span) }
    let operand = node(parsed, child(parsed, arguments, 0u32))
    if !operand.kind.is(NodeKind.Name) ||
        read bytes[operand.span.begin as usize..operand.span.end as usize] != b"self" { throw unsupported(operand.span) }
    let wrapper = read declarations[origin.module_index].products[origin.index]
    let members = wrapper.members
    if members.children.end - members.children.begin != 1u32 { throw unsupported(result.span) }
    let definition = source_file(sources, origin.module_index)
    let field = node(definition.syntax, child(definition.syntax, members, 0u32))
    let (_, annotation, exported) = try product_member(definition.bytes.as_slice(), definition.syntax, field)
    let spelling = read definition.bytes.as_slice()[annotation.span.begin as usize..annotation.span.end as usize]
    if !annotation.kind.is(NodeKind.TypeName) || spelling != wrapper.parameters[0usize].name.as_slice() ||
        (!exported && !inside_module(sources, owner, origin.module_index)) { throw unsupported(result.span) }
}

fn binary_default_result(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    definition: interfaces.InterfaceId, bound: interfaces.InterfaceId, result: SyntaxNode,
    read variable: [u8], read binding: [u8], expression: SyntaxNode): ProductId throws CheckError {
    let owner = definition.module_index
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let base = node(parsed, child(parsed, result, 0u32))
    let arguments = node(parsed, child(parsed, result, 1u32))
    if base.children.end - base.children.begin != 1u32 ||
        arguments.children.end - arguments.children.begin != 2u32 { throw unsupported(result.span) }
    let first = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
    let second = try generic_type_argument(parsed, child(parsed, arguments, 1u32))
    if read bytes[first.span.begin as usize..first.span.end as usize] != b"Self" ||
        read bytes[second.span.begin as usize..second.span.end as usize] != variable { throw unsupported(result.span) }
    let present(NominalType.Product(origin)) = try annotation_nominal(sources, declarations,
        mounts[sources[owner].package_index], libraries, owner, base) else { throw unsupported(base.span) }
    let template = read declarations[origin.module_index].products[origin.index]
    let members = template.members
    if template.copyable || template.c_layout || template.destructor.is_present() ||
        !template.regions.is_empty() || template.parameters.len() != 2usize { throw unsupported(result.span) }
    let target = source_file(sources, origin.module_index)
    let target_bytes = target.bytes.as_slice()
    for index in 0usize..2usize {
        let expected = if index == 0usize { definition } else { bound }
        let parameter = read template.parameters[index]
        if let present(bounds) = parameter.bound {
            for position in bounds.children.begin..bounds.children.end {
                let syntax = node(target.syntax, target.syntax.children[position as usize])
                let contract = try nominal_bound(sources, declarations, mounts[sources[origin.module_index].package_index],
                    libraries, origin.module_index, syntax)
                if contract.module_index != expected.module_index || contract.index != expected.index {
                    throw CheckError(CheckPhase.Type, syntax.span, "return product requires an interface not provided by the method")
                }
            }
        }
    }
    if !expression.kind.is(NodeKind.Call) { throw unsupported(expression.span) }
    let callee = node(parsed, child(parsed, expression, 0u32))
    if !callee.kind.is(NodeKind.Name) ||
        read bytes[callee.span.begin as usize..callee.span.end as usize] != read bytes[base.span.begin as usize..base.span.end as usize] {
        throw unsupported(callee.span)
    }
    let operands = node(parsed, child(parsed, expression, 1u32))
    let count = members.children.end - members.children.begin
    if operands.children.end - operands.children.begin != count {
        throw CheckError(CheckPhase.Type, operands.span, "constructor argument count does not match its fields")
    }
    var moved = [false, false]
    for index in 0u32..count {
        let field = node(target.syntax, child(target.syntax, members, index))
        let (_, annotation, exported) = try product_member(target_bytes, target.syntax, field)
        if !exported && !inside_module(sources, owner, origin.module_index) {
            throw CheckError(CheckPhase.Name, callee.span, "constructor has a private product field")
        }
        if !annotation.kind.is(NodeKind.TypeName) || annotation.children.end - annotation.children.begin != 1u32 {
            throw unsupported(annotation.span)
        }
        let spelling = read target_bytes[annotation.span.begin as usize..annotation.span.end as usize]
        let argument = node(parsed, child(parsed, operands, index))
        let parameter = if spelling == template.parameters[0usize].name.as_slice() { present(0usize) }
            else if spelling == template.parameters[1usize].name.as_slice() { present(1usize) } else { none }
        if let present(slot) = parameter {
            let operand = read bytes[argument.span.begin as usize..argument.span.end as usize]
            let matches = if slot == 0usize { operand == b"self" } else { operand == binding }
            if !argument.kind.is(NodeKind.Name) || !matches {
                throw CheckError(CheckPhase.Type, argument.span, "constructor operand does not match the ordered type parameter")
            }
            if moved[slot] { throw CheckError(CheckPhase.Ownership, argument.span, "generic binding has already been moved") }
            moved[slot] = true
        } else {
            let present(scalar) = primitive_scalar(spelling) else { throw unsupported(annotation.span) }
            if !(argument.kind.is(NodeKind.Integer) || argument.kind.is(NodeKind.Boolean)) { throw unsupported(argument.span) }
            try default_scalar_literal(source, argument, scalar)
        }
    }
    origin
}

fn consuming_generic_default(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    definition: interfaces.InterfaceId, read shape: interfaces.MethodShape): (interfaces.InterfaceId, NodeId, ProductId?) throws CheckError {
    let owner = definition.module_index
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    try consuming_self_constraint(source, shape)
    let result = node(parsed, shape.result)
    let present(binder) = shape.type_binder else { throw unsupported(result.span) }
    let parameter = node(parsed, binder)
    if parameter.children.end - parameter.children.begin != 2u32 || shape.parameters.len() != 1usize {
        throw unsupported(parameter.span)
    }
    let variable = node(parsed, child(parsed, parameter, 0u32)).span
    let bounds = node(parsed, child(parsed, parameter, 1u32))
    if !bounds.kind.is(NodeKind.Bounds) || bounds.children.end - bounds.children.begin != 1u32 {
        throw unsupported(bounds.span)
    }
    let contract = try nominal_bound(sources, declarations, mounts[sources[owner].package_index], libraries,
        owner, node(parsed, child(parsed, bounds, 0u32)))
    if declarations[contract.module_index].interfaces.is_unsafe(contract.index) { throw unsupported(bounds.span) }
    let argument = node(parsed, shape.parameters[0usize])
    let present(token) = argument.operation else { throw unsupported(argument.span) }
    let mode = parsed.tokens[token as usize].span
    if argument.children.end - argument.children.begin != 2u32 ||
        read bytes[mode.begin as usize..mode.end as usize] != b"take" { throw unsupported(argument.span) }
    let annotation = node(parsed, child(parsed, argument, 1u32))
    let variable_name = read bytes[variable.begin as usize..variable.end as usize]
    if !annotation.kind.is(NodeKind.TypeName) ||
        variable_name != read bytes[annotation.span.begin as usize..annotation.span.end as usize] { throw unsupported(annotation.span) }
    let present(body) = shape.body else { throw unsupported(result.span) }
    let block = node(parsed, body)
    if block.children.end - block.children.begin != 1u32 { throw unsupported(block.span) }
    let statement = node(parsed, child(parsed, block, 0u32))
    if statement.semicolon { throw unsupported(statement.span) }
    let binding = node(parsed, child(parsed, argument, 0u32)).span
    if result.kind.is(NodeKind.TypeApply) {
        let origin = try binary_default_result(sources, declarations, mounts, libraries, definition, contract, result,
            variable_name, read bytes[binding.begin as usize..binding.end as usize], statement)
        return (contract, body, present(origin))
    }
    if !result.kind.is(NodeKind.TypeName) ||
        variable_name != read bytes[result.span.begin as usize..result.span.end as usize] ||
        !statement.kind.is(NodeKind.Unary) { throw unsupported(statement.span) }
    let access = try operator_span(parsed, statement)
    let operand = node(parsed, child(parsed, statement, 0u32))
    if !operand.kind.is(NodeKind.Name) || read bytes[access.begin as usize..access.end as usize] != b"take" ||
        read bytes[operand.span.begin as usize..operand.span.end as usize] != read bytes[binding.begin as usize..binding.end as usize] {
        throw unsupported(statement.span)
    }
    (contract, body, none)
}

fn specialize_consuming_method<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    declaration: NodeId, definition: interfaces.InterfaceId, instance_index: usize,
    self_type: ProductId, base: NodeId, temporary: bool, arguments: SyntaxNode,
    reachable: bool, mark: usize): ValueType? throws CheckError {
    let source = context.source
    let parsed = read source.syntax
    let owner = context.owner.module_index
    let member = node(parsed, declaration)
    let shape = try interfaces.method_shape(source.bytes.as_slice(), parsed, member)
    let (contract, method_body, template) = try consuming_generic_default(context.sources, context.declarations,
        context.package_mounts, context.libraries, definition, shape)
    if arguments.children.end - arguments.children.begin != 1u32 {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    let receiver_span = node(parsed, base).span
    if !owned_product_value(context.declarations, context.layouts, self_type) {
        throw unsupported(receiver_span)
    }
    if !temporary && (try take_owned_place(context, mut body, base, base, reachable, true)).is_none() {
        throw CheckError(CheckPhase.Ownership, receiver_span, "cannot move from a borrowed place")
    }
    let argument = child(parsed, arguments, 0u32)
    let span = node(parsed, argument).span
    let actual = try expression(context, mut body, argument, reachable)
    if actual.is_none() {
        body.exclusive_loans.release_to(mark)
        return none
    }
    let present(ValueType.Product(other_type)) = actual else { throw unsupported(span) }
    if !owned_product_value(context.declarations, context.layouts, other_type) { throw unsupported(span) }
    let _ = try context.declarations[contract.module_index].interfaces.read_instance(contract.index, other_type, span)
    let result = if let present(origin) = template {
        let key = binary_product_key(origin, Pointee.Product(self_type), Pointee.Product(other_type))
        let present(product) = context.declarations[origin.module_index].binary_product_instances.get(key) else {
            body.product_demand = present(ProductDemand.Binary(BinaryProductDemand(origin, self_type, other_type, span)))
            throw unsupported(span)
        }
        if !owned_product_value(context.declarations, context.layouts, *product) { throw unsupported(span) }
        *product
    } else { other_type }
    if reachable { try body.exclusive_loans.check_activation(mark, member.span) }
    body.exclusive_loans.release_to(mark)
    body.specializations.push(Specialization(id, FunctionDeclaration(owner, declaration.index as usize),
        SpecializationArguments.ConsumingMethod(method_body, self_type, other_type, result, definition, instance_index,
            take shape.locals), if temporary { SpecializedEffect.ConsumingReceiver } else { SpecializedEffect.Plain }))
    present(ValueType.Product(result))
}

fn consuming_associated_slot(read source: SourceFile, read table: interfaces.Table, contract: usize,
    read shape: interfaces.MethodShape): usize? throws CheckError {
    let result = node(source.syntax, shape.result)
    let present(slot) = try table.associated_projection(contract, source.bytes.as_slice(), source.syntax, result) else { return none }
    let present(id) = shape.receiver_annotation else { throw unsupported(result.span) }
    let annotation = node(source.syntax, id)
    if !annotation.kind.is(NodeKind.TypeName) ||
        read source.bytes[annotation.span.begin as usize..annotation.span.end as usize] != b"Self" {
        throw unsupported(annotation.span)
    }
    if !table.sized_bound(contract) || shape.unsafe_call || shape.region_binder.is_present() ||
        !shape.parameters.is_empty() || shape.error.is_present() || shape.constraints.is_present() || shape.body.is_present() {
        throw unsupported(result.span)
    }
    present(slot)
}

fn typed_interface_signature(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    owner: usize, target: interfaces.Target?, read shape: interfaces.MethodShape
): (List<DataType>, DataType, DataType?, usize?) throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let product = if let present(interfaces.Target.Product(id)) = target { present(id) } else { none }
    let annotation = node(parsed, shape.result)
    if shape.receiver_mode as u32 == interfaces.Receiver.Take as u32 {
        let origin = try consuming_result_origin(sources, declarations, mounts, libraries, owner, shape)
        let present(id) = product else { throw unsupported(annotation.span) }
        let key = (origin.index, Pointee.Product(id).identity_key())
        let present(result) = declarations[origin.module_index].unary_product_instances.get(key) else {
            throw unsupported(annotation.span)
        }
        if declarations[id.module_index].products[id.index].application.is_present() ||
            !owned_product_value(declarations, layouts, id) || !owned_product_value(declarations, layouts, *result) {
            throw unsupported(annotation.span)
        }
        return (alloc.vec.from_array([DataType.Product(id)]), DataType.Product(*result), none, none)
    }
    if let present(id) = shape.constraints { throw unsupported(node(parsed, id).span) }
    if let present(id) = shape.receiver_annotation, let present(binder) = shape.region_binder {
        let receiver_type = node(parsed, id)
        if receiver_type.kind.is(NodeKind.TypeSources) {
            let region_name = try name(bytes, parsed, node(parsed, binder))
            let present((pointee, origin)) = try sourced_borrow(bytes, parsed, annotation, b"mut") else {
                throw unsupported(annotation.span)
            }
            if shape.receiver_mode as u32 != interfaces.Receiver.Mut as u32 || shape.unsafe_call ||
                shape.error.is_present() || !shape.parameters.is_empty() ||
                receiver_type.children.end - receiver_type.children.begin != 2u32 {
                throw unsupported(receiver_type.span)
            }
            let inner = node(parsed, child(parsed, receiver_type, 0u32))
            let receiver_origin = node(parsed, child(parsed, receiver_type, 1u32))
            for syntax in [inner, pointee] {
                if !syntax.kind.is(NodeKind.TypeName) || read bytes[syntax.span.begin as usize..syntax.span.end as usize] != b"Self" {
                    throw unsupported(syntax.span)
                }
            }
            for source in [receiver_origin, origin] {
                if (try name(bytes, parsed, source)) != region_name {
                    throw CheckError(CheckPhase.Region, source.span, "mutable result and receiver must name the declared region")
                }
            }
            if target.is_none() { return (List<DataType>(), DataType.Scalar(Scalar.Unit), none, present(0usize)) }
            let present(concrete) = product else { throw unsupported(receiver_type.span) }
            if !layouts[concrete.module_index][concrete.index].value_eligible ||
                !declarations[concrete.module_index].products[concrete.index].copyable {
                throw unsupported(receiver_type.span)
            }
            let place = DataType.ProductPlace(concrete)
            return (alloc.vec.from_array([place]), place, none, present(0usize))
        }
    }
    if let present(id) = shape.receiver_annotation {
        let annotation = node(parsed, id)
        if !annotation.kind.is(NodeKind.TypeName) ||
            read bytes[annotation.span.begin as usize..annotation.span.end as usize] != b"Self" {
            throw unsupported(annotation.span)
        }
    }
    var parameters = List<DataType>()
    match shape.receiver_mode {
        interfaces.Receiver.Read | interfaces.Receiver.Mut => {
            if target.is_present() {
                let present(id) = product else { throw unsupported(node(parsed, shape.result).span) }
                if !layouts[id.module_index][id.index].value_eligible &&
                    (shape.receiver_mode as u32 != interfaces.Receiver.Read as u32 ||
                        !owned_product_value(declarations, layouts, id)) {
                    throw unsupported(annotation.span)
                }
                parameters.push(if shape.receiver_mode as u32 == interfaces.Receiver.Mut as u32 {
                    DataType.ProductPlace(id)
                } else { DataType.ReadProductPlace(id) })
            }
        },
        interfaces.Receiver.Static => {}
        interfaces.Receiver.Take => { throw unsupported(annotation.span) }
    }
    if shape.region_binder.is_present() && shape.unsafe_call { throw unsupported(annotation.span) }
    var region_source = false
    var slot = (shape.receiver_mode as u32 != interfaces.Receiver.Static as u32) as usize
    for id in shape.parameters.as_slice() {
        let parameter = node(parsed, id)
        if parameter.children.end - parameter.children.begin != 2u32 { throw unsupported(parameter.span) }
        let access = if let present(operation) = parameter.operation {
            let span = parsed.tokens[operation as usize].span
            read bytes[span.begin as usize..span.end as usize]
        } else { b"" }
        let input = node(parsed, child(parsed, parameter, 1u32))
        let exclusive = read access == b"mut"
        if shape.region_binder.is_present(), (exclusive || read access == b"read"),
            let present(descriptor) = try region_product_type(sources, declarations, layouts,
                mounts[sources[owner].package_index], libraries, owner, input, shape.region_binder, present(slot), exclusive) {
            if region_source { throw unsupported(input.span) }
            if !exclusive {
                let DataType.RegionProduct(id, SliceBacking.Parameter(_)) = descriptor else { throw unsupported(input.span) }
                let state = read layouts[id.module_index][id.index]
                if state.fields.len() != 1usize || state.region_field != present(0usize) ||
                    !declarations[id.module_index].products[id.index].copyable { throw unsupported(input.span) }
                let FieldType.RegionSlice(Pointee.Scalar(Scalar.U8), 0usize) = state.fields[0usize].field_type else {
                    throw unsupported(input.span)
                }
            }
            region_source = true
            parameters.push(descriptor)
        } else {
            parameters.push(try typed_interface_type(sources, declarations, layouts, mounts, libraries, owner, product,
                input, access, false))
        }
        slot += 1usize
    }
    if shape.region_binder.is_present() && !region_source { throw unsupported(annotation.span) }
    let result = try typed_interface_type(sources, declarations, layouts, mounts, libraries, owner, product, annotation, b"", true)
    let error = if let present(id) = shape.error {
        let effect = node(parsed, id)
        let ty = try typed_interface_type(sources, declarations, layouts, mounts, libraries, owner, product, effect, b"", true)
        if ty.copy_payload().is_none() { throw unsupported(effect.span) }
        if result.copy_payload().is_none() && !result.is_scalar(Scalar.Never) {
            if let DataType.Pointer(_) = result {} else { throw unsupported(annotation.span) }
        }
        present(ty)
    } else { none }
    (take parameters, result, error, none)
}

fn family_method_error(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    owner: usize, read shape: interfaces.MethodShape): DataType? throws CheckError {
    let source = source_file(sources, owner)
    let bytes = source.bytes.as_slice()
    let parsed = read source.syntax
    let annotation = node(parsed, shape.result)
    if shape.unsafe_call || shape.receiver_mode as u32 != interfaces.Receiver.Read as u32 ||
        !shape.parameters.is_empty() || shape.constraints.is_present() {
        throw unsupported(annotation.span)
    }
    let present(binder) = shape.region_binder else { throw unsupported(annotation.span) }
    let present(receiver_annotation) = shape.receiver_annotation else { throw unsupported(annotation.span) }
    let subject = node(parsed, receiver_annotation)
    if !subject.kind.is(NodeKind.TypeSources) || subject.children.end - subject.children.begin != 2u32 {
        throw unsupported(subject.span)
    }
    let inner = node(parsed, child(parsed, subject, 0u32))
    let origin = node(parsed, child(parsed, subject, 1u32))
    if read bytes[inner.span.begin as usize..inner.span.end as usize] != b"Self" ||
        (try name(bytes, parsed, origin)) != (try name(bytes, parsed, node(parsed, binder))) {
        throw CheckError(CheckPhase.Region, subject.span, "readonly receiver must name the declared region")
    }
    if let present(error) = shape.error {
        let effect = node(parsed, error)
        let ty = try signature_type(sources, declarations, layouts, mounts[sources[owner].package_index], libraries,
            owner, effect, true, true, false, true)
        if !ty.is_effect_payload() { throw unsupported(effect.span) }
        return present(ty)
    }
    none
}

fn default_scalar_argument(read source: SourceFile, read shape: interfaces.MethodShape,
    read parameters: List<DataType>, item: SyntaxNode, expected: Scalar): Unit throws CheckError {
    if item.kind.is(NodeKind.Name) {
        try default_parameter(source, shape, parameters, item, DataType.Scalar(expected))
        return
    }
    try default_scalar_literal(source, item, expected)
}

fn default_scalar_literal(read source: SourceFile, item: SyntaxNode, expected: Scalar): Unit throws CheckError {
    if item.kind.is(NodeKind.Boolean) && expected.is(Scalar.Bool) { return }
    if item.kind.is(NodeKind.Integer) && expected.integer_width() != 0u32 {
        let bytes = source.bytes.as_slice()
        let (suffix, magnitude) = try integer(read bytes[item.span.begin as usize..item.span.end as usize], item.span)
        if let present(actual) = suffix, !actual.is(expected) {
            throw CheckError(CheckPhase.Type, item.span, "argument does not match the parameter type")
        }
        let width = expected.integer_width() - (expected.is_signed() as u32)
        if width < 128u32 && magnitude >= (1u128 << width) {
            throw CheckError(CheckPhase.Type, item.span, "integer literal is outside its type's range")
        }
        return
    }
    throw unsupported(item.span)
}

fn default_parameter(read source: SourceFile, read shape: interfaces.MethodShape,
    read parameters: List<DataType>, item: SyntaxNode, expected: DataType): Unit throws CheckError {
    let present(parameter) = shape.locals.get(try name(source.bytes.as_slice(), source.syntax, item)) else {
        throw CheckError(CheckPhase.Name, item.span, "unresolved default method argument")
    }
    if *parameter == 0usize { throw unsupported(item.span) }
    if !parameters[*parameter - 1usize].is(expected) {
        throw CheckError(CheckPhase.Type, item.span, "argument does not match the parameter type")
    }
}

fn check_forward_argument(read source: SourceFile, read scope: Declarations, read declarations: List<Declarations>,
    read shape: interfaces.MethodShape, read parameters: List<DataType>, item: SyntaxNode, expected: DataType): Unit throws CheckError {
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    if item.kind.is(NodeKind.Name) {
        if let DataType.Scalar(_) | DataType.Enumeration(_) = expected {
            try default_parameter(source, shape, parameters, item, expected)
            return
        }
        throw unsupported(item.span)
    }
    if let DataType.Scalar(scalar) = expected {
        try default_scalar_argument(source, shape, parameters, item, scalar)
        return
    }
    let DataType.Enumeration(expected_enum) = expected else { throw unsupported(item.span) }
    if !item.kind.is(NodeKind.Call) { throw unsupported(item.span) }
    let callee = node(parsed, child(parsed, item, 0u32))
    if !callee.kind.is(NodeKind.Field) { throw unsupported(callee.span) }
    let identifier = node(parsed, child(parsed, callee, 0u32))
    if !identifier.kind.is(NodeKind.Name) { throw unsupported(identifier.span) }
    let spelling = try name(bytes, parsed, identifier)
    if shape.locals.contains_key(spelling) || scope.names.contains_key(spelling) || scope.constant_names.contains_key(spelling) {
        throw unsupported(identifier.span)
    }
    let nominal = if let present(target) = scope.type_names.get(spelling) { present(*target) }
        else if let present(binding) = scope.imports.get(spelling), binding.function.is_none() && binding.constant.is_none() {
            binding.nominal
        } else { none }
    let present(NominalType.Enumeration(actual_enum)) = nominal else { throw unsupported(identifier.span) }
    if !actual_enum.is(expected_enum) {
        throw CheckError(CheckPhase.Type, item.span, "argument does not match the parameter type")
    }
    let enumeration = read declarations[actual_enum.module_index].enumerations[actual_enum.index]
    if !enumeration.copyable || !enumeration.regions.is_empty() || !enumeration.has_payloads {
        throw unsupported(callee.span)
    }
    let member = node(parsed, child(parsed, callee, 1u32))
    let present(ordinal) = enumeration.variant_indices.get(try name(bytes, parsed, member)) else {
        throw CheckError(CheckPhase.Name, member.span, "unknown enum variant")
    }
    let fields = read enumeration.variants[*ordinal].types
    let arguments = node(parsed, child(parsed, item, 1u32))
    if fields.len() != (arguments.children.end - arguments.children.begin) as usize {
        throw CheckError(CheckPhase.Type, item.span, "enum constructor has the wrong number of payload arguments")
    }
    for index in 0usize..fields.len() {
        let argument = node(parsed, child(parsed, arguments, index as u32))
        let DataType.Scalar(scalar) = fields[index] else { throw unsupported(argument.span) }
        try default_scalar_argument(source, shape, parameters, argument, scalar)
    }
}

fn check_forwarding_default(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    owner: usize, read contracts: Map<List<u8>, NodeId>, read shape: interfaces.MethodShape,
    read parameters: List<DataType>, result: DataType, error: DataType?): Unit throws CheckError {
    let present(body) = shape.body else { return }
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let block = node(parsed, body)
    if shape.region_binder.is_present() { throw unsupported(block.span) }
    let count = block.children.end - block.children.begin
    if count == 0u32 && result.is_scalar(Scalar.Unit) { return }
    if count != 1u32 { throw unsupported(block.span) }
    let statement = node(parsed, child(parsed, block, 0u32))
    if statement.kind.is(NodeKind.Boolean) && !statement.semicolon && result.is_scalar(Scalar.Bool) { return }
    let discard = statement.kind.is(NodeKind.Binding)
    let expression = if discard {
        let operation = try operator_span(parsed, statement)
        if statement.children.end - statement.children.begin != 2u32 ||
            !node(parsed, child(parsed, statement, 0u32)).kind.is(NodeKind.PatternWildcard) ||
            read bytes[operation.begin as usize..operation.end as usize] != b"let" {
            throw unsupported(statement.span)
        }
        node(parsed, child(parsed, statement, 1u32))
    } else {
        if statement.semicolon { throw unsupported(statement.span) }
        statement
    }
    let propagates = expression.kind.is(NodeKind.Try)
    let call = if propagates { node(parsed, child(parsed, expression, 0u32)) } else { expression }
    if !call.kind.is(NodeKind.Call) { throw unsupported(call.span) }
    let callee = node(parsed, child(parsed, call, 0u32))
    if !callee.kind.is(NodeKind.Field) || shape.receiver_mode as u32 == interfaces.Receiver.Static as u32 {
        throw unsupported(callee.span)
    }
    let subject = node(parsed, child(parsed, callee, 0u32))
    if !subject.kind.is(NodeKind.Name) || (try name(bytes, parsed, subject)).as_slice() != b"self" {
        throw unsupported(subject.span)
    }
    let method = node(parsed, child(parsed, callee, 1u32))
    let present(target) = contracts.get(try name(bytes, parsed, method)) else {
        throw CheckError(CheckPhase.Type, method.span, "method is not declared by this interface")
    }
    let called = try interfaces.method_shape(bytes, parsed, node(parsed, *target))
    if called.receiver_mode as u32 == interfaces.Receiver.Static as u32 ||
        called.receiver_mode as u32 == interfaces.Receiver.Take as u32 || called.unsafe_call ||
        called.region_binder.is_present() {
        throw unsupported(method.span)
    }
    if called.receiver_mode as u32 == interfaces.Receiver.Mut as u32 &&
        shape.receiver_mode as u32 != interfaces.Receiver.Mut as u32 {
        throw CheckError(CheckPhase.Ownership, subject.span, "mutable method requires mutable self")
    }
    let (expected, returned, called_error, result_source) = try typed_interface_signature(sources, declarations, layouts, mounts, libraries,
        owner, none, called)
    if result_source.is_present() { throw unsupported(expression.span) }
    if let present(effect) = called_error {
        if !propagates || error.is_none() || !effect.is(error.or_panic()) {
            throw CheckError(CheckPhase.Effects, expression.span, "propagated error must match the declared throws type")
        }
    } else if propagates {
        throw CheckError(CheckPhase.Effects, expression.span, "try/capture requires a typed throwing expression")
    }
    if (discard && !result.is_scalar(Scalar.Unit)) || (!discard && !result.is(returned)) {
        throw CheckError(CheckPhase.Type, statement.span, "default body does not match the declared result type")
    }
    if discard {
        let DataType.Scalar(_) | DataType.Enumeration(_) = returned else { throw unsupported(statement.span) }
    }
    let arguments = node(parsed, child(parsed, call, 1u32))
    if (arguments.children.end - arguments.children.begin) as usize != expected.len() {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    for index in 0usize..expected.len() {
        try check_forward_argument(source, declarations[owner], declarations, shape, parameters,
            node(parsed, child(parsed, arguments, index as u32)), expected[index])
    }
}

fn check_safe_typed_contracts(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    for owner in 0usize..declarations.len() {
        let table = read declarations[owner].interfaces
        for index in 0usize..table.declaration_count() {
            if table.is_unsafe(index) { continue }
            let present(contracts) = table.typed_methods(index) else { continue }
            let source = source_file(sources, owner)
            var methods = contracts.values()
            while let present(method) = methods.next() {
                let member = node(source.syntax, *method)
                let shape = try interfaces.method_shape(source.bytes.as_slice(), source.syntax, member)
                let _ = try function_attributes(source.bytes.as_slice(), source.syntax, member, shape.attributes)
                if (try table.family_projection(index, source.bytes.as_slice(), source.syntax,
                    node(source.syntax, shape.result), shape.region_binder)).is_present() {
                    if shape.body.is_present() { throw unsupported(member.span) }
                    let _ = try family_method_error(sources, declarations, layouts, mounts, libraries, owner, shape)
                    continue
                }
                if shape.receiver_mode as u32 == interfaces.Receiver.Take as u32 {
                    if shape.type_binder.is_present() {
                        let _ = try consuming_generic_default(sources, declarations, mounts, libraries,
                            interfaces.InterfaceId(owner, index), shape)
                    } else if (try consuming_associated_slot(source, table, index, shape)).is_none() {
                        try check_consuming_default(sources, declarations, mounts, libraries, owner, shape)
                    }
                    continue
                }
                let (parameters, result, error, result_source) = try typed_interface_signature(sources, declarations, layouts, mounts, libraries,
                    owner, none, shape)
                if result_source.is_present() {
                    if let present(body) = shape.body {
                        let block = node(source.syntax, body)
                        if block.children.end - block.children.begin != 1u32 { throw unsupported(block.span) }
                        let statement = node(source.syntax, child(source.syntax, block, 0u32))
                        if !statement.kind.is(NodeKind.Unary) || statement.semicolon { throw unsupported(statement.span) }
                        let access = try operator_span(source.syntax, statement)
                        let operand = node(source.syntax, ungroup(source.syntax, child(source.syntax, statement, 0u32)))
                        let bytes = source.bytes.as_slice()
                        if read bytes[access.begin as usize..access.end as usize] != b"mut" ||
                            !operand.kind.is(NodeKind.Name) ||
                            read bytes[operand.span.begin as usize..operand.span.end as usize] != b"self" {
                            throw CheckError(CheckPhase.Region, statement.span, "returned mutable place must come from the receiver")
                        }
                    }
                    continue
                }
                try check_forwarding_default(sources, declarations, layouts, mounts, libraries, owner, contracts, shape,
                    parameters, result, error)
            }
        }
    }
}

fn abstract_scalar_signature(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    definition: interfaces.InterfaceId, instance: usize, target: interfaces.Target,
    read contract: interfaces.AbstractReadMethod): (List<DataType>, DataType) throws CheckError {
    let owner = definition.module_index
    let source = source_file(sources, owner)
    let annotation = node(source.syntax, contract.shape.result)
    let interfaces.Target.Scalar(subject) = target else { throw unsupported(annotation.span) }
    let arguments = declarations[owner].interfaces.instance_arguments(instance)
    var parameters = with_capacity<DataType>(contract.parameters.len() + 1usize)
    parameters.push(DataType.ReadScalarPlace(subject))
    for slot in contract.parameters.as_slice() {
        let argument = if slot == arguments.len() { Pointee.Scalar(subject) } else { arguments[slot] }
        let Pointee.Scalar(scalar) = argument else { throw unsupported(annotation.span) }
        parameters.push(DataType.ReadScalarPlace(scalar))
    }
    let result = try signature_type(sources, declarations, layouts, mounts[sources[owner].package_index], libraries,
        owner, annotation, true, true)
    (take parameters, result)
}

fn implement_abstract_scalar(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    owner: usize, read implementation: interfaces.Implementation,
    read contracts: Map<List<u8>, interfaces.AbstractReadMethod>, mut functions: List<Function>,
    mut scopes: List<Map<List<u8>, usize>>, mut defaults: List<InterfaceDefault>
): Map<List<u8>, FunctionId> throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let module_mounts = read mounts[sources[owner].package_index]
    let interfaces.Target.Scalar(subject) = implementation.target else { throw unsupported(implementation.span) }
    var methods = Map<List<u8>, FunctionId>()
    for position in implementation.members.children.begin..implementation.members.children.end {
        let id = parsed.children[position as usize]
        let member = node(parsed, id)
        let shape = try interfaces.method_shape(bytes, parsed, member)
        let present(contract) = contracts.get(shape.name) else {
            throw CheckError(CheckPhase.Type, member.span, "method is not declared by this interface")
        }
        let mismatch = CheckError(CheckPhase.Type, member.span, "method signature does not match the interface")
        if shape.receiver_mode as u32 != interfaces.Receiver.Read as u32 || shape.unsafe_call ||
            shape.receiver_annotation.is_present() || shape.region_binder.is_present() || shape.type_binder.is_present() ||
            shape.error.is_present() || shape.constraints.is_present() || shape.parameters.len() != contract.parameters.len() {
            throw mismatch
        }
        let (parameters, expected) = try abstract_scalar_signature(sources, declarations, layouts, mounts, libraries,
            implementation.definition, implementation.index, implementation.target, contract)
        for index in 0usize..shape.parameters.len() {
            let parameter = node(parsed, shape.parameters[index])
            let present(operation) = parameter.operation else { throw mismatch }
            let span = parsed.tokens[operation as usize].span
            if read bytes[span.begin as usize..span.end as usize] != b"read" ||
                parameter.children.end - parameter.children.begin != 2u32 { throw mismatch }
            let ty = node(parsed, child(parsed, parameter, 1u32))
            let actual = if read bytes[ty.span.begin as usize..ty.span.end as usize] == b"Self" { DataType.Scalar(subject) }
                else { try signature_type(sources, declarations, layouts, module_mounts, libraries, owner, ty, false, false) }
            let DataType.Scalar(scalar) = actual else { throw mismatch }
            if !parameters[index + 1usize].is(DataType.ReadScalarPlace(scalar)) { throw mismatch }
        }
        let annotation = node(parsed, shape.result)
        let result = try signature_type(sources, declarations, layouts, module_mounts, libraries, owner, annotation, true, true)
        let present(body) = shape.body else { throw mismatch }
        if !result.is(expected) { throw mismatch }
        let (hint, tracking) = try function_attributes(bytes, parsed, member, shape.attributes)
        if methods.insert(take shape.name, FunctionId(owner, functions.len())).is_present() {
            throw CheckError(CheckPhase.Name, member.span, "duplicate implementation method")
        }
        functions.push(Function(id, body, result, take parameters, false, 0usize, hint, false, tracking,
            none, none, none, none, List<usize>()))
        scopes.push(take shape.locals)
    }
    var entries = contracts.values()
    while let present(method) = entries.next() {
        if methods.contains_key(method.shape.name) { continue }
        if method.shape.body.is_none() {
            throw CheckError(CheckPhase.Type, implementation.span, "implementation is missing an interface method")
        }
        defaults.push(InterfaceDefault(implementation.definition, implementation.index, implementation.target, method.declaration))
    }
    methods
}

fn implement_typed_interface(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    owner: usize, read implementation: interfaces.Implementation, read contracts: Map<List<u8>, NodeId>,
    mut functions: List<Function>, mut scopes: List<Map<List<u8>, usize>>, mut defaults: List<InterfaceDefault>
): Map<List<u8>, FunctionId> throws CheckError {
    let expected_owner = implementation.definition.module_index
    let expected_source = source_file(sources, expected_owner)
    let source = source_file(sources, owner)
    var methods = Map<List<u8>, FunctionId>()
    for position in implementation.members.children.begin..implementation.members.children.end {
        let id = source.syntax.children[position as usize]
        let member = node(source.syntax, id)
        if member.kind.is(NodeKind.AssociatedType) { continue }
        let shape = try interfaces.method_shape(source.bytes.as_slice(), source.syntax, member)
        let present(contract) = contracts.get(shape.name) else {
            throw CheckError(CheckPhase.Type, member.span, "method is not declared by this interface")
        }
        let expected = try interfaces.method_shape(expected_source.bytes.as_slice(), expected_source.syntax,
            node(expected_source.syntax, *contract))
        let mismatch = CheckError(CheckPhase.Type, member.span, "method signature does not match the interface")
        if expected.receiver_mode as u32 != shape.receiver_mode as u32 || expected.unsafe_call != shape.unsafe_call {
            throw mismatch
        }
        let table = read declarations[expected_owner].interfaces
        let family = try table.family_projection(implementation.definition.index, expected_source.bytes.as_slice(),
            expected_source.syntax, node(expected_source.syntax, expected.result), expected.region_binder)
        let (arguments, result, error, result_source) = if let present(slot) = family {
            let expected_error = try family_method_error(sources, declarations, layouts, mounts, libraries, expected_owner, expected)
            let error = try family_method_error(sources, declarations, layouts, mounts, libraries, owner, shape)
            if expected_error.is_present() != error.is_present() { throw mismatch }
            if let present(actual) = error, !actual.is(expected_error.or_panic()) { throw mismatch }
            let annotation = node(source.syntax, shape.result)
            let required = interfaces.witness_value(table.associated_type(implementation.index, slot))
            let result = if let present(actual_slot) = try table.family_projection(implementation.definition.index,
                source.bytes.as_slice(), source.syntax, annotation, shape.region_binder) {
                interfaces.witness_value(table.associated_type(implementation.index, actual_slot))
            } else { try signature_type(sources, declarations, layouts, mounts[sources[owner].package_index], libraries,
                owner, annotation, true, true, false, true) }
            if !required.is(result) || (error.is_present() && !result.is_effect_payload()) { throw mismatch }
            let parameter = match implementation.target {
                interfaces.Target.Scalar(scalar) => {
                    if !scalar.has_scalar_storage() { throw unsupported(member.span) }
                    DataType.ReadScalarPlace(scalar)
                },
                interfaces.Target.Product(product) => {
                    let state = read layouts[product.module_index][product.index]
                    if !state.value_eligible && !owned_product_value(declarations, layouts, product) { throw unsupported(member.span) }
                    DataType.ReadProductPlace(product)
                }
            }
            (alloc.vec.from_array([parameter]), result, error, none)
        } else if let interfaces.Receiver.Take = expected.receiver_mode {
            let table = read declarations[expected_owner].interfaces
            let present(slot) = try consuming_associated_slot(expected_source, table, implementation.definition.index, expected) else {
                throw unsupported(member.span)
            }
            let interfaces.Target.Product(receiver_product) = implementation.target else { throw unsupported(member.span) }
            let present(annotation) = shape.receiver_annotation else { throw mismatch }
            let receiver_annotation = node(source.syntax, annotation)
            let module_mounts = read mounts[sources[owner].package_index]
            let actual_receiver = try product_pointee(sources, declarations, module_mounts, libraries, owner,
                present(receiver_product), receiver_annotation)
            if !interfaces.same_associated_type(actual_receiver, Pointee.Product(receiver_product)) ||
                !shape.parameters.is_empty() || shape.error.is_present() || shape.constraints.is_present() ||
                shape.region_binder.is_present() { throw mismatch }
            let annotation = node(source.syntax, shape.result)
            let result = try signature_type(sources, declarations, layouts, module_mounts, libraries, owner,
                annotation, true, true, false, true)
            let Pointee.Product(product) = table.associated_type(implementation.index, slot) else {
                throw unsupported(annotation.span)
            }
            if !result.is(DataType.Product(product)) { throw mismatch }
            if !owned_product_value(declarations, layouts, receiver_product) { throw unsupported(receiver_annotation.span) }
            (alloc.vec.from_array([DataType.Product(receiver_product)]), result, none, none)
        } else {
            let (expected_args, expected_result, expected_error, expected_source) = try typed_interface_signature(
                sources, declarations, layouts, mounts, libraries, expected_owner, present(implementation.target), expected)
            let (arguments, result, error, result_source) = try typed_interface_signature(
                sources, declarations, layouts, mounts, libraries, owner, present(implementation.target), shape)
            if expected_source != result_source || !expected_result.is(result) || expected_args.len() != arguments.len() ||
                expected_error.is_present() != error.is_present() { throw mismatch }
            if let present(actual) = error, !actual.is(expected_error.or_panic()) { throw mismatch }
            for index in 0usize..arguments.len() {
                if !expected_args[index].is(arguments[index]) { throw mismatch }
            }
            (take arguments, result, error, result_source)
        }
        let present(body) = shape.body else { throw unsupported(member.span) }
        let (hint, tracking) = try function_attributes(source.bytes.as_slice(), source.syntax, member, shape.attributes)
        if methods.insert(take shape.name, FunctionId(owner, functions.len())).is_present() {
            throw CheckError(CheckPhase.Name, member.span, "duplicate implementation method")
        }
        functions.push(Function(id, body, result, take arguments, false, 0usize, hint, shape.unsafe_call, tracking,
            none, error, none, result_source, List<usize>()))
        scopes.push(take shape.locals)
    }
    if methods.len() != contracts.len() {
        var entries = contracts.values()
        while let present(id) = entries.next() {
            let member = node(expected_source.syntax, *id)
            let shape = try interfaces.method_shape(expected_source.bytes.as_slice(), expected_source.syntax, member)
            if methods.contains_key(shape.name) { continue }
            if shape.body.is_none() {
                throw CheckError(CheckPhase.Type, implementation.span, "implementation is missing an interface method")
            }
            if shape.type_binder.is_present() { continue }
            defaults.push(InterfaceDefault(implementation.definition, implementation.index, implementation.target, *id))
        }
    }
    methods
}

copy type InterfaceDefault {
    definition: interfaces.InterfaceId
    instance: usize
    target: interfaces.Target
    declaration: NodeId
}

fn materialize_interface_default(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    request: InterfaceDefault): Unit throws CheckError {
    let owner = request.definition.module_index
    let source = source_file(sources, owner)
    let member = node(source.syntax, request.declaration)
    let shape = try interfaces.method_shape(source.bytes.as_slice(), source.syntax, member)
    let present(body) = shape.body else { panic("interface default has no body") }
    let (parameters, result, error, result_source) = {
        let table = read declarations[owner].interfaces
        let methods = table.abstract_methods(request.definition.index)
        if let present(method) = methods.get(shape.name) {
            let (parameters, result) = try abstract_scalar_signature(sources, declarations, layouts, mounts, libraries,
                request.definition, request.instance, request.target, method)
            (take parameters, result, none, none)
        } else {
            try typed_interface_signature(sources, declarations, layouts, mounts, libraries, owner, present(request.target), shape)
        }
    }
    let (hint, tracking) = try function_attributes(source.bytes.as_slice(), source.syntax, member, shape.attributes)
    let index = declarations[owner].functions.len()
    let target = FunctionId(owner, index)
    let binding = (request.definition, request.instance)
    let _ = declarations[owner].interface_defaults.insert(index, take binding)
    let parameter_owner = declarations[owner].parameters.len()
    declarations[owner].parameter_owners.push(parameter_owner)
    declarations[owner].parameters.push(take shape.locals)
    declarations[owner].functions.push(Function(request.declaration, body, result, take parameters, false, 0usize,
        hint, shape.unsafe_call, tracking, none, error, none, result_source, List<usize>()))
    declarations[owner].interfaces.add_typed_default(request.instance, take shape.name, target)
}

fn check_abstract_enum_arm(read sources: List<SourceModule>, read declarations: List<Declarations>,
    owner: usize, enumeration: EnumId, binding: NodeId?, branch: NodeId): Unit throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let value = node(parsed, ungroup(parsed, branch))
    if value.kind.is(NodeKind.Boolean) { return }
    if !value.kind.is(NodeKind.Call) { throw unsupported(value.span) }
    let callee = node(parsed, child(parsed, value, 0u32))
    if !callee.kind.is(NodeKind.Field) { throw unsupported(callee.span) }
    let subject = node(parsed, ungroup(parsed, child(parsed, callee, 0u32)))
    if !subject.kind.is(NodeKind.Name) { throw unsupported(subject.span) }
    let present(pattern) = binding else {
        throw CheckError(CheckPhase.Name, subject.span, "unresolved default method value")
    }
    if (try name(bytes, parsed, subject)) != (try name(bytes, parsed, node(parsed, pattern))) {
        throw CheckError(CheckPhase.Name, subject.span, "unresolved default method value")
    }
    let member = node(parsed, child(parsed, callee, 1u32))
    let present(method) = try visible_inherent_method(sources, declarations, owner, InherentOwner.Enumeration(enumeration), member, true) else {
        throw CheckError(CheckPhase.Type, member.span, "unknown enum receiver method")
    }
    let scope = read declarations[method.module_index]
    let present(index) = scope.definition_ids[method.index] else { throw unsupported(member.span) }
    let function = read scope.functions[index]
    let arguments = node(parsed, child(parsed, value, 1u32))
    if (arguments.children.end - arguments.children.begin) as usize + 1usize != function.parameters.len() {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    if arguments.children.begin != arguments.children.end || function.unsafe_call || function.error.is_present() {
        throw unsupported(value.span)
    }
    if !function.result.is_scalar(Scalar.Bool) {
        throw CheckError(CheckPhase.Type, value.span, "default body does not match the declared result type")
    }
}

fn check_abstract_optional_default(read sources: List<SourceModule>, read declarations: List<Declarations>,
    owner: usize, enumeration: EnumId, item: SyntaxNode): Unit throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var succeeded = false
    var failed = false
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm = node(parsed, parsed.children[position as usize])
        let pattern = node(parsed, child(parsed, arm, 0u32))
        let arity = pattern.children.end - pattern.children.begin
        if arm.children.end - arm.children.begin != 2u32 || !pattern.kind.is(NodeKind.PatternVariant) ||
            arity == 0u32 { throw unsupported(pattern.span) }
        let tag = node(parsed, child(parsed, pattern, 0u32)).span
        let spelling = read bytes[tag.begin as usize..tag.end as usize]
        let absent = try optional_pattern(spelling, arity, pattern.span)
        if (absent && failed) || (!absent && succeeded) {
            throw CheckError(CheckPhase.Type, arm.span, "unreachable match arm")
        }
        if absent { failed = true } else { succeeded = true }
        let binding = if absent { none } else {
            let id = child(parsed, pattern, 1u32)
            let payload = node(parsed, id)
            if payload.kind.is(NodeKind.Name) { present(id) }
            else if payload.kind.is(NodeKind.PatternWildcard) { none }
            else { throw unsupported(payload.span) }
        }
        try check_abstract_enum_arm(sources, declarations, owner, enumeration, binding, child(parsed, arm, 1u32))
    }
    if !succeeded || !failed { throw CheckError(CheckPhase.Type, item.span, "nonexhaustive match") }
}

fn check_abstract_interface_defaults(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    for owner in 0usize..declarations.len() {
        let table = read declarations[owner].interfaces
        if !table.has_interfaces() { continue }
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let module_mounts = read mounts[sources[owner].package_index]
        for index in 0usize..table.declaration_count() {
            var methods = table.abstract_methods(index).values()
            while let present(method) = methods.next() {
                let annotation = node(parsed, method.shape.result)
                let result = try signature_type(sources, declarations, layouts, module_mounts, libraries, owner, annotation, true, true)
                if !result.is_scalar(Scalar.Bool) {
                    let DataType.Optional(mettle_types.CopyPayload.Enumeration(_)) = result else { throw unsupported(annotation.span) }
                }
                let present(body) = method.shape.body else { continue }
                let block = node(parsed, body)
                if block.children.end - block.children.begin != 1u32 { throw unsupported(block.span) }
                let statement = child(parsed, block, 0u32)
                let initial = node(parsed, statement)
                if initial.semicolon { throw unsupported(initial.span) }
                var value = node(parsed, ungroup(parsed, statement))
                if !result.is_scalar(Scalar.Bool) { throw unsupported(value.span) }
                while value.kind.is(NodeKind.Unary) {
                    let span = try operator_span(parsed, value)
                    if read bytes[span.begin as usize..span.end as usize] != b"!" { throw unsupported(span) }
                    value = node(parsed, ungroup(parsed, child(parsed, value, 0u32)))
                }
                if value.kind.is(NodeKind.Boolean) { continue }
                let matching = value.kind.is(NodeKind.Match)
                let call = if matching {
                    if value.operation.is_present() { throw unsupported(value.span) }
                    node(parsed, ungroup(parsed, child(parsed, value, 0u32)))
                } else { value }
                let returned = node(parsed, try table.abstract_read_call(index, bytes, parsed, method, call))
                let ty = try signature_type(sources, declarations, layouts, module_mounts, libraries, owner, returned, true, true)
                if matching, let DataType.Optional(mettle_types.CopyPayload.Enumeration(enumeration)) = ty {
                    try check_abstract_optional_default(sources, declarations, owner, enumeration, value)
                } else if matching || !ty.is_scalar(Scalar.Bool) {
                    throw CheckError(CheckPhase.Type, value.span, "default body does not match the declared result type")
                }
            }
        }
    }
}

fn register_constructor(read bytes: [u8], read parsed: Parsed, has_parent: bool, owner: usize, product: ProductId,
    id: NodeId, read layouts: List<List<ProductState>>, mut declarations: List<Declarations>): Unit throws CheckError {
    let span = node(parsed, id).span
    let state = read layouts[product.module_index][product.index]
    let header = read declarations[product.module_index].products[product.index]
    if header.application.is_present() || !header.parameters.is_empty() || !header.regions.is_empty() ||
        header.destructor.is_present() || !state.read_eligible || state.value_eligible || state.layout.is_none() ||
        declarations[product.module_index].constructors.contains_key(product.index) {
        throw unsupported(span)
    }
    for field in state.fields.as_slice() {
        match field.field_type {
            FieldType.Scalar(scalar) => { if !scalar.has_scalar_storage() { throw unsupported(span) } },
            FieldType.Array(_) => {},
            _ => { throw unsupported(span) }
        }
    }
    let (function, parameters) = take try constructor_header(bytes, parsed, id, has_parent, product)
    let target = FunctionDeclaration(owner, declarations[owner].function_headers.len())
    let _ = declarations[product.module_index].constructors.insert(product.index, target)
    declarations[owner].function_headers.push(take function)
    declarations[owner].parameters.push(take parameters)
}

fn resolve_signatures(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    try resolve_interface_contracts(sources, mut declarations, layouts, mounts, libraries)
    try resolve_superinterfaces(sources, mut declarations, mounts, libraries)
    try check_safe_typed_contracts(sources, declarations, layouts, mounts, libraries)
    try register_nominal_implementations(sources, mut declarations, layouts, mounts, libraries)
    try check_associated_bounds(sources, declarations, layouts, mounts, libraries)
    for scope in declarations.as_slice() {
        for header in scope.products.as_slice() {
            let present(application) = header.application.as_view() else { continue }
            let origin = application.origin
            let parameters = read declarations[origin.module_index].products[origin.index].parameters
            for index in 0usize..parameters.len() {
                let present(bounds) = parameters[index].bound else { continue }
                let argument = if let TypeIdentity.Named(Pointee.Product(id)) = application.arguments[index] { present(id) } else { none }
                try require_nominal_argument_bounds(sources, declarations, mounts, libraries, origin.module_index,
                    bounds, argument, application.span)
            }
        }
    }
    var interface_defaults = List<InterfaceDefault>()
    var has_interfaces = false
    for scope in declarations.as_slice() {
        if scope.interfaces.has_interfaces() { has_interfaces = true; break }
    }
    for module_index in 0usize..sources.len() {
        let source = source_file(sources, module_index)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let package_index = sources[module_index].package_index
        for index in 0usize..declarations[module_index].products.len() {
            let product = ProductId(module_index, index)
            let header = read declarations[module_index].products[index]
            if header.application.is_present() || !header.members.kind.is(NodeKind.Members) { continue }
            let members = header.members
            for position in members.children.begin..members.children.end {
                let id = parsed.children[position as usize]
                if !node(parsed, id).kind.is(NodeKind.Constructor) { continue }
                try register_constructor(bytes, parsed, sources[module_index].parent.is_present(), module_index,
                    product, id, layouts, mut declarations)
            }
        }
        for index in 0usize..declarations[module_index].inherent_extensions.len() {
            let extension = declarations[module_index].inherent_extensions[index]
            let item = node(parsed, extension.id)
            let annotation = node(parsed, child(parsed, item, extension.offset))
            let owner = match try product_pointee(sources, declarations, mounts[package_index], libraries,
                module_index, none, annotation) {
                Pointee.Product(product) => {
                    if declarations[product.module_index].products[product.index].members.kind.is(NodeKind.TypeTuple) {
                        throw unsupported(annotation.span)
                    }
                    InherentOwner.Product(product)
                },
                Pointee.Enumeration(enumeration) => {
                    let header = read declarations[enumeration.module_index].enumerations[enumeration.index]
                    if !header.copyable || header.variants.is_empty() { throw unsupported(annotation.span) }
                    InherentOwner.Enumeration(enumeration)
                },
                Pointee.Scalar(_) => throw unsupported(annotation.span)
            }
            let (owner_module, enumeration, owner_index) = owner.identity()
            if sources[owner_module].package_index != package_index { throw unsupported(annotation.span) }
            let members = node(parsed, child(parsed, item, extension.offset + 1u32))
            for position in members.children.begin..members.children.end {
                let id = parsed.children[position as usize]
                if node(parsed, id).kind.is(NodeKind.Constructor) {
                    let InherentOwner.Product(product) = owner else { throw unsupported(node(parsed, id).span) }
                    try register_constructor(bytes, parsed, sources[module_index].parent.is_present(), module_index,
                        product, id, layouts, mut declarations)
                    continue
                }
                let (identifier, header, parameters) = try signature_header(bytes, parsed, ActiveItem(id, 0u32, false),
                    sources[module_index].parent.is_present(), present(owner))
                if enumeration && header.method_receiver.is_none() { throw unsupported(node(parsed, id).span) }
                let key = (enumeration, owner_index, take identifier)
                let target = FunctionDeclaration(module_index, declarations[module_index].function_headers.len())
                if declarations[owner_module].inherent_methods.insert(take key, target).is_present() {
                    throw CheckError(CheckPhase.Type, node(parsed, id).span, "overlapping inherent method declarations")
                }
                declarations[module_index].function_headers.push(take header)
                declarations[module_index].parameters.push(take parameters)
            }
        }
    }
    for module_index in 0usize..sources.len() {
        let source = source_file(sources, module_index)
        let parsed = read source.syntax
        let module_mounts = read mounts[sources[module_index].package_index]
        let bytes = source.bytes.as_slice()
        for index in 0usize..declarations[module_index].function_headers.len() {
            let parameter_count = if let present(generic) = declarations[module_index].function_headers[index].generics.as_view() {
                generic.bounds.len()
            } else { 0usize }
            for parameter in 0usize..parameter_count {
                let signature = read declarations[module_index].function_headers[index].generics.as_view().or_panic()
                let resolved = try resolve_generic_obligations(sources, declarations, module_mounts, libraries, module_index,
                    signature.bounds, parameter, signature.regions, signature.names)
                let generic = declarations[module_index].function_headers[index].generics.as_mut().or_panic()
                generic.bounds[parameter].nominal = take resolved
            }
            let (result, error, resolved_parameters) = {
                var resolved_parameters = List<(usize, GenericType)>()
                let header = read declarations[module_index].function_headers[index]
                if let present(generic) = header.generics.as_view() {
                    for bounds in generic.bounds.as_slice() {
                        if let present(id) = bounds.static_bound {
                            let bound = node(parsed, id)
                            if (try annotation_nominal(sources, declarations, module_mounts, libraries, module_index, bound)).is_present() {
                                throw CheckError(CheckPhase.Feature, bound.span, "native nominal generic bounds are not supported yet")
                            }
                        }
                    }
                    let error = if let present(GenericType.DeferredResult(id)) = generic.error {
                        let annotation = node(parsed, id)
                        let resolved = try signature_type(sources, declarations, layouts, module_mounts, libraries, module_index,
                            annotation, true, true, false, true)
                        if let DataType.Product(product) = resolved { present(GenericType.Product(product)) }
                        else { throw unsupported(annotation.span) }
                    } else { none }
                    for parameter in 0usize..generic.parameters.len() {
                        if let GenericType.DeferredFormatParameter(id, span) = generic.parameters[parameter] {
                            let annotation = node(parsed, id)
                            let product = try canonical_format_message(sources, declarations, module_mounts, libraries,
                                module_index, annotation, span)
                            if layouts[product.module_index][product.index].region_field.is_none() {
                                throw unsupported(annotation.span)
                            }
                            resolved_parameters.push((parameter, GenericType.FormatMessage(product)))
                        } else if let GenericType.DeferredOutcome(slot, id) = generic.parameters[parameter] {
                            let annotation = node(parsed, id)
                            let resolved = try signature_type(sources, declarations, layouts, module_mounts, libraries,
                                module_index, annotation, true, false, false, true)
                            let present(payload) = resolved.effect_payload() else { throw unsupported(annotation.span) }
                            resolved_parameters.push((parameter, GenericType.Outcome(slot, payload)))
                        } else if let GenericType.DeferredMutParameter(id) = generic.parameters[parameter] {
                            let annotation = node(parsed, id)
                            let DataType.Product(product) = try signature_type(sources, declarations, layouts,
                                module_mounts, libraries, module_index, annotation, true, false) else {
                                throw unsupported(annotation.span)
                            }
                            if !declarations[product.module_index].products[product.index].regions.is_empty() {
                                throw unsupported(annotation.span)
                            }
                            resolved_parameters.push((parameter, GenericType.MutProduct(product)))
                        } else if let GenericType.DeferredParameter(id, by_read) = generic.parameters[parameter] {
                            let annotation = node(parsed, id)
                            let resolved = if by_read,
                                let present(cell) = try optional_cell_annotation(sources, module_mounts, libraries, module_index, annotation),
                                let present((owner, payload)) = try ref_cell_application(sources, declarations, module_mounts,
                                    libraries, module_index, node(parsed, cell)),
                                let present(slot) = try generic_parameter(bytes, parsed, payload, generic.names) {
                                if generic.bounds[slot].unsized {
                                    throw CheckError(CheckPhase.Type, payload.span, "cell payload requires a sized type")
                                }
                                GenericType.RefCellParameter(owner, slot)
                            } else if annotation.kind.is(NodeKind.TypeApply) {
                                if by_read { throw unsupported(annotation.span) }
                                let product = try dependent_product_type(sources, declarations, mounts, libraries, module_index, generic, annotation, false)
                                if let GenericType.DependentProduct(_, _) = product, !generic.takes[parameter] {
                                    throw unsupported(annotation.span)
                                }
                                product
                            } else if by_read {
                                let pointee = try product_pointee(sources, declarations, module_mounts, libraries, module_index, none, annotation)
                                let present(view) = readonly_generic_type(GenericArgument.Named(pointee), layouts) else {
                                    throw unsupported(annotation.span)
                                }
                                if let DataType.ReadProductPlace(product) = view { GenericType.ReadProduct(product) }
                                else if let DataType.ReadByteProduct(product) = view { GenericType.ReadByteProduct(product) }
                                else { throw unsupported(annotation.span) }
                            } else {
                                match try signature_type(sources, declarations, layouts, module_mounts, libraries,
                                    module_index, annotation, true, false) {
                                    DataType.Product(product) => GenericType.Product(product),
                                    DataType.Enumeration(id) => GenericType.Enumeration(id),
                                    DataType.Pointer(pointer) => GenericType.Pointer(pointer),
                                    DataType.ByteSlicePointer(access) => GenericType.ByteSlicePointer(access),
                                    _ => { throw unsupported(annotation.span) }
                                }
                            }
                            resolved_parameters.push((parameter, resolved))
                        }
                    }
                    let result = if let GenericType.DeferredResult(id) = generic.result {
                        let annotation = node(parsed, id)
                        if let present((cell, origin)) = try sourced_borrow(bytes, parsed, annotation, b"read"),
                            let present((owner, payload)) = try ref_cell_application(sources, declarations, module_mounts,
                                libraries, module_index, cell),
                            let present(slot) = try generic_parameter(bytes, parsed, payload, generic.names) {
                            let spelling = read bytes[origin.span.begin as usize..origin.span.end as usize]
                            var source: usize? = none
                            for parameter in 0usize..header.parameters.len() {
                                let item = node(parsed, header.parameters[parameter])
                                if (try name(bytes, parsed, node(parsed, child(parsed, item, 0u32)))).as_slice() == spelling {
                                    source = present(parameter)
                                    break
                                }
                            }
                            let present(index) = source else {
                                throw CheckError(CheckPhase.Region, origin.span, "unknown return borrow source")
                            }
                            var matches = false
                            for (position, value) in resolved_parameters.as_slice() {
                                if position == index, let GenericType.RefCellParameter(root, parameter) = value {
                                    matches = root == owner && parameter == slot
                                    break
                                }
                            }
                            if !matches {
                                throw CheckError(CheckPhase.Region, cell.span, "returned product must match the source cell payload")
                            }
                            present(GenericType.ReadRefCell(slot, index))
                        } else if annotation.kind.is(NodeKind.TypeApply) {
                            present(try dependent_product_type(sources, declarations, mounts, libraries, module_index, generic, annotation, true))
                        } else {
                            match try signature_type(sources, declarations, layouts, module_mounts, libraries, module_index,
                                annotation, true, true) {
                                DataType.Product(product) => present(GenericType.Product(product)),
                                DataType.Pointer(pointer) => present(GenericType.Pointer(pointer)),
                                DataType.ByteSlicePointer(access) => present(GenericType.ByteSlicePointer(access)),
                                DataType.StaticText => present(GenericType.StaticText),
                                _ => { throw unsupported(annotation.span) }
                            }
                        }
                    } else { none }
                    (result, error, take resolved_parameters)
                } else { (none, none, take resolved_parameters) }
            }
            if !resolved_parameters.is_empty() {
                let generic = declarations[module_index].function_headers[index].generics.as_mut().or_panic()
                for (parameter, value) in resolved_parameters.as_slice() { generic.parameters[parameter] = value }
            }
            if let present(result) = result {
                let generic = declarations[module_index].function_headers[index].generics.as_mut().or_panic()
                generic.result = result
            }
            if let present(error) = error {
                let generic = declarations[module_index].function_headers[index].generics.as_mut().or_panic()
                generic.error = present(error)
            }
            if !has_interfaces || declarations[module_index].function_headers[index].constructor.is_present() { continue }
            if declarations[module_index].function_headers[index].generics.is_present() ||
                declarations[module_index].function_headers[index].region_binder.is_present() { continue }
            let generic = {
                let scope = read declarations[module_index]
                try bare_signature(sources, declarations, module_mounts, libraries, module_index, scope.function_headers[index])
            }
            declarations[module_index].function_headers[index].generics = take generic
        }
        let headers = read declarations[module_index].function_headers
        var functions = with_capacity<Function>(headers.len())
        var definitions = with_capacity<usize?>(headers.len())
        var parameter_owners = with_capacity<usize>(headers.len())
        for index in 0usize..headers.len() {
            let header = read headers[index]
            if header.generics.is_present() {
                definitions.push(none)
                continue
            }
            definitions.push(present(functions.len()))
            parameter_owners.push(index)
            let foreign = header.c_symbol.is_present()
            if header.region_binder.is_present() && (foreign || header.method_receiver.is_present() || header.track_caller) {
                throw unsupported(node(parsed, header.declaration).span)
            }
            var region_source: usize? = none
            var parameters = with_capacity<DataType>(header.parameters.len() + (header.method_receiver.is_present() as usize))
            var format_parameters = List<usize>()
            if let present(method_receiver) = header.method_receiver {
                let writable = if let interfaces.Receiver.Mut = method_receiver.access { true } else { false }
                let taking = if let interfaces.Receiver.Take = method_receiver.access { true } else { false }
                let receiver_type = match method_receiver.owner {
                    InherentOwner.Product(product) => {
                        let state = read layouts[product.module_index][product.index]
                        let byte_tail = has_byte_tail(state)
                        if !state.value_eligible && ((!byte_tail && !state.read_eligible) ||
                            (byte_tail && (writable || taking)) || header.unsafe_call) {
                            throw unsupported(node(parsed, header.declaration).span)
                        }
                        if taking && !state.value_eligible && !owned_product_value(declarations, layouts, product) {
                            throw unsupported(node(parsed, header.declaration).span)
                        }
                        if let present(id) = method_receiver.annotation {
                            let annotation = node(parsed, id)
                            let Pointee.Product(owner) = try product_pointee(sources, declarations, module_mounts, libraries,
                                module_index, present(product), annotation) else { throw unsupported(annotation.span) }
                            if !owner.is(product) { throw unsupported(annotation.span) }
                        }
                        if byte_tail { DataType.ReadByteProduct(product) }
                        else if taking { DataType.Product(product) }
                        else if writable { DataType.ProductPlace(product) }
                        else { DataType.ReadProductPlace(product) }
                    },
                    InherentOwner.Enumeration(enumeration) => {
                        if writable { throw unsupported(node(parsed, header.declaration).span) }
                        if let present(id) = method_receiver.annotation {
                            let annotation = node(parsed, id)
                            if !annotation.kind.is(NodeKind.TypeName) ||
                                read bytes[annotation.span.begin as usize..annotation.span.end as usize] != b"Self" {
                                let Pointee.Enumeration(owner) = try product_pointee(sources, declarations, module_mounts,
                                    libraries, module_index, none, annotation) else { throw unsupported(annotation.span) }
                                if !owner.is(enumeration) { throw unsupported(annotation.span) }
                            }
                        }
                        DataType.Enumeration(enumeration)
                    }
                }
                parameters.push(receiver_type)
            }
            for id in header.parameters.as_slice() {
                let parameter = node(parsed, id)
                let offset = parameter_annotation(parsed, parameter)
                let annotation = node(parsed, child(parsed, parameter, offset))
                if offset == 2u32 {
                    let base = if annotation.kind.is(NodeKind.TypeApply) {
                        node(parsed, child(parsed, annotation, 0u32))
                    } else { annotation }
                    let product = try canonical_format_message(sources, declarations, module_mounts, libraries,
                        module_index, base, node(parsed, child(parsed, parameter, 0u32)).span)
                    let slot = parameters.len()
                    let format_type = if annotation.kind.is(NodeKind.TypeApply) {
                        let present(resolved) = try region_product_type(sources, declarations, layouts,
                            module_mounts, libraries, module_index, annotation, header.region_binder, present(slot)) else {
                            throw unsupported(annotation.span)
                        }
                        if let present(index) = resolved.region_parameter() {
                            if region_source.is_present() { throw unsupported(annotation.span) }
                            region_source = present(index)
                        }
                        resolved
                    } else {
                        if layouts[product.module_index][product.index].region_field.is_none() { throw unsupported(annotation.span) }
                        DataType.RegionProduct(product, SliceBacking.Parameter(slot))
                    }
                    format_parameters.push(slot)
                    parameters.push(format_type)
                    continue
                }
                let borrowed_slice = !foreign && !header.unsafe_call && annotation.kind.is(NodeKind.TypeSlice) &&
                    annotation.children.end - annotation.children.begin == 1u32
                let access = if let present(mode) = parameter.operation {
                    let span = parsed.tokens[mode as usize].span
                    read bytes[span.begin as usize..span.end as usize]
                } else { b"" }
                if access == b"read" && !foreign && imported_module(declarations, module_index, b"core".to_vec()).is_none(),
                    let present(scalar) = try atomic_annotation(sources, module_mounts, libraries, module_index, annotation) {
                    parameters.push(DataType.ReadAtomicPointer(scalar))
                    continue
                }
                if access == b"read" && !foreign && !header.unsafe_call && header.method_receiver.is_none() &&
                    imported_module(declarations, module_index, b"core".to_vec()).is_none(),
                    let present(payload) = try optional_cell_annotation(sources, module_mounts, libraries, module_index, annotation) {
                    let annotation = node(parsed, payload)
                    let DataType.Product(product) = try signature_type(sources, declarations, layouts, module_mounts,
                        libraries, module_index, annotation, true, false, false, true) else { throw unsupported(annotation.span) }
                    if declarations[product.module_index].products[product.index].copyable { throw unsupported(annotation.span) }
                    parameters.push(DataType.ReadOptionalCell(product))
                    continue
                }
                if borrowed_slice, let present(view) = byte_slice_parameter(bytes, parsed, annotation, access) {
                    parameters.push(view)
                    continue
                }
                if !foreign && annotation.kind.is(NodeKind.TypeArray) && (access == b"read" || access == b"mut") {
                    let array = try scalar_array_annotation(bytes, parsed, annotation)
                    parameters.push(if access == b"read" { DataType.ReadArrayPlace(array) } else { DataType.ArrayPlace(array) })
                    continue
                }
                if let present(binder_id) = header.region_binder, access == b"read" || access == b"" {
                    if let present(descriptor) = try region_product_type(sources, declarations, layouts, module_mounts,
                        libraries, module_index, annotation, header.region_binder, present(parameters.len())) {
                        if let present(index) = descriptor.region_parameter() {
                            if region_source.is_present() { throw unsupported(annotation.span) }
                            region_source = present(index)
                        }
                        parameters.push(descriptor)
                        continue
                    }
                    if access == b"read" && annotation.kind.is(NodeKind.TypeSources) &&
                        annotation.children.end - annotation.children.begin == 2u32 {
                        let view = node(parsed, child(parsed, annotation, 0u32))
                        let text = if view.kind.is(NodeKind.TypeName) {
                            if let present(NominalType.Text) = try annotation_nominal(sources, declarations,
                                module_mounts, libraries, module_index, view) { true } else { false }
                        } else { false }
                        if text || (view.kind.is(NodeKind.TypeSlice) && view.children.end - view.children.begin == 1u32) {
                            if region_source.is_present() { throw unsupported(annotation.span) }
                            let origin = node(parsed, child(parsed, annotation, 1u32))
                            if (try name(bytes, parsed, origin)).as_slice() != (try name(bytes, parsed, node(parsed, binder_id))).as_slice() {
                                throw CheckError(CheckPhase.Region, origin.span, "unknown region or view source")
                            }
                            let source = parameters.len()
                            region_source = present(source)
                            if text {
                                parameters.push(DataType.NamedText(source))
                                continue
                            }
                            let element = if byte_slice_annotation(bytes, parsed, view) { SliceElement.Byte } else {
                                let pointee = node(parsed, child(parsed, view, 0u32))
                                let DataType.Product(product) = try signature_type(sources, declarations, layouts, module_mounts,
                                    libraries, module_index, pointee, true, false) else { throw unsupported(pointee.span) }
                                SliceElement.Product(product)
                            }
                            parameters.push(DataType.TrackedSlice(element, SliceBacking.Parameter(source)))
                            continue
                        }
                    }
                }
                if !foreign && (!header.unsafe_call || header.region_binder.is_present()) && (access == b"read" || access == b"take") &&
                    (annotation.kind.is(NodeKind.TypeName) || annotation.kind.is(NodeKind.TypeApply)) {
                    let nominal = if annotation.kind.is(NodeKind.TypeName) {
                        let resolved = try annotation_nominal(sources, declarations, module_mounts, libraries, module_index, annotation)
                        if let present(NominalType.Alias(id)) = resolved,
                            let AliasState.Resolved(Pointee.Product(product)) = declarations[id.module_index].aliases[id.index].state {
                            present(NominalType.Product(product))
                        } else { resolved }
                    } else if let present(product) = declarations[module_index].product_applications.get(annotation.span.begin) {
                        present(NominalType.Product(*product))
                    } else { none }
                    if access == b"read", let present(NominalType.Text) = nominal {
                        parameters.push(DataType.BorrowedText)
                        continue
                    }
                    if let present(NominalType.Product(id)) = nominal, has_byte_tail(layouts[id.module_index][id.index]) {
                        if access == b"take" {
                            throw CheckError(CheckPhase.Type, annotation.span, "unsized product requires a readonly view")
                        }
                        parameters.push(DataType.ReadByteProduct(id))
                        continue
                    }
                    if access == b"read", let present(NominalType.Product(id)) = nominal,
                        layouts[id.module_index][id.index].value_eligible || layouts[id.module_index][id.index].read_eligible {
                        parameters.push(DataType.ReadProductPlace(id))
                        continue
                    }
                }
                let mutable = if parameter.operation.is_present() {
                    if foreign || (access != b"mut" && access != b"take" && access != b"read") {
                        throw unsupported(parameter.span)
                    }
                    access == b"mut"
                } else { false }
                if borrowed_slice && !mutable {
                    if byte_slice_annotation(bytes, parsed, annotation) { parameters.push(DataType.BorrowedBytes) }
                    else {
                        let element = node(parsed, child(parsed, annotation, 0u32))
                        let DataType.Product(product) = try signature_type(sources, declarations, layouts, module_mounts,
                            libraries, module_index, element, true, false) else { throw unsupported(element.span) }
                        parameters.push(DataType.BorrowedProducts(product))
                    }
                    continue
                }
                let resolved = try signature_type(sources, declarations, layouts, module_mounts, libraries,
                    module_index, annotation, !foreign && (!header.unsafe_call || mutable), false,
                    !foreign && !header.unsafe_call && parameter.operation.is_none(), access == b"take")
                if foreign && !resolved.is_c_value() { throw unsupported(annotation.span) }
                if access == b"read" {
                    let DataType.Scalar(_) = resolved else { throw unsupported(parameter.span) }
                    let present(place) = resolved.as_read_place() else { throw unsupported(annotation.span) }
                    parameters.push(place)
                } else if mutable {
                    let present(place) = resolved.as_place() else { throw unsupported(annotation.span) }
                    parameters.push(place)
                } else { parameters.push(resolved) }
            }
            let annotation = node(parsed, header.result)
            let borrowed = if let present(method) = header.method_receiver,
                let InherentOwner.Product(product) = method.owner,
                let interfaces.Receiver.Read = method.access,
                !header.unsafe_call && header.error.is_none(),
                let present(payload) = try receiver_borrow_payload(bytes, parsed, annotation) {
                let inner = node(parsed, payload)
                if byte_slice_annotation(bytes, parsed, inner) {
                    if !has_byte_tail(layouts[product.module_index][product.index]) { throw unsupported(inner.span) }
                    present(DataType.BorrowedBytes)
                } else {
                    let id = try receiver_borrow_product(sources, declarations, layouts, module_mounts, libraries,
                        module_index, present(product), inner)
                    present(read_product_type(id, layouts[id.module_index][id.index]))
                }
            } else { none }
            var result_source: usize? = none
            let named_borrow = if !foreign && header.region_binder.is_none() && header.method_receiver.is_none() && !header.unsafe_call && header.error.is_none(),
                let present(payload) = try single_read_payload(bytes, parsed, annotation) {
                let lifetime = node(parsed, child(parsed, annotation, 1u32))
                let spelling = read bytes[lifetime.span.begin as usize..lifetime.span.end as usize]
                if spelling != b"static" && spelling != b"self" {
                    for index in 0usize..header.parameters.len() {
                        let parameter = node(parsed, header.parameters[index])
                        let identifier = try name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32)))
                        if identifier.as_slice() == spelling { result_source = present(index); break }
                    }
                    let present(index) = result_source else {
                        throw CheckError(CheckPhase.Region, lifetime.span, "unknown return borrow source")
                    }
                    if let DataType.ReadOptionalCell(product) = parameters[index] {
                        let result = node(parsed, payload)
                        let Pointee.Product(id) = try product_pointee(sources, declarations, module_mounts, libraries,
                            module_index, none, result) else { throw unsupported(result.span) }
                        if !id.is(product) {
                            throw CheckError(CheckPhase.Region, result.span, "returned product must match the source cell payload")
                        }
                        present(DataType.ReadProductPlace(id))
                    } else {
                        if !parameters[index].is(DataType.BorrowedBytes) { throw unsupported(lifetime.span) }
                        let id = try receiver_borrow_product(sources, declarations, layouts, module_mounts, libraries,
                            module_index, none, node(parsed, payload))
                        if !has_byte_tail(layouts[id.module_index][id.index]) { throw unsupported(annotation.span) }
                        present(DataType.ReadByteProduct(id))
                    }
                } else { none }
            } else { none }
            let region_result = if !foreign && (!header.unsafe_call || header.region_binder.is_present()) && header.method_receiver.is_none() {
                if let present(binder) = header.region_binder, let present(source) = region_source,
                    let present((view, origin)) = try sourced_borrow(bytes, parsed, annotation, b"read"),
                    (try name(bytes, parsed, origin)).as_slice() == (try name(bytes, parsed, node(parsed, binder))).as_slice() {
                    if byte_slice_annotation(bytes, parsed, view) {
                        present(DataType.TrackedSlice(SliceElement.Byte, SliceBacking.Parameter(source)))
                    } else if view.kind.is(NodeKind.TypeSlice) && view.children.end - view.children.begin == 1u32 {
                        let pointee = node(parsed, child(parsed, view, 0u32))
                        let DataType.Product(product) = try signature_type(sources, declarations, layouts, module_mounts,
                            libraries, module_index, pointee, true, false) else { throw unsupported(pointee.span) }
                        present(DataType.TrackedSlice(SliceElement.Product(product), SliceBacking.Parameter(source)))
                    } else if view.kind.is(NodeKind.TypeName),
                        let present(NominalType.Text) = try annotation_nominal(sources, declarations, module_mounts, libraries, module_index, view) {
                        present(DataType.NamedText(source))
                    } else { throw unsupported(view.span) }
                } else {
                    try region_product_type(sources, declarations, layouts, module_mounts, libraries, module_index,
                        annotation, header.region_binder, region_source)
                }
            } else { none }
            if header.region_binder.is_present() && region_source.is_none() { throw unsupported(annotation.span) }
            let result = if let present(product) = header.constructor { DataType.ProductPlace(product) }
                else if annotation.kind.is(NodeKind.Block) { DataType.Scalar(Scalar.Unit) }
                else if let present(result) = region_result { result }
                else if let present(result) = borrowed { result }
                else if let present(result) = named_borrow { result }
                else { try signature_type(sources, declarations, layouts, module_mounts, libraries, module_index,
                    annotation, !foreign && !header.unsafe_call, true, false, !foreign && !header.unsafe_call) }
            if foreign && !result.is_c_value() { throw unsupported(annotation.span) }
            let error = if let present(id) = header.error {
                let effect = node(parsed, id)
                let resolved = try signature_type(sources, declarations, layouts, module_mounts, libraries, module_index,
                    effect, !header.unsafe_call, true, false, true)
                if !resolved.is_effect_payload() { throw unsupported(effect.span) }
                if !result.is_effect_payload() && !result.is_scalar(Scalar.Never) { throw unsupported(annotation.span) }
                present(resolved)
            } else { none }
            let symbol = if let present(name) = header.c_symbol.as_view() { present(name.duplicate()) } else { none }
            functions.push(Function(header.declaration, header.body, result, take parameters, header.visibility.exported(), 0usize,
                header.inline_hint, header.unsafe_call, header.track_caller, take symbol, error, none, result_source, take format_parameters))
        }
        let implementations = core.mem.replace(mut declarations[module_index].implementations, List<interfaces.Implementation>())
        var parameters = core.mem.replace(mut declarations[module_index].parameters, List<Map<List<u8>, usize>>())
        let first_implementation = parameters.len()
        for implementation in implementations.as_slice() {
            let contract_owner = implementation.definition.module_index
            for edge in declarations[contract_owner].interfaces.parents(implementation.definition.index) {
                let parent = edge.contract
                if !edge.arguments.is_empty() {
                    let arguments = declarations[contract_owner].interfaces.instance_arguments(implementation.index)
                    var inherited = with_capacity<Pointee>(edge.arguments.len())
                    for slot in edge.arguments.as_slice() {
                        inherited.push(if slot == arguments.len() { implementation.target.pointee() } else { arguments[slot] })
                    }
                    try declarations[parent.module_index].interfaces.require_applied_parent(parent.index, implementation.target,
                        take inherited, implementation.span)
                } else {
                    try declarations[parent.module_index].interfaces.require_instance(parent.index, implementation.target,
                        Map<usize, Pointee>(), implementation.span)
                }
            }
            let receiver_product = if let interfaces.Target.Product(product) = implementation.target { present(product) } else { none }
            if let present(product) = receiver_product,
                declarations[contract_owner].interfaces.static_bound(implementation.definition.index) &&
                !declarations[product.module_index].products[product.index].regions.is_empty() {
                throw CheckError(CheckPhase.Type, implementation.span, "interface implementation requires a Static type")
            }
            let typed = {
                let table = read declarations[contract_owner].interfaces
                let abstract_methods = table.abstract_methods(implementation.definition.index)
                if !abstract_methods.is_empty() {
                    present(try implement_abstract_scalar(sources, declarations, layouts, mounts, libraries, module_index,
                        implementation, abstract_methods, mut functions, mut parameters, mut interface_defaults))
                } else if let present(contracts) = table.typed_methods(implementation.definition.index) {
                    present(try implement_typed_interface(sources, declarations, layouts, mounts, libraries, module_index,
                        implementation, contracts, mut functions, mut parameters, mut interface_defaults))
                } else { none }
            }
            match take typed {
                present(methods) => {
                    declarations[contract_owner].interfaces.set_typed_methods(implementation, take methods)
                    continue
                },
                none => {}
            }
            var results = Map<u32, DataType>()
            let receiver_type = if let present(product) = receiver_product {
                present(read_product_type(product, layouts[product.module_index][product.index]))
            } else if let interfaces.Target.Scalar(scalar) = implementation.target {
                if scalar.has_scalar_storage() { present(DataType.ReadScalarPlace(scalar)) } else { none }
            } else { none }
            let members = implementation.members
            for position in members.children.begin..members.children.end {
                let method = node(parsed, parsed.children[position as usize])
                if !method.kind.is(NodeKind.Function) { continue }
                for child_index in method.children.begin..method.children.end {
                    let id = parsed.children[child_index as usize]
                    let annotation = node(parsed, id)
                    if annotation.kind.is(NodeKind.Parameters) {
                        for position in annotation.children.begin..annotation.children.end {
                            let parameter = node(parsed, parsed.children[position as usize])
                            if parameter.children.end - parameter.children.begin != 2u32 { continue }
                            let id = child(parsed, parameter, 1u32)
                            let ty = node(parsed, id)
                            if ty.kind.is(NodeKind.TypeName) {
                                let head = node(parsed, child(parsed, ty, 0u32)).span
                                let spelling = read bytes[head.begin as usize..head.end as usize]
                                if spelling != b"Self" && primitive_scalar(spelling).is_none() {
                                    let actual = try signature_type(sources, declarations, layouts, module_mounts, libraries,
                                        module_index, ty, true, false)
                                    let _ = results.insert(id.index, actual)
                                }
                            }
                        }
                    } else if let present(payload) = try receiver_borrow_payload(bytes, parsed, annotation) {
                        let present(_) = receiver_product else { throw unsupported(annotation.span) }
                        let product = try receiver_borrow_product(sources, declarations, layouts, module_mounts,
                            libraries, module_index, receiver_product, node(parsed, payload))
                        let _ = results.insert(id.index, read_product_type(product, layouts[product.module_index][product.index]))
                    } else if annotation.kind.is(NodeKind.TypeName) {
                        let head = node(parsed, child(parsed, annotation, 0u32)).span
                        let spelling = read bytes[head.begin as usize..head.end as usize]
                        if spelling != b"Self" && primitive_scalar(spelling).is_none(),
                            let present(NominalType.Product(_) | NominalType.Enumeration(_)) = try annotation_nominal(sources, declarations, module_mounts,
                                libraries, module_index, annotation) {
                            let actual = try signature_type(sources, declarations, layouts, module_mounts, libraries,
                                module_index, annotation, true, true)
                            let _ = results.insert(id.index, actual)
                        }
                    }
                }
            }
            try declarations[contract_owner].interfaces.implement(bytes, parsed, implementation,
                module_index, results, receiver_type, mut functions, mut parameters)
        }
        for index in first_implementation..parameters.len() { parameter_owners.push(index) }
        for index in 0usize..declarations[module_index].products.len() {
            let product = ProductId(module_index, index)
            let header = read declarations[module_index].products[index]
            let destructor_body = if let present(application) = header.application.as_view() {
                application.destructor_body
            } else if header.parameters.is_empty(), let present(destructor) = header.destructor {
                present(child(parsed, node(parsed, destructor), 0u32))
            } else { none }
            if let present(body) = destructor_body, let present(destructor) = header.destructor {
                if !owned_product_value(declarations, layouts, product) { continue }
                let id = FunctionId(module_index, functions.len())
                var bindings = Map<List<u8>, usize>()
                let _ = bindings.insert(b"self".to_vec(), 0usize)
                parameter_owners.push(parameters.len())
                parameters.push(take bindings)
                functions.push(Function(destructor, body, DataType.Scalar(Scalar.Unit),
                    alloc.vec.from_array([DataType.ProductPlace(product)]), false, 0usize,
                    InlineHint.Default, false, false, none, none, none, none, List<usize>()))
                declarations[module_index].products[index].destructor_function = present(id)
            }
        }
        declarations[module_index].definition_ids = take definitions
        declarations[module_index].parameter_owners = take parameter_owners
        declarations[module_index].parameters = take parameters
        declarations[module_index].functions = take functions
    }
    for request in interface_defaults.as_slice() {
        try materialize_interface_default(sources, mut declarations, layouts, mounts, libraries, request)
    }
    try check_abstract_interface_defaults(sources, declarations, layouts, mounts, libraries)
}

fn specialized_destructor_body(read bytes: [u8], read parsed: Parsed, destructor: NodeId,
    read parameters: List<ProductParameter>): NodeId? throws CheckError {
    let body = child(parsed, node(parsed, destructor), 0u32)
    var first = body
    while node(parsed, first).children.begin != node(parsed, first).children.end {
        first = child(parsed, node(parsed, first), 0u32)
    }
    for index in first.index..body.index {
        let item = node(parsed, NodeId(index))
        if !item.kind.is(NodeKind.Name) { continue }
        let spelling = try name(bytes, parsed, item)
        if spelling.as_slice() == b"Self" { return none }
        for parameter in parameters.as_slice() {
            if parameter.name.as_slice() == spelling.as_slice() { return none }
        }
    }
    present(body)
}

fn invocation_target(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, from: usize,
    invocation: SyntaxNode, builtin: bool): MacroId? throws CheckError {
    let source = source_file(sources, from)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var components = List<SyntaxNode>()
    var head = node(parsed, child(parsed, invocation, 0u32))
    if invocation.operation.is_none() {
        let count = invocation.children.end - invocation.children.begin
        var index = 0u32
        while head.kind.is(NodeKind.Attribute) || (builtin && head.kind.is(NodeKind.Visibility)) {
            index += 1u32
            head = node(parsed, child(parsed, invocation, index))
        }
        if index != count - 2u32 && !builtin {
            throw CheckError(CheckPhase.Feature, invocation.span, "native item macro invocations must be unqualified")
        }
        var tail = count - 2u32
        while tail > index {
            components.push(node(parsed, child(parsed, invocation, tail)))
            tail -= 1u32
        }
    } else {
        while head.kind.is(NodeKind.Field) {
            components.push(node(parsed, child(parsed, head, 1u32)))
            head = node(parsed, child(parsed, head, 0u32))
        }
    }
    if !head.kind.is(NodeKind.Name) { throw unsupported(invocation.span) }
    let qualified = !components.is_empty()
    let selector = if qualified { components[0usize] } else { head }
    var scope = from
    if qualified {
        let spelling = try name(bytes, parsed, head)
        var relative = false
        if let present(mount) = implicit_module(sources, declarations, from, mounts, libraries, spelling) {
            scope = mount
        } else {
            let raw = read bytes[head.span.begin as usize..head.span.end as usize]
            relative = raw == b"self" || raw == b"super"
            if raw != b"self" { components.push(head) }
        }
        while components.len() > 1usize {
            let component = components.pop().or_panic()
            if relative && read bytes[component.span.begin as usize..component.span.end as usize] == b"super" {
                scope = try parent_scope(sources, scope, invocation.span)
                continue
            }
            relative = false
            let spelling = try name(bytes, parsed, component)
            let link = if let present(declared) = declared_module(sources, scope, spelling) {
                present(declared)
            } else { imported_module(declarations, scope, spelling) }
            if builtin && link.is_none() { return none }
            scope = try module_step(sources, scope, from, link, invocation.span)
        }
    }
    let spelling = try name(bytes, parsed, selector)
    let present(link) = macro_binding(declarations, scope, spelling) else {
        if builtin { return none }
        throw CheckError(CheckPhase.Name, invocation.span, "unresolved or inaccessible macro invocation")
    }
    if !link.exported && !inside_module(sources, from, scope) {
        throw CheckError(CheckPhase.Name, invocation.span, "unresolved or inaccessible macro invocation")
    }
    if qualified && invocation.operation.is_none() {
        throw CheckError(CheckPhase.Feature, invocation.span, "native item macro invocations must be unqualified")
    }
    present(link.target)
}

fn macro_error(error: ExpansionError): CheckError {
    CheckError(if error.fault.unsupported() { CheckPhase.Feature } else { CheckPhase.Macro }, error.span, error.fault.message())
}

fn append_member_assembly(read source: SourceFile, item: SyntaxNode, read features: List<String>,
    debug_assertions: bool, mut calls: List<SyntaxNode>): Unit throws CheckError {
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let members = node(parsed, child(parsed, item, item.children.end - item.children.begin - 1u32))
    if !members.kind.is(NodeKind.Members) { return }
    for index in members.children.begin..members.children.end {
        let id = parsed.children[index as usize]
        let member = node(parsed, id)
        if !member.kind.is(NodeKind.Function) && !member.kind.is(NodeKind.Constructor) { continue }
        var pending = List<NodeId>()
        var found = List<SyntaxNode>()
        var local_definition: Span? = none
        pending.push(id)
        while let present(next) = pending.pop() {
            let part = node(parsed, next)
            if part.kind.is(NodeKind.MacroDefinition) {
                local_definition = present(part.span)
            } else if part.kind.is(NodeKind.MacroInvocation) {
                if part.operation.is_present() && mettle_syntax.assembly.candidate(bytes, parsed, part).is_present() {
                    found.push(part)
                }
            } else {
                var reverse = part.children.end
                while reverse > part.children.begin {
                    reverse -= 1u32
                    let nested = parsed.children[reverse as usize]
                    pending.push(nested)
                }
            }
        }
        if found.is_empty() { continue }
        var active = true
        for offset in 0u32..(member.children.end - member.children.begin) {
            let attribute = node(parsed, child(parsed, member, offset))
            if !attribute.kind.is(NodeKind.Attribute) { break }
            let identifier = node(parsed, child(parsed, attribute, 0u32))
            if read bytes[identifier.span.begin as usize..identifier.span.end as usize] == b"cfg" {
                let included = try cfg_attribute(bytes, parsed, attribute, features, debug_assertions)
                active = active && included
            }
        }
        if !active { continue }
        if let present(span) = local_definition {
            throw CheckError(CheckPhase.Feature, span, "native macro expansion requires file-level definitions")
        }
        calls.append(mut found)
    }
}

fn select_assembly(read bytes: [u8], read parsed: Parsed, invocation: SyntaxNode,
    call: mettle_syntax.assembly.AssemblyCall): Span throws CheckError {
    if call.attributed {
        throw CheckError(CheckPhase.Feature, call.span, "attributes on global assembly are not implemented")
    }
    let arguments = mettle_syntax.assembly.arguments(bytes, parsed, call)
    if !arguments.diagnostics.issues.is_empty() {
        let issue = arguments.diagnostics.issues[0usize]
        let phase = match issue.phase {
            Phase.Lex => CheckPhase.Lex,
            Phase.Parse => CheckPhase.Parse,
            Phase.Feature => CheckPhase.Feature,
            Phase.Limit => CheckPhase.Limit
        }
        throw CheckError(phase, issue.span, issue.message)
    }
    let path = node(parsed, child(parsed, invocation, 0u32))
    let leaf = if path.kind.is(NodeKind.Field) { node(parsed, child(parsed, path, 1u32)) } else { path }
    if invocation.operation.is_none() ||
        (try name(bytes, parsed, leaf)).as_slice() != b"asm" {
        throw CheckError(CheckPhase.Feature, call.span, "native global and naked assembly are not supported")
    }
    call.arguments
}

fn resolve_defaults(read sources: List<SourceModule>, mut declarations: List<Declarations>): Unit throws CheckError {
    for owner in 0usize..declarations.len() {
        let parsed = read source_file(sources, owner).syntax
        let (plans, helpers) = {
            let scope = read declarations[owner]
            var plans = List<(usize, DefaultArguments)>()
            var helpers = List<(Function, usize)>()
            for index in 0usize..scope.function_headers.len() {
                let header = read scope.function_headers[index]
                if header.parameters.is_empty() { continue }
                let last = node(parsed, header.parameters[header.parameters.len() - 1usize])
                if last.children.end - last.children.begin != parameter_annotation(parsed, last) + 2u32 { continue }
                let present(target) = scope.definition_ids[index] else { panic("unresolved defaulted function") }
                let function = read scope.functions[target]
                for position in 0usize..function.parameters.len() {
                    let parameter = node(parsed, header.parameters[position])
                    let data_type = function.parameters[position]
                    let required = parameter.children.end - parameter.children.begin != parameter_annotation(parsed, parameter) + 2u32
                    let supported = match data_type {
                        DataType.BorrowedText | DataType.ReadProductPlace(_) => true,
                        DataType.Scalar(_) => parameter.operation.is_none(),
                        DataType.Product(_) | DataType.Enumeration(_) | DataType.Optional(_) => required,
                        DataType.BorrowedBytes | DataType.BorrowedProducts(_) => required,
                        DataType.TrackedSlice(_, SliceBacking.Parameter(_)) => required,
                        DataType.StaticText | DataType.StaticBytes => required,
                        _ => false
                    }
                    if !supported { throw unsupported(parameter.span) }
                }
                var first = true
                for position in 0usize..header.parameters.len() {
                    let parameter = node(parsed, header.parameters[position])
                    if parameter.children.end - parameter.children.begin != parameter_annotation(parsed, parameter) + 2u32 { continue }
                    if first {
                        plans.push((target, DefaultArguments(position, scope.functions.len() + helpers.len())))
                        first = false
                    }
                    let default_node = child(parsed, parameter, 2u32)
                    var earlier = with_capacity<DataType>(position)
                    for parameter in 0usize..position {
                        let data_type = function.parameters[parameter]
                        earlier.push(take data_type)
                    }
                    let data_type = function.parameters[position]
                    let result = match data_type {
                        DataType.BorrowedText => DataType.StaticText,
                        DataType.ReadProductPlace(id) => DataType.Product(id),
                        _ => data_type
                    }
                    helpers.push((Function(default_node, default_node, result,
                        take earlier, false, 0usize, InlineHint.Default, false, false, none, none, none, none, List<usize>()), index))
                }
            }
            (take plans, take helpers)
        }
        for (target, plan) in take plans { declarations[owner].functions[target].defaults = present(plan) }
        for (helper, index) in take helpers {
            declarations[owner].functions.push(take helper)
            declarations[owner].parameter_owners.push(index)
        }
    }
}

fn macro_reference_scopes(read sources: List<SourceModule>, file: usize, read origins: [Origin]): List<(u32, usize)> throws CheckError {
    var references = List<(u32, usize)>()
    var boundaries = List<(u32, usize)>()
    for origin in origins {
        if !origin.reference { continue }
        let authored = origin.spelling
        let present(site) = origin.invocation else { throw unsupported(authored) }
        if authored.source as usize != file || site.source as usize != file {
            throw unsupported(site)
        }
        if boundaries.is_empty() {
            boundaries.push((0u32, file))
            let source = source_file(sources, file)
            var pending = List<usize>()
            let root = file
            pending.push(root)
            while let present(owner) = pending.pop() {
                for declaration in try module_declarations(sources, owner) {
                    let present(body) = declaration.body else { continue }
                    let present(link) = declared_module(sources, owner, declaration.name) else { throw unsupported(declaration.span) }
                    let span = node(source.syntax, body).span
                    boundaries.push((span.begin, link.index))
                    boundaries.push((span.end, owner))
                    pending.push(link.index)
                }
            }
            boundaries.sort_by_key(fn(read boundary: (u32, usize)): u32 { boundary.0 })
        }
        let spelling = boundaries.partition_point(fn(read boundary: (u32, usize)): bool { boundary.0 <= authored.begin })
        references.push((origin.start as u32, boundaries[spelling - 1usize].1))
    }
    references
}

pub fn expand_modules(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, read feature_sets: List<List<String>>,
    debug_assertions: bool, mut detail: String): List<(Expansion, List<(u32, usize)>)?> throws CheckError {
    var calls = List<List<SyntaxNode>>()
    var has_calls = false
    let no_features = List<String>()
    for index in 0usize..sources.len() {
        let scope = read sources[index]
        let source = source_file(sources, index)
        var active = List<NodeId>()
        for item in scope.items.as_slice() { active.push(item.id) }
        var found = match take capture invocations(source.syntax, active.as_slice()) {
            success(found) => take found,
            failure(error) => { throw macro_error(error) }
        }
        let features = if scope.package_index < feature_sets.len() { read feature_sets[scope.package_index] }
            else { read no_features }
        for declaration in scope.items.as_slice() {
            let item = node(source.syntax, declaration.id)
            if item.kind.is(NodeKind.Extension) {
                try append_member_assembly(source, item, features, debug_assertions, mut found)
            }
        }
        found.sort_by_key(fn(read invocation: SyntaxNode): u32 { invocation.span.begin })
        has_calls = has_calls || !found.is_empty()
        calls.push(take found)
    }
    var expansions = List<(Expansion, List<(u32, usize)>)?>()
    if !has_calls {
        for _ in 0usize..sources.len() { expansions.push(none) }
        return expansions
    }
    let (scopes, _) = try collect_scopes(sources, mounts, libraries, true)
    var file_edits = with_capacity<List<Edit>>(sources.len())
    var file_assembly = with_capacity<List<Span>>(sources.len())
    var item_macros = Map<usize, Map<List<u8>, NodeId>>()
    let no_macros = Map<List<u8>, NodeId>()
    for _ in 0usize..sources.len() {
        file_edits.push(List<Edit>())
        file_assembly.push(List<Span>())
    }
    for index in 0usize..sources.len() {
        if calls[index].is_empty() { continue }
        let source = source_file(sources, index)
        for invocation in calls[index].as_slice() {
            let builtin = mettle_syntax.assembly.candidate(source.bytes.as_slice(), source.syntax, invocation)
            let present(target) = try invocation_target(sources, scopes, mounts[sources[index].package_index], libraries, index,
                invocation, builtin.is_present()) else {
                let arguments = try select_assembly(source.bytes.as_slice(), source.syntax, invocation, builtin.or_panic())
                file_assembly[sources[index].file].push(arguments)
                continue
            }
            let owner = source_file(sources, target.module_index)
            let scope = target.module_index
            let item_macro = invocation.operation.is_none() && sources[index].file == sources[scope].file
            if item_macro && !item_macros.contains_key(scope) {
                var definitions = Map<List<u8>, NodeId>()
                let macros = read scopes[scope].macros
                var names = macros.keys()
                while let present(spelling) = names.next() {
                    let declaration = macros.get(spelling).or_panic().declaration
                    let _ = definitions.insert(spelling.as_slice().to_vec(), declaration)
                }
                let key = scope
                let _ = item_macros.insert(key, take definitions)
            }
            let locals = if item_macro { item_macros.get(scope).or_panic() } else { read no_macros }
            let edit = match take capture mettle_syntax.macros.expand_invocation(owner.bytes.as_slice(), owner.syntax,
                node(owner.syntax, target.declaration), source.bytes.as_slice(), source.syntax, invocation, mut detail, locals) {
                success(edit) => take edit,
                failure(error) => { throw macro_error(error) }
            }
            file_edits[sources[index].file].push(take edit)
        }
    }
    for edits in take file_edits {
        let assembly = read file_assembly[expansions.len()]
        if edits.is_empty() && assembly.is_empty() { expansions.push(none); continue }
        let source = source_file(sources, expansions.len())
        let expanded = match take capture mettle_syntax.macros.apply_with_assembly(source.bytes.as_slice(), take edits, assembly.as_slice()) {
            success(expanded) => take expanded,
            failure(error) => { throw macro_error(error) }
        }
        let expansion = expanded.or_panic()
        let references = try macro_reference_scopes(sources, expansions.len(), expansion.origins.as_slice())
        expansions.push(present((take expansion, take references)))
    }
    expansions
}

fn check_foreign_symbols(read sources: List<SourceModule>, read declarations: List<Declarations>): Unit throws CheckError {
    var symbols = Map<List<u8>, FunctionId>()
    for module_index in 0usize..declarations.len() {
        let functions = read declarations[module_index].functions
        for index in 0usize..functions.len() {
            let function = read functions[index]
            let present(symbol) = function.c_symbol.as_view() else { continue }
            let span = node(source_file(sources, module_index).syntax, function.declaration).span
            if let present(previous) = symbols.get(symbol.name) {
                let earlier = read declarations[previous.module_index].functions[previous.index]
                if earlier.c_symbol.as_view().or_panic().variadic != symbol.variadic ||
                    !mettle_types.same_c_signature(earlier.result, earlier.parameters.as_slice(), function.result, function.parameters.as_slice()) {
                    throw CheckError(CheckPhase.Type, span, "conflicting declarations for the same external C symbol")
                }
                if function.is_c_import() { continue }
                if !earlier.is_c_import() { throw CheckError(CheckPhase.Name, span, "duplicate external C definition") }
            }
            let _ = symbols.insert(symbol.name.as_slice().to_vec(), FunctionId(module_index, index))
        }
    }
}

fn intern_specialization(take request: Specialization, read layouts: List<List<ProductState>>, mut declarations: List<Declarations>,
    mut instances: Map<(usize, bool, usize, List<(usize, usize, usize)>), FunctionId>,
    mut pending: Deque<DefinitionWork>): FunctionId {
    let owner = request.declaration.module_index
    let declaration = request.declaration.index
    let (explicit, products, result, error, result_source) = match take request.arguments {
        SpecializationArguments.Explicit(values, result, error, source) => (take values, List<ProductId>(), result, error, source),
        SpecializationArguments.ReadProducts(values) => {
            let GenericType.Scalar(result) = declarations[owner].function_headers[declaration].generics.as_view().or_panic().result else {
                panic("implicit specialization requires a scalar result")
            }
            (List<GenericArgument>(), take values, DataType.Scalar(result), none, none)
        },
        SpecializationArguments.ConsumingMethod(body, self_type, other_type, result, definition, instance, locals) => {
            let types = alloc.vec.from_array([Pointee.Product(self_type).identity_key(), Pointee.Product(other_type).identity_key()])
            let key = (owner, true, declaration, take types)
            if let present(existing) = instances.get(key) { return *existing }
            let index = declarations[owner].functions.len()
            let parameter_owner = declarations[owner].parameters.len()
            declarations[owner].parameter_owners.push(parameter_owner)
            declarations[owner].parameters.push(take locals)
            let parameters = alloc.vec.from_array([DataType.Product(self_type), DataType.Product(other_type)])
            declarations[owner].functions.push(Function(NodeId(declaration as u32), body, DataType.Product(result),
                take parameters, false, 0usize, InlineHint.Default, false, false, none, none, none, none, List<usize>()))
            let default_index = index
            let _ = declarations[owner].interface_defaults.insert(take default_index, (definition, instance))
            let _ = instances.insert(take key, FunctionId(owner, index))
            pending.push_back(DefinitionWork(FunctionId(owner, index), List<GenericArgument>()))
            return FunctionId(owner, index)
        }
    }
    var types = with_capacity<(usize, usize, usize)>(explicit.len() + products.len())
    for argument in explicit.as_slice() {
        types.push(argument.key())
    }
    for product in products.as_slice() {
        types.push(Pointee.Product(product).identity_key())
    }
    let key = (owner, false, declaration, take types)
    if let present(existing) = instances.get(key) { return *existing }
    let function = {
        let header = read declarations[owner].function_headers[declaration]
        let signature = header.generics.as_view().or_panic()
        let arguments = explicit.as_slice()
        var parameters = with_capacity<DataType>(signature.parameters.len())
        var format_parameters = List<usize>()
        var product_index = 0usize
        for value in signature.parameters.as_slice() {
            if let GenericType.ReadInterface(_) = value {
                let product = products[product_index]
                parameters.push(read_product_type(product, layouts[product.module_index][product.index]))
                product_index += 1usize
            } else if let GenericType.ReadParameter(slot) = value {
                parameters.push(readonly_generic_type(arguments[slot], layouts).or_panic())
            } else if let GenericType.RefCellParameter(core, slot) = value {
                parameters.push(DataType.ReadOptionalCell(ref_cell_instance(declarations, core, arguments[slot]).or_panic()))
            } else if let GenericType.FormatMessage(product) = value {
                format_parameters.push(parameters.len())
                let slot = parameters.len()
                parameters.push(DataType.RegionProduct(product, SliceBacking.Parameter(slot)))
            } else if let present((origin, slot)) = dependent_product_parts(value) {
                parameters.push(DataType.Product(dependent_product_instance(declarations, origin, arguments[slot]).or_panic()))
            } else { parameters.push(substitute(value, arguments, layouts).or_panic()) }
        }
        Function(header.declaration, header.body, result, take parameters, false, 0usize,
            header.inline_hint, header.unsafe_call, false, none, error, none, result_source, take format_parameters)
    }
    let index = declarations[owner].functions.len()
    declarations[owner].parameter_owners.push(declaration)
    declarations[owner].functions.push(take function)
    let _ = instances.insert(take key, FunctionId(owner, index))
    pending.push_back(DefinitionWork(FunctionId(owner, index), take explicit))
    FunctionId(owner, index)
}

pub fn check_modules(read sources: List<SourceModule>, read mounts: List<Map<List<u8>, usize>>,
    executable: bool, read libraries: Map<List<u8>, usize> = Map<List<u8>, usize>()): List<CheckedModule> throws CheckError {
    if sources.is_empty() { throw unsupported(Span(0, 0, 0)) }
    let (scopes, constant_items) = try collect_scopes(sources, mounts, libraries, false)
    var declarations = take scopes
    var applications = try collect_product_applications(sources, mut declarations, mounts, libraries, constant_items)
    collect_callable_types(sources, mut declarations, mounts, libraries)
    var product_states = try layout_products(sources, mut declarations, mounts, libraries)
    try resolve_signatures(sources, mut declarations, product_states, mounts, libraries)
    try resolve_defaults(sources, mut declarations)
    try check_foreign_symbols(sources, declarations)
    for owner in 0usize..sources.len() {
        let scope = read declarations[owner]
        for index in 0usize..scope.function_headers.len() {
            let header = read scope.function_headers[index]
            if let present(signature) = header.generics.as_view() {
                let arguments = List<GenericArgument>()
                let context = Context(source_file(sources, owner), read sources, FunctionId(owner, index), read declarations,
                    read product_states, read constant_items, read mounts[sources[owner].package_index], read mounts, read libraries,
                    arguments.as_slice(), read applications.tuples)
                try check_generic_body(context, header, signature, scope.parameters[index])
            }
        }
    }
    var entry: usize? = none
    if executable {
        let parsed = read source_file(sources, 0).syntax
        let present(main) = declarations[0].names.get(b"main".to_vec()) else {
            let root = try root_node(parsed)
            throw CheckError(CheckPhase.Name, Span(root.span.source, 0, 0), "missing entry function 'main'")
        }
        let present(index) = declarations[0].definition_ids[*main] else {
            throw CheckError(CheckPhase.Type, node(parsed, declarations[0].function_headers[*main].declaration).span,
                "entry function cannot be generic")
        }
        let function = read declarations[0].functions[index]
        if function.error.is_present() {
            throw CheckError(CheckPhase.Effects, node(parsed, function.declaration).span,
                "entry function cannot expose an unhandled typed failure")
        }
        if !function.result.is_scalar(Scalar.I32) || !function.parameters.is_empty() {
            throw CheckError(CheckPhase.Type, node(parsed, function.declaration).span, "entry function must have no parameters and return i32")
        }
        entry = present(index)
    }
    let no_type_arguments = List<GenericArgument>()
    var initializers = with_capacity<BodyFacts>(constant_items.len())
    for constant in constant_items.as_slice() {
        if constant.elements.is_present() || (if let ConstantType.StaticAtomic(_, _) | ConstantType.StaticOptionalCell(_, _) | ConstantType.StaticProduct(_, _) | ConstantType.Deferred(_) = constant.ty { true } else { false }) {
            initializers.push(BodyFacts(0usize, List<Expression?>(), Map<u32, MutArgument>(), Set<usize>(), Set<usize>(), Set<(bool, usize)>()))
            continue
        }
        let owner = constant.module_index
        if let ConstantType.StaticText(id) = constant.ty {
            let annotation = node(source_file(sources, owner).syntax, id)
            let ty = try signature_type(sources, declarations, product_states, mounts[sources[owner].package_index],
                libraries, owner, annotation, true, true)
            if !ty.is(DataType.StaticText) { throw unsupported(annotation.span) }
        }
        let context = Context(source_file(sources, owner), read sources, FunctionId(owner, 0usize), read declarations,
            read product_states, read constant_items, read mounts[sources[owner].package_index], read mounts, read libraries,
            no_type_arguments.as_slice(), read applications.tuples)
        let checked = capture check_body(context, constant.initializer, constant.ty.value_type(), true, false)
        let definition = match take checked {
            success(definition) => take definition,
            failure(error) => {
                if let ConstantType.StaticScalar(_, _) = constant.ty, let CheckPhase.Feature = error.phase,
                    error.message == "unsupported expression in native required constant" {
                    throw CheckError(CheckPhase.Constant, error.span, "static initializer requires a validated constant expression")
                }
                throw error
            }
        }
        let CheckedDefinition.Body(facts, _, _) = take definition else {
            throw unsupported(node(context.source.syntax, constant.initializer).span)
        }
        initializers.push(take facts)
    }
    var pending = vec_deque.new<DefinitionWork>()
    var instances = Map<(usize, bool, usize, List<(usize, usize, usize)>), FunctionId>()
    var bodies = with_capacity<List<BodyFacts>>(sources.len())
    var counts = with_capacity<List<usize>>(sources.len())
    for owner in 0usize..sources.len() {
        let count = declarations[owner].functions.len()
        for index in 0usize..count {
            pending.push_back(DefinitionWork(FunctionId(owner, index), List<GenericArgument>()))
        }
        bodies.push(with_capacity<BodyFacts>(count))
        counts.push(with_capacity<usize>(count))
    }
    while !pending.is_empty() {
        let work = pending.pop_front().or_panic()
        let id = work.id
        let arguments = take work.arguments
        let owner = id.module_index
        let checked = {
            let function = read declarations[owner].functions[id.index]
            if function.is_c_import() {
                CheckedDefinition.Body(
                    BodyFacts(0usize, List<Expression?>(), Map<u32, MutArgument>(), Set<usize>(), Set<usize>(), Set<(bool, usize)>()),
                    0usize, List<Specialization>())
            } else {
                let context = Context(source_file(sources, owner), read sources, id, read declarations,
                    read product_states, read constant_items, read mounts[sources[owner].package_index], read mounts, read libraries,
                    arguments.as_slice(), read applications.tuples)
                let expected = if function.result_source.is_none(), let DataType.ProductPlace(_) = function.result {
                    ValueType.Concrete(Scalar.Unit)
                } else { ValueType.from_result(function.result) }
                try check_body(context, function.body, expected, false, function.unsafe_call)
            }
        }
        let (facts, count, requests) = match take checked {
            CheckedDefinition.Body(facts, count, requests) => (take facts, count, take requests),
            CheckedDefinition.Product(request) => {
                match take request {
                    ProductDemand.Binary(request) =>
                        try materialize_binary_product(sources, mut declarations, mut product_states, mounts, libraries, mut applications, request),
                    ProductDemand.RefCell(core, payload, span) =>
                        try materialize_ref_cell(sources, mut declarations, mut product_states, mounts, libraries, core, payload, span),
                    ProductDemand.Tuple(owner, annotation, components) =>
                        try materialize_tuple(sources, mut declarations, mut product_states, mounts, libraries,
                            mut applications, owner, annotation, components.as_slice())
                }
                pending.push_front(DefinitionWork(id, take arguments))
                continue
            },
            CheckedDefinition.Closure(request) => {
                let index = declarations[owner].functions.len()
                let parameter_owner = declarations[owner].parameters.len()
                declarations[owner].parameter_owners.push(parameter_owner)
                declarations[owner].parameters.push(Map<List<u8>, usize>())
                declarations[owner].functions.push(Function(request.expression, request.body, request.result, List<DataType>(),
                    false, 0usize, InlineHint.Default, false, false, none, none, none, none, List<usize>()))
                let key = (id.index, request.expression.index)
                let _ = declarations[owner].closure_bodies.insert(key, FunctionId(owner, index))
                pending.push_back(DefinitionWork(FunctionId(owner, index), List<GenericArgument>()))
                pending.push_front(DefinitionWork(id, take arguments))
                continue
            }
        }
        var facts = take facts
        for request in take requests {
            let call = request.call
            let effect = request.effect
            let target = intern_specialization(take request, product_states, mut declarations, mut instances, mut pending)
            let binding = match effect {
                SpecializedEffect.Plain => Binding.Function(target),
                SpecializedEffect.ConsumingReceiver => Binding.ValueReceiverCall(target),
                SpecializedEffect.Propagate(error) => Binding.ThrowingCall(target, error, false),
                SpecializedEffect.Capture(outcome) => Binding.CaptureCall(target, outcome, false)
            }
            facts.set_call(call, binding)
        }
        bodies[owner].push(take facts)
        counts[owner].push(count)
    }
    let values = try constants.evaluate(sources, constant_items, initializers)
    var constant_arrays = List<CheckedConstantArray>()
    var statics = List<(mettle_types.StaticInitializer, Span)>()
    for index in 0usize..constant_items.len() {
        let constant = constant_items[index]
        if let ConstantType.StaticScalar(scalar, _) = constant.ty {
            let span = node(source_file(sources, constant.module_index).syntax, constant.initializer).span
            let present(constants.Value.Bits(bits)) = values[index] else { throw unsupported(span) }
            statics.push((mettle_types.StaticInitializer.Scalar(scalar, bits), span))
        }
        if let ConstantType.StaticAtomic(scalar, _) = constant.ty {
            let owner = constant.module_index
            let context = Context(source_file(sources, owner), read sources, FunctionId(owner, 0usize), read declarations,
                read product_states, read constant_items, read mounts[sources[owner].package_index], read mounts, read libraries,
                no_type_arguments.as_slice(), read applications.tuples)
            try atomic_null_initializer(context, constant.initializer, scalar)
            statics.push((mettle_types.StaticInitializer.AtomicNull(scalar), node(context.source.syntax, constant.initializer).span))
        }
        if let ConstantType.StaticOptionalCell(annotation, _) = constant.ty {
            let owner = constant.module_index
            let context = Context(source_file(sources, owner), read sources, FunctionId(owner, 0usize), read declarations,
                read product_states, read constant_items, read mounts[sources[owner].package_index], read mounts, read libraries,
                no_type_arguments.as_slice(), read applications.tuples)
            let payload = try cell_payload(context, owner, annotation)
            try empty_cell_initializer(context, constant.initializer)
            statics.push((mettle_types.StaticInitializer.EmptyOptionalCell(payload), node(context.source.syntax, constant.initializer).span))
        }
        if let present(array) = constant.elements {
            var elements = with_capacity<u128>(array.count)
            for position in array.start..array.start + array.count {
                let present(value) = values[position] else { panic("missing evaluated array element") }
                let constants.Value.Bits(bits) = value else {
                    let syntax = read source_file(sources, constant.module_index).syntax
                    throw unsupported(node(syntax, constant_items[position].initializer).span)
                }
                elements.push(bits)
            }
            let span = node(source_file(sources, constant.module_index).syntax, constant.initializer).span
            constant_arrays.push(CheckedConstantArray(index, constant.ty.scalar(), take elements, span, array.static_storage))
        }
    }
    bodies.reverse()
    product_states.reverse()
    var result = List<CheckedModule>()
    for scope in take declarations {
        let locals = read counts[result.len()]
        var scope_bodies = bodies.pop().or_panic()
        if !values.is_empty() {
            for index in 0usize..scope_bodies.len() {
                scope_bodies[index].resolve_constants(values)
            }
        }
        var functions = take scope.functions
        for index in 0usize..functions.len() { functions[index].local_count = locals[index] }
        var states = product_states.pop().or_panic()
        states.reverse()
        var products = List<Product>()
        for header in take scope.products {
            let state = states.pop().or_panic()
            products.push(Product(header.declaration, take header.name, take state.fields, state.layout,
                header.c_layout, header.copyable, header.visibility.exported(), state.value_eligible, state.read_eligible,
                state.region_field, !header.parameters.is_empty(), header.destructor_function))
        }
        let arrays = if result.is_empty() {
            core.mem.replace(mut constant_arrays, List<CheckedConstantArray>())
        } else { List<CheckedConstantArray>() }
        let storage = if result.is_empty() {
            core.mem.replace(mut statics, List<(mettle_types.StaticInitializer, Span)>())
        } else { List<(mettle_types.StaticInitializer, Span)>() }
        result.push(CheckedModule(take arrays, take storage, take scope.callables, take functions, take products, take scope.enumerations,
            take scope_bodies, if result.is_empty() { entry } else { none }))
    }
    result
}

fn check_test_source(read source: [u8]): (Parsed, CheckedModule) throws CheckError {
    let parsed = mettle_syntax.parse(source, 0u32)
    let items = try active_items(source, parsed, List<String>())
    var sources = List<SourceModule>()
    sources.push(SourceModule(present(SourceFile(source.to_vec(), take parsed, List<(u32, usize)>())),
        0usize, Map<List<u8>, ModuleLink>(), 0usize, none, take items))
    var mounts = List<Map<List<u8>, usize>>()
    mounts.push(Map<List<u8>, usize>())
    var checked = try check_modules(sources, mounts, false)
    let input = sources.pop().or_panic()
    let content = (take input.content).or_panic()
    (take content.syntax, checked.pop().or_panic())
}

@test
fn sourced_optional_cell_parameter(): Unit {
    let prefix = """
        type State { count: i32 }
        static SLOT: core.cell.UnsafeCell<State?> = core.cell.UnsafeCell.new(none)
        fn state(read cell: core.cell.UnsafeCell<State?>, read other: core.cell.UnsafeCell<State?>): read State from cell {
        """
    let suffix = """
                present(payload) => read payload,
                none => core.intrinsics.abort()
            }
        }
        fn main(): i32 {
            unsafe { *SLOT.get() = present(State(42i32)) }
            state(SLOT, SLOT).count
        }
        """
    for form in [(false, true), (true, true), (false, false)] {
        let (explicit_return, valid) = form
        let spelling = if valid { "cell" } else { "other" }
        var bytes = prefix.as_bytes().to_vec()
        if explicit_return { bytes.extend_from_slice(b"return ") }
        bytes.extend_from_slice(b"match unsafe { read *")
        bytes.extend_from_slice(spelling.as_bytes())
        bytes.extend_from_slice(b".get() } {\n")
        bytes.extend_from_slice(suffix.as_bytes())
        let parsed = mettle_syntax.parse(bytes.as_slice(), 0u32)
        let items = (capture active_items(bytes.as_slice(), parsed, List<String>())).or_panic()
        var sources = List<SourceModule>()
        sources.push(SourceModule(present(SourceFile(take bytes, take parsed, List<(u32, usize)>())),
            0usize, Map<List<u8>, ModuleLink>(), 0usize, none, take items))
        sources.push(SourceModule(present(SourceFile(List<u8>(), mettle_syntax.parse(b"", 1u32), List<(u32, usize)>())),
            1usize, Map<List<u8>, ModuleLink>(), 1usize, none, List<ActiveItem>()))
        var mounts = List<Map<List<u8>, usize>>()
        mounts.push(Map<List<u8>, usize>())
        mounts.push(Map<List<u8>, usize>())
        var libraries = Map<List<u8>, usize>()
        let _ = libraries.insert(b"core".to_vec(), 1usize)
        let result = take capture check_modules(sources, mounts, true, libraries)
        if valid {
            let _ = (take result).or_panic()
        } else {
            let failure(error) = take result else { panic("accepted a payload from the wrong cell") }
            let CheckPhase.Region = error.phase else { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
            assert(error.message == "returned cell payload must come from the declared input source", "wrong cell provenance diagnostic")
        }
    }
}

@test
fn harness_collects_active_package_entries(): Unit {
    var entry = b"module nested\nfn main(): i32 { 0 }\n".to_vec()
    let cutoff = entry.len() as u32
    entry.extend_from_slice(b"fn main(): i32 { nested.deep.exercise(); 42 }")
    let nested = b"module deep"
    let deep = b"@cfg(feature = \"disabled\")\n@test\nfn excluded(): Unit {}\n@test\n@ignore(\"slow\")\n@should_panic(\"expected\")\nfn exercise(): Unit {}\n@bench\nfn sample(): i32 { 42 }"
    let parsed = mettle_syntax.parse(entry.as_slice(), 0u32)
    let nested_parsed = mettle_syntax.parse(nested, 1u32)
    let deep_parsed = mettle_syntax.parse(deep, 2u32)
    let items = (capture active_items(entry.as_slice(), parsed, List<String>())).or_panic()
    let nested_items = (capture active_items(nested, nested_parsed, List<String>())).or_panic()
    let deep_items = (capture active_items(deep, deep_parsed, List<String>())).or_panic()
    var links = Map<List<u8>, ModuleLink>()
    let _ = links.insert(b"nested".to_vec(), ModuleLink(1usize, ModuleVisibility.Private))
    var nested_links = Map<List<u8>, ModuleLink>()
    let _ = nested_links.insert(b"deep".to_vec(), ModuleLink(2usize, ModuleVisibility.Private))
    var sources = List<SourceModule>()
    sources.push(SourceModule(present(SourceFile(take entry, take parsed, List<(u32, usize)>())),
        0usize, take links, 0usize, none, take items))
    sources.push(SourceModule(present(SourceFile(nested.to_vec(), take nested_parsed, List<(u32, usize)>())),
        1usize, take nested_links, 0usize, present(0usize), take nested_items))
    sources.push(SourceModule(present(SourceFile(deep.to_vec(), take deep_parsed, List<(u32, usize)>())),
        2usize, Map<List<u8>, ModuleLink>(), 0usize, present(1usize), take deep_items))
    let tests = (capture prepare_test_functions(mut sources, 0usize, present(cutoff))).or_panic()
    assert(tests.len() == 2usize, "inactive test was collected")
    let test = read tests[0usize]
    assert(test.path.len() == 3usize && test.path[0usize].as_slice() == b"nested" && test.path[1usize].as_slice() == b"deep" &&
        test.path[2usize].as_slice() == b"exercise" &&
        !test.bench && test.ignored && test.should_panic && test.ignore_reason.as_slice() == b"slow" &&
        test.panic_message.as_slice() == b"expected" && tests[1usize].bench, "harness metadata does not match the active declarations")
    var mounts = List<Map<List<u8>, usize>>()
    mounts.push(Map<List<u8>, usize>())
    let _ = (capture check_modules(sources, mounts, true)).or_panic()
}

@test
fn black_box_preserves_type_and_consumes_places(): Unit {
    let result = take capture check_test_source(
        b"type Owner { value: i32 }\ncopy type Fault { code: i32 }\nfn scalar(): u8 { core.hint.black_box<u8>(7u8) }\nfn move(take owner: Owner): Unit { let _ = core.hint.black_box(take owner) }\nfn attempt(): u8 throws Fault { 7u8 }\nfn roundtrip(): u8 { core.hint.black_box(()); match core.hint.black_box(capture attempt()) { success(value) => value, failure(_) => 0u8 } }"
    )
    let (_, checked) = match take result {
        success(value) => take value,
        failure(error) => core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}")
    }
    let scalar_body = read checked.bodies[0usize]
    let owner_body = read checked.bodies[1usize]
    var scalar = false
    var owned = false
    for expression in scalar_body.expressions.as_slice() {
        if let present(fact) = expression, let present(Binding.BlackBox(operand)) = fact.binding {
            let present(input) = scalar_body.expression(operand) else { panic("missing black_box operand") }
            scalar = if let present(Scalar.U8) = fact.scalar, let present(Scalar.U8) = input.scalar { true } else { false }
        }
    }
    for expression in owner_body.expressions.as_slice() {
        if let present(fact) = expression, let present(Binding.BlackBox(operand)) = fact.binding {
            let present(input) = owner_body.expression(operand) else { panic("missing black_box operand") }
            if let present(Binding.TakeOwned(parameter, slot)) = input.binding,
                let present(result) = fact.product, let present(source) = input.product {
                owned = parameter && slot == 0usize && result.is(source)
            }
        }
    }
    assert(scalar && owned, "black_box must retain the operand type and consume owned storage")
    let failure(error) = take capture check_test_source(
        b"type Owner { value: i32 }\nfn borrowed(read owner: Owner): Unit { let _ = core.hint.black_box(take owner) }"
    ) else { panic("black_box consumed borrowed storage") }
    let CheckPhase.Ownership = error.phase else { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
}

@test
fn generic_consuming_direct_callback(): Unit {
    let accepted = b"fn once<F: take fn(): i32>(take operation: F): i32 { operation() }\nfn answer(): i32 { 42 }\nfn run(): i32 { once(answer) + once(take fn(): i32 { 7 }) }"
    let _ = (capture check_test_source(accepted)).or_panic()
    let rejected = b"fn twice<F: take fn(): i32>(take operation: F): i32 { operation() + operation() }\nfn answer(): i32 { 42 }\nfn run(): i32 { twice(answer) }"
    let failure(error) = take capture check_test_source(rejected) else { panic("accepted repeated invocation of a consuming callable") }
    let CheckPhase.Ownership = error.phase else { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
    assert(error.message == "consuming callable may have been moved", "wrong consumed callable diagnostic")
}

@test
fn generic_scoped_capture(): Unit {
    let prefix = """
        copy type Value { code: i32 }
        copy type Error { code: i32 }
        fn choose(flag: bool): Value throws Error {
            if flag { Value(42) } else { throw Error(7) }
        }
        fn plain(flag: bool): bool { flag }
        """
    let cases = [
        ("\nfn checked<T>(flag: bool): Value { let result = capture choose(flag); match take result { success(value) => { let flag = value; flag }, failure(_) => Value(7) } }\nfn call(): Value { checked<bool>(true) }", ""),
        ("\nfn checked<T>(flag: bool): Value { let result = capture choose(flag); match take result { success(value) => value, failure(error) => error } }",
            "expression does not match the generic signature"),
        ("\nfn checked<T>(flag: bool): bool { if flag { let hidden = flag; hidden } else { flag }; hidden }",
            "unresolved value in generic function"),
        ("\nfn checked<T>(flag: bool): bool { let result = capture plain(flag); flag }",
            "try/capture requires a typed throwing expression")
    ]
    for (suffix, message) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted an invalid generic block") }
            assert(error.message == message, "unexpected scoped capture diagnostic")
        }
    }
}

@test
fn generic_direct_application_capture(): Unit {
    let prefix = """
        copy type Value { flag: bool }
        copy type Error { flag: bool }
        fn value<T>(flag: bool): Value { Value(flag) }
        fn select<T, E>(take yes: T, take no: E, flag: bool): T throws E {
            if flag { take yes } else { throw take no }
        }
        """
    let cases = [
        ("\nfn invoke<A, B>(flag: bool): Value throws Error { let result = capture select<Value, Error>(value<u8>(flag), Error(flag), flag); match take result { success(yes) => yes, failure(no) => throw no } }\nfn call(): Value throws Error { try invoke<bool, u8>(true) }", ""),
        ("\nfn invoke<E, T>(take yes: T, take no: E, flag: bool): T throws E { let result = capture select<T, E>(take yes, take no, flag); match take result { success(out) => take out, failure(problem) => throw take problem } }", ""),
        ("\nfn invoke<E, T>(take yes: T, take no: E, flag: bool): T throws T { let result = capture select<T, E>(take yes, take no, flag); match take result { success(out) => take out, failure(problem) => throw take problem } }",
            "expression does not match the generic signature"),
        ("\nfn wrong(flag: bool): Value throws Error { try select<Value, Error>(Error(flag), Error(flag), flag) }",
            "argument does not match the parameter type"),
        ("\nfn invoke<T: unsized>(flag: bool): Value { value<T>(flag) }", "generic type argument must be sized"),
        ("\nfn invoke(): Value { value<u32?>(true) }", ""),
        ("\nfn invoke(): Value { value<[u8]?>(true) }", "Optional payload requires a sized type"),
        ("\nfn invoke<T>(flag: bool): Value { let result = capture value<T>(flag); Value(flag) }",
            "try/capture requires a typed throwing expression")
    ]
    for (suffix, message) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted an invalid generic application") }
            assert(error.message == message, "unexpected generic application diagnostic")
        }
    }
}

fn check_unwind_marker_test(read source: [u8]): Unit throws CheckError {
    let files = [source.to_vec(), b"pub module marker\n".to_vec(),
        b"pub interface UnwindSafe {}\npub interface RefUnwindSafe {}\n".to_vec()]
    var sources = List<SourceModule>()
    for index in 0usize..files.len() {
        let bytes = files[index].as_slice()
        let parsed = mettle_syntax.parse(bytes, index as u32)
        let items = try active_items(bytes, parsed, List<String>())
        var modules = Map<List<u8>, ModuleLink>()
        if index == 1usize {
            let _ = modules.insert(b"marker".to_vec(), ModuleLink(2usize, ModuleVisibility.Public))
        }
        sources.push(SourceModule(present(SourceFile(bytes.to_vec(), take parsed, List<(u32, usize)>())),
            index, take modules, if index == 0usize { 0usize } else { 1usize },
            if index == 2usize { present(1usize) } else { none }, take items))
    }
    let mounts = alloc.vec.from_array([Map<List<u8>, usize>(), Map<List<u8>, usize>()])
    var libraries = Map<List<u8>, usize>()
    let _ = libraries.insert(b"core".to_vec(), 1usize)
    let _ = try check_modules(sources, mounts, false, libraries)
}

@test
fn structural_unwind_marker_denials(): Unit {
    let prefix = """
        type Leaf { value: i32 }
        type Outer { leaf: Leaf }
        fn unwind<T: core.marker.UnwindSafe>(): bool { true }
        fn ref_unwind<T: core.marker.RefUnwindSafe>(): bool { true }
        """
    let calls = "\nfn run(): bool { unwind<Outer>() && ref_unwind<Outer>() }"
    var positive = prefix.as_bytes().to_vec()
    positive.extend_from_slice(calls.as_bytes())
    let accepted = take capture check_unwind_marker_test(positive.as_slice())
    if let failure(error) = take accepted { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }

    for (declaration, message) in [
        ("\nextend Leaf not core.marker.UnwindSafe;\n", "unsatisfied interface bound 'core.marker.UnwindSafe'"),
        ("\nextend Leaf not core.marker.RefUnwindSafe;\n", "unsatisfied interface bound 'core.marker.RefUnwindSafe'")
    ] {
        var denied_source = positive.as_slice().to_vec()
        denied_source.extend_from_slice(declaration.as_bytes())
        let failure(denied) = take capture check_unwind_marker_test(denied_source.as_slice()) else {
            panic("nested unwind opt-out was ignored")
        }
        assert(denied.message == message, "the wrong canonical marker was denied")
    }

    let lookalike = """
        type Wrapper<T> { inner: T }
        interface UnwindSafe {
            take fn wrap(): Wrapper<Self> where Self: Sized { Wrapper(self) }
        }
        extend i32 not UnwindSafe;
        """
    let failure(error) = take capture check_unwind_marker_test(lookalike.as_bytes()) else {
        panic("a local interface was treated as a structural marker")
    }
    let CheckPhase.Feature = error.phase else { panic("expected a feature diagnostic for a negative lookalike") }
    let start = error.span.begin as usize
    assert(read lookalike.as_bytes()[start..start + 6usize] == b"extend",
        "a negative lookalike was used to materialize a consuming witness")
}

@test
fn unsafe_generic_call_policy(): Unit {
    let prefix = """
        copy type Global {}
        unsafe const fn forward<A>(a: ptr<mut A>): ptr<mut A> { a }
        """
    let cases = [
        ("""
        const fn relay<A>(a: ptr<mut A>): ptr<mut A> { unsafe { forward<A>(a) } }
        unsafe const fn inherited<A>(a: ptr<mut A>): ptr<mut A> { forward<A>(a) }
        fn run(a: ptr<mut Global>): ptr<mut Global> { unsafe { inherited<Global>(relay<Global>(a)) } }
        """, true),
        ("\nfn run(a: ptr<mut Global>): ptr<mut Global> { forward<Global>(a) }", false),
        ("\nconst fn uncalled<A>(flag: bool, a: ptr<mut A>): ptr<mut A> { if unsafe { flag } { forward<A>(a) } else { a } }", false)
    ]
    for (suffix, accepted) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if accepted {
            let (_, checked) = match take result {
                success(value) => take value,
                failure(error) => { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
            }
            var unsafe_count = 0usize
            for function in checked.functions.as_slice() {
                if function.unsafe_call { unsafe_count += 1usize }
            }
            assert(unsafe_count == 2usize, "unsafe specializations must preserve their contracts")
        } else {
            let failure(error) = take result else { panic("accepted an unguarded unsafe generic call") }
            let CheckPhase.Unsafe = error.phase else { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
        }
    }
}

@test
fn dependent_pointer_specialization(): Unit {
    let prefix = """
        copy type Layout { size: usize }
        copy type Global {}
        copy type Other {}
        const fn forward<A>(p: ptr<mut u8>, layout: Layout, a: ptr<mut A>): ptr<mut A> { a }
        const fn relay<A>(p: ptr<mut u8>, layout: Layout, a: ptr<mut A>): ptr<mut A> { forward<A>(p, layout, a) }
        """
    let cases = [
        ("\nfn run(p: ptr<mut u8>, l: Layout, a: ptr<mut Global>): ptr<mut Global> { relay<Global>(p, l, a) }", true),
        ("\nfn run(p: ptr<mut u8>, l: Layout, a: ptr<mut Other>): ptr<mut Global> { relay<Global>(p, l, a) }", false),
        ("\nfn run(p: ptr<mut u8>, l: Layout, a: ptr<read Global>): ptr<mut Global> { relay<Global>(p, l, a) }", false)
    ]
    for (suffix, accepted) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if accepted {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted a pointer with the wrong pointee or access") }
            assert(error.message == "argument does not match the parameter type", "unexpected pointer mismatch diagnostic")
        }
    }
}

@test
fn dependent_copy_pointer_product_identity(): Unit {
    let source = b"copy type Handle<T: unsized> { pointer: ptr<mut T> }\ncopy type Other<T: unsized> { pointer: ptr<mut T> }\nfn forward<T: unsized>(p: Handle<T>): Handle<T> { p }\nfn reject(p: Other<[u8]>): Handle<[u8]> { forward<[u8]>(p) }"
    let failure(error) = take capture check_test_source(source) else { panic("accepted a different nominal pointer wrapper") }
    assert(error.message == "argument does not match the parameter type", "wrong nominal wrapper diagnostic")
}

@test
fn dependent_byte_slice_pointer_access(): Unit {
    let mismatch = b"fn forward<T: unsized>(p: ptr<mut T>): ptr<mut T> { p }\nfn run(p: ptr<read [u8]>): ptr<mut [u8]> { forward<[u8]>(p) }"
    let failure(error) = take capture check_test_source(mismatch) else { panic("accepted a read pointer as mutable") }
    let CheckPhase.Type = error.phase else { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
    let safe_read = b"fn run(p: ptr<mut [u8]>): usize { (read *p).len() }"
    let failure(error) = take capture check_test_source(safe_read) else { panic("allowed safe raw-pointer dereference") }
    let CheckPhase.Unsafe = error.phase else { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
}

fn check_alias_test_modules(read entry: [u8], read origin: [u8]): List<CheckedModule> throws CheckError {
    let entry_syntax = mettle_syntax.parse(entry, 0u32)
    let origin_syntax = mettle_syntax.parse(origin, 1u32)
    let entry_items = try active_items(entry, entry_syntax, List<String>())
    let origin_items = try active_items(origin, origin_syntax, List<String>())
    var modules = Map<List<u8>, ModuleLink>()
    let _ = modules.insert(b"origin".to_vec(), ModuleLink(1usize, ModuleVisibility.Private))
    var sources = List<SourceModule>()
    sources.push(SourceModule(present(SourceFile(entry.to_vec(), take entry_syntax, List<(u32, usize)>())),
        0usize, take modules, 0usize, none, take entry_items))
    sources.push(SourceModule(present(SourceFile(origin.to_vec(), take origin_syntax, List<(u32, usize)>())),
        1usize, Map<List<u8>, ModuleLink>(), 0usize, present(0usize), take origin_items))
    var mounts = List<Map<List<u8>, usize>>()
    mounts.push(Map<List<u8>, usize>())
    try check_modules(sources, mounts, false)
}

@test
fn transparent_scalar_tuple_aliases(): Unit {
    let entry = b"module origin\nimport origin.Pair as PublicPair\nalias Element = u8\nalias Same = (i32, Element)\nalias Swapped = (Element, i32)\ncopy type Holder { first: Same; second: Swapped }\nfn pass(x: PublicPair): Same { x }\nfn borrow(read x: PublicPair): Unit {}"
    let origin = b"alias Element = i32\npub alias Pair = (Element, u8)"
    let checked = (capture check_alias_test_modules(entry, origin)).or_panic()
    let entry = read checked[0usize]
    let holder = read entry.products[0usize]
    let FieldType.Product(first) = holder.fields[0usize].field_type else { panic("expected scalar tuple field") }
    let FieldType.Product(swapped) = holder.fields[1usize].field_type else { panic("expected reordered tuple field") }
    let DataType.Product(result) = entry.functions[0usize].result else { panic("expected scalar tuple result") }
    let DataType.ReadProductPlace(parameter) = entry.functions[1usize].parameters[0usize] else { panic("expected borrowed tuple") }
    assert(first.is(result) && first.is(parameter) && !first.is(swapped), "tuple identity must depend on ordered resolved types")
    let tuple = read checked[first.module_index].products[first.index]
    let reordered = read checked[swapped.module_index].products[swapped.index]
    let present(layout) = tuple.layout else { panic("expected a scalar tuple layout") }
    assert(layout.size == 8u64 && layout.alignment == 4u64 && tuple.copyable &&
        tuple.fields[1usize].offset == 4u64 && reordered.fields[1usize].offset == 4u64,
        "scalar tuple storage must use the component layouts")
}

@test
fn unused_type_alias_errors(): Unit {
    let failure(cycle) = take capture check_test_source(b"alias First = (i32, Second)\nalias Second = First") else {
        panic("accepted an unused alias cycle")
    }
    let CheckPhase.Type = cycle.phase else { panic("alias cycle must be a type error") }
    assert(cycle.span.begin == 0u32 && cycle.message == "cyclic type alias has no concrete target", "wrong alias cycle diagnostic")
    let failure(missing) = take capture check_test_source(b"alias Unused = (bool, Missing)") else {
        panic("accepted an unused unresolved alias")
    }
    let CheckPhase.Name = missing.phase else { panic("unresolved alias target must be a name error") }
    assert(missing.span.begin == 22u32 && missing.message == "unresolved type alias target", "wrong alias target diagnostic")
    let source = b"alias Key = (bool, usize, usize, [u32])"
    let failure(application) = take capture check_test_source(source) else { panic("accepted an unchecked tuple component") }
    let CheckPhase.Feature = application.phase else { panic("unimplemented alias target must be a feature error") }
    assert(read source[application.span.begin as usize..application.span.end as usize] == b"[u32]",
        "must reject the unsupported component rather than the alias declaration")
}

@test
fn scoped_byte_slice_access_and_overlap(): Unit {
    let prefix = b"fn mutate(mut buf: [u8]): Unit { buf[0] = 7u8 }\nfn inspect(read buf: [u8]): u8 { buf[0] }\nfn mixed(mut first: [u8], read second: [u8]): Unit {}\n"
    let cases = [
        ("fn run(): Unit { let buf = [0u8; 1]; mutate(mut buf) }", "mut view requires a mutable place"),
        ("fn run(mut buf: [u8]): Unit { mutate(read buf) }", "mut view requires a mutable place"),
        ("fn run(read buf: [u8]): Unit { buf[0] = 7u8 }", "cannot write through a read slice"),
        ("fn run(mut buf: [u8]): Unit { let another = buf }", "mutable byte slice requires a scoped reborrow"),
        ("fn run(mut buf: [u8]): Unit { mixed(mut buf, read buf) }", "access or storage conflicts with a live exclusive loan"),
        ("fn run(): Unit { var buf = [0u8; 1]; mixed(mut buf, read buf) }", "access or storage conflicts with a live exclusive loan")
    ]
    for (suffix, message) in cases {
        var source = prefix.to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let failure(error) = take capture check_test_source(source.as_slice()) else { panic("accepted an invalid byte-slice access") }
        let CheckPhase.Ownership = error.phase else { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
        assert(error.message == message, "wrong byte-slice ownership diagnostic")
    }
}

@test
fn safe_interface_typed_witness_and_default(): Unit {
    let source = b"copy enum Position { Start(u64), Current(i64) }\ncopy type Fault { code: i32 }\ninterface Seek {\nmut fn seek(pos: Position): u64 throws Fault;\nmut fn position(): u64 throws Fault { try self.seek(Position.Current(0i64)) }\nmut fn rewind(): Unit throws Fault { let _ = try self.seek(Position.Start(0u64)) }\nmut fn relative(offset: i64): Unit throws Fault { let _ = try self.seek(Position.Current(offset)) }\n}\ncopy type File { offset: u64 }\nextend File { mut fn seek(pos: Position): u64 { 0u64 } }\nextend File implements Seek { mut fn seek(pos: Position): u64 throws Fault { self.offset }; mut fn rewind(): Unit throws Fault {} }\nfn run(): i32 { var file = File(42u64); match capture File.(Seek).position(mut file) { success(value) => value as i32, failure(_) => 1 } }"
    let (parsed, checked) = match take capture check_test_source(source) {
        success(value) => take value,
        failure(error) => { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
    }
    var forwarding = 0usize
    for facts in checked.bodies.as_slice() {
        for expression in facts.expressions.as_slice() {
            if let present(fact) = expression, let present(Binding.ThrowingCall(target, _, _)) = fact.binding {
                let called = node(parsed, checked.functions[target.index].body)
                assert(read source[called.span.begin as usize..called.span.end as usize] == b"{ self.offset }",
                    "default must dispatch to the witness, not the inherent method")
                forwarding += 1usize
            }
        }
    }
    assert(forwarding == 2usize, "both omitted defaults must have checked witness calls")
}

@test
fn safe_interface_rejects_bad_contracts_and_unused_defaults(): Unit {
    let cases = [
        ("interface Seek { mut fn rewind(): Unit { self.unknown() } }", "method is not declared by this interface"),
        ("copy type Fault { code: i32 }\ncopy type Other { code: i32 }\ninterface Seek { mut fn seek(): u64 throws Fault; mut fn position(): u64 throws Other { try self.seek() } }",
            "propagated error must match the declared throws type"),
        ("copy type Fault { code: i32 }\ncopy type Other { code: i32 }\ninterface Seek { mut fn seek(): u64 throws Fault; }\ncopy type File {}\nextend File implements Seek { mut fn seek(): u64 throws Other { 42u64 } }",
            "method signature does not match the interface"),
        ("copy type Error { code: i32 }\ninterface Seek { mut fn seek(): u64 throws Error; }\ncopy type File {}\nextend File implements Seek {}",
            "implementation is missing an interface method"),
        ("interface Seek { mut fn seek(): u64 throws Missing; }", "native semantic checking does not support this construct yet")
    ]
    for (source, message) in cases {
        let failure(error) = take capture check_test_source(source.as_bytes()) else { panic("accepted an invalid safe interface") }
        assert(error.message == message, "wrong safe interface diagnostic")
    }
}

@test
fn structural_tuple_does_not_claim_nominal_ownership(): Unit {
    let source = b"alias Key = (i32, bool)\ninterface Marker {}\nextend Key implements Marker {}"
    let failure(error) = take capture check_test_source(source) else { panic("accepted a nominal tuple implementation") }
    let CheckPhase.Feature = error.phase else { panic("tuple implementation must remain unsupported") }
    assert(read source[error.span.begin as usize..error.span.end as usize] == b"Key",
        "must reject the structural tuple implementation target")
}

@test
fn aliases_and_applications_share_identity(): Unit {
    let entry = b"module origin\nalias Element = u8\nalias Same = origin.Box<u32, u32>\nalias Outer = origin.Box<origin.Item>\nfn exact(value: origin.Item): Same { value }\nfn nested(value: Outer): origin.Box<Same, u32> { value }"
    let origin = b"alias Element = u32\npub copy type Box<T, U = Element> { first: T; second: U }\npub alias Item = Box<Element>"
    let checked = (capture check_alias_test_modules(entry, origin)).or_panic()
    let nested = read checked[0usize].functions[1usize]
    let DataType.Product(result) = nested.result else { panic("expected nested concrete product") }
    let present(layout) = checked[result.module_index].products[result.index].layout else { panic("expected nested layout") }
    assert(layout.size == 12u64 && layout.alignment == 4u64, "default must resolve in the template's definition scope")

    let failure(error) = take capture check_test_source(
        b"copy type Box<T> { value: T }\nalias Unsigned = Box<u32>\nalias Signed = Box<i32>\nfn wrong(x: Unsigned): Signed { x }") else {
        panic("equal layout must not collapse distinct generic arguments")
    }
    let CheckPhase.Type = error.phase else { panic("expected a type mismatch for distinct specializations") }
}

@test
fn alias_application_dependency_cycles(): Unit {
    let (_, checked) = (capture check_test_source(
        b"type Link<T> { next: ptr<mut Node>; value: T }\nalias Node = Link<u32>\nfn size(): usize { core.mem.size_of<Node>() }")).or_panic()
    let link = read checked.products[1usize]
    let present(layout) = link.layout else { panic("expected recursive pointer layout") }
    let FieldType.ThinPointer(_, Pointee.Product(target)) = link.fields[0usize].field_type else {
        panic("expected a pointer back to the resolved alias")
    }
    assert(target.is(ProductId(0usize, 1usize)) && layout.size == 16u64, "pointer recursion must not re-enter alias expansion")
    let failure(cycle) = take capture check_test_source(b"copy type Box<T> { value: T }\nalias Loop = Box<Loop>") else {
        panic("accepted an alias cycle through a generic argument")
    }
    assert(cycle.message == "cyclic type alias has no concrete target", "wrong alias/application cycle diagnostic")
    let failure(layout_cycle) = take capture check_test_source(b"type Link<T> { next: Node; value: T }\nalias Node = Link<u32>") else {
        panic("accepted recursive by-value layout through an alias")
    }
    assert(layout_cycle.message == "recursive by-value product has no finite layout", "wrong by-value recursion diagnostic")
}

@test
fn aliases_of_owned_tuple_layouts(): Unit {
    let source = b"type Buffer<T> { value: T; drop {} }\nalias Buffer32 = Buffer<u32>\nalias Key = (bool, usize, usize, Buffer32)\nalias Same = (bool, usize, usize, Buffer<u32>)\nfn size(): usize { core.mem.size_of<Key>() + core.mem.size_of<Same>() }"
    let (_, checked) = (capture check_test_source(source)).or_panic()
    assert(checked.products.len() == 3usize, "equivalent application spellings must use one tuple layout")
    let tuple = read checked.products[2usize]
    let present(layout) = tuple.layout else { panic("expected a tuple layout") }
    assert(layout.size == 32u64 && tuple.fields[3usize].offset == 24u64 &&
        !tuple.copyable && !tuple.value_eligible && !tuple.read_eligible,
        "non-Copy tuple needs a layout without gaining value or borrow support")
    let failure(error) = take capture check_test_source(
        b"type Buffer<T> { value: T; drop {} }\nalias Key = (usize, Buffer<u32>)\nfn read_key(read key: Key): Unit {}") else {
        panic("layout-only tuple admitted as a readonly parameter")
    }
    let CheckPhase.Feature = error.phase else { panic("expected a feature boundary for layout-only tuples") }
}

@test
fn nominal_raw_pointer_signatures(): Unit {
    let invalid = b"copy type Bucket<T> { value: T }\nfn wrong(p: ptr<mut Bucket<u8>>): ptr<mut Bucket<i8>> { p }"
    let failure(error) = take capture check_test_source(invalid) else { panic("accepted a different nominal pointee") }
    let CheckPhase.Type = error.phase else { panic("expected nominal pointer type mismatch") }
}

@test
fn mutable_product_places(): Unit {
    let source = b"copy type Pair { left: i32; right: i32 }\ncopy type Outer { pair: Pair }\nfn set(mut a: i32, n: i32, mut b: i32): Unit { a = n; b += 1 }\nfn replace(mut p: Outer): Unit { p = Outer(Pair(40, 0)); p.pair = Pair(40, 0); p.pair.left += 1; set(mut p.pair.left, p.pair.right + 40, (p.pair).right); p.pair.right += 1 }\nfn main(): i32 { var p = Outer(Pair(0, 0)); p.pair.left = 1; replace(mut p); p.pair.left + p.pair.right }"
    let (parsed, checked) = (capture check_test_source(source)).or_panic()
    let replace = read checked.bodies[1usize]
    let main = read checked.bodies[2usize]
    assert(main.local_is_addressed(0usize), "product mutation must use addressable storage")
    let DataType.ProductPlace(product) = checked.functions[1usize].parameters[0usize] else { panic("expected a product place parameter") }
    assert(product.index == 1usize, "mut parameter lost its nominal product")
    var projected = 0usize
    for position in replace.first..(replace.first + replace.expressions.len()) {
        let id = NodeId(position as u32)
        if let present(MutArgument.Projected(field)) = replace.mutable_argument(id) {
            assert(parsed.nodes[field.index as usize].kind.is(NodeKind.Field), "loan must reference the terminal field")
            let present(fact) = replace.expression(field) else { panic("missing projected place") }
            let present(Binding.ProjectPlace(owner, member)) = fact.binding else { panic("not a storage projection") }
            let present(scalar) = fact.scalar else { panic("expected a scalar field") }
            assert(owner.index == 0usize && member == projected && scalar.is(Scalar.I32),
                "wrong nominal field in projected loan")
            projected += 1usize
        }
    }
    assert(projected == 2usize, "expected both sibling field loans")
}

@test
fn mutable_product_loan_conflicts(): Unit {
    let cases = [
        ("fn main(): Unit { var p = Outer(Pair(0, 0)); mix(mut p.pair.left, mut p.pair.left) }",
            CheckPhase.Ownership, "access or storage conflicts with a live exclusive loan"),
        ("fn main(): Unit { var p = Outer(Pair(0, 0)); read_pair(mut p.pair.left, p.pair) }",
            CheckPhase.Ownership, "access or storage conflicts with a live exclusive loan"),
        ("fn main(): Unit { var p = Outer(Pair(0, 0)); overwrite(mut p.pair, { p.pair.right = 2; 0 }) }",
            CheckPhase.Ownership, "access or storage conflicts with a live exclusive loan"),
        ("fn main(): Unit { var p = Outer(Pair(0, 0)); read_outer(mut p.pair.left, p) }",
            CheckPhase.Ownership, "access or storage conflicts with a live exclusive loan"),
        ("fn main(): Unit { let p = Outer(Pair(0, 0)); mix(mut p.pair.left, 0) }",
            CheckPhase.Ownership, "mut view requires a mutable place")
    ]
    for (body, phase, message) in read cases {
        var source = b"copy type Pair { left: i32; right: i32 }\ncopy type Outer { pair: Pair }\nfn mix(mut a: i32, mut b: i32): Unit { () }\nfn read_pair(mut a: i32, b: Pair): Unit { () }\nfn overwrite(mut a: Pair, n: i32): Unit { () }\nfn read_outer(mut a: i32, b: Outer): Unit { () }\n".to_vec()
        for byte in body.as_bytes() { source.push(byte) }
        let failure(error) = capture check_test_source(source.as_slice()) else { panic("invalid product access was accepted") }
        assert((error.phase as u32) == (phase as u32) && error.message == message, "wrong product access diagnostic")
    }
}

@test
fn inherent_static_call_identity(): Unit {
    let source = b"copy type First { value: i32 }\ncopy type Second { value: i32 }\nfn run(): i32 { First.make(40).value + Second.make(2).value }\nextend First { static fn make(n: i32): First { First(n) } }\nextend Second { static fn make(n: i32): Second { Second(n) } }"
    let (parsed, checked) = (capture check_test_source(source)).or_panic()
    let run = read checked.bodies[0usize]
    var count = 0usize
    for position in run.first..(run.first + run.expressions.len()) {
        if !parsed.nodes[position].kind.is(NodeKind.Call) { continue }
        let present(fact) = run.expression(NodeId(position as u32)) else { panic("static call has no expression fact") }
        let present(Binding.Function(target)) = fact.binding else { panic("static call did not resolve to a function") }
        let DataType.Product(result) = checked.functions[target.index].result else { panic("static call lost its nominal result") }
        assert(result.index == count, "same-named static methods resolved to the wrong product")
        count += 1usize
    }
    assert(count == 2usize, "did not resolve both static calls")
}

@test
fn inherent_static_diagnostics(): Unit {
    let cases = [
        ("copy type X { n: i32 }\nextend X { static fn f(): i32 { 0 } }\nextend X { static fn f(n: i32): i32 { n } }",
            CheckPhase.Type, "overlapping inherent method declarations"),
        ("copy type X { n: i32 }\nextend X { static fn f(): i32 { 0 }; take fn get(): i32 { self.n } }",
            CheckPhase.Feature, "native semantic checking does not support this construct yet"),
        ("copy type X { n: i32 }\nextend X { static fn f(): i32 { 0 } }\nfn main(): i32 { let X = X(1); X.f() }",
            CheckPhase.Feature, "native semantic checking does not support this construct yet")
    ]
    for (source, phase, message) in read cases {
        let failure(error) = capture check_test_source(source.as_bytes()) else { panic("invalid inherent method accepted") }
        assert((error.phase as u32) == (phase as u32) && error.message == message, "wrong inherent method diagnostic")
    }
}

@test
fn inherent_static_visibility(): Unit {
    let child_source = b"pub copy type Item { value: i32 }\nextend Item { pub static fn public_value(): i32 { 40 }; static fn hidden(): i32 { 2 } }"
    let cases = [
        ("module items\nimport items.Item as Alias\nextend Alias { static fn local_value(): i32 { 2 } }\nfn run(): i32 { Alias.public_value() + items.Item.local_value() }", true),
        ("module items\nimport items.Item as Alias\nfn run(): i32 { Alias.hidden() }", false)
    ]
    for (entry, accepts) in cases {
        let entry_bytes = entry.as_bytes()
        let entry_syntax = mettle_syntax.parse(entry_bytes, 0u32)
        let child_syntax = mettle_syntax.parse(child_source, 1u32)
        let entry_items = (take capture active_items(entry_bytes, entry_syntax, List<String>())).or_panic()
        let child_items = (take capture active_items(child_source, child_syntax, List<String>())).or_panic()
        var modules = Map<List<u8>, ModuleLink>()
        let _ = modules.insert(b"items".to_vec(), ModuleLink(1usize, ModuleVisibility.Private))
        var sources = List<SourceModule>()
        sources.push(SourceModule(present(SourceFile(entry_bytes.to_vec(), take entry_syntax, List<(u32, usize)>())),
            0usize, take modules, 0usize, none, take entry_items))
        sources.push(SourceModule(present(SourceFile(child_source.to_vec(), take child_syntax, List<(u32, usize)>())),
            1usize, Map<List<u8>, ModuleLink>(), 0usize, present(0usize), take child_items))
        var mounts = List<Map<List<u8>, usize>>()
        mounts.push(Map<List<u8>, usize>())
        let result = take capture check_modules(sources, mounts, false)
        if accepts {
            assert(result.is_success(), "public and colocally declared static methods must resolve through a type alias")
        } else {
            let failure(error) = take result else { panic("private inherent method passed checking") }
            let CheckPhase.Name = error.phase else { panic("wrong phase for private inherent method") }
            assert(error.message == "inherent static method is private", "wrong private inherent method diagnostic")
        }
    }
}

@test
fn generic_call_facts_are_instance_specific(): Unit {
    let (_, checked) = (capture check_test_source(
        b"fn identity<T>(again: bool, take x: T): T { if again { identity<T>(false, take x) } else { take x } }\nfn run(): i32 { let a = identity<u8>(true, 42u8); let b = identity<bool>(false, true); if b { a as i32 } else { 0 } }")).or_panic()
    assert(checked.functions.len() == 3usize, "recursion must reuse its existing specialization")
    assert(checked.functions[1usize].result.is_scalar(Scalar.U8) &&
        checked.functions[2usize].result.is_scalar(Scalar.Bool), "each specialization has its own scalar result")
    assert(checked.functions[1usize].body.index == checked.functions[2usize].body.index, "instances share their syntax body")
}

@test
fn generic_nominal_obligations(): Unit {
    let prefix = """
        unsafe interface Storage {}
        interface Other {}
        copy type Global {}
        copy type Lookalike {}
        unsafe extend Global implements Storage {}
        extend Lookalike implements Other {}
        fn owns<A: Storage>(): bool { true }
        """
    let cases = [
        ("\nfn relay<A: Storage>(): bool { owns<A>() }\nfn run(): bool { relay<Global>() }", ""),
        ("\nfn run(): bool { owns<Lookalike>() }", "type does not implement this interface"),
        ("\nfn relay<A: Other>(): bool { owns<A>() }", "generic type argument does not satisfy the required interface")
    ]
    for (suffix, message) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("generic obligation was ignored") }
            let CheckPhase.Type = error.phase else { panic("expected a type diagnostic for generic obligation") }
            assert(error.message == message, "unexpected nominal generic obligation diagnostic")
        }
    }
}

@test
fn nominal_superinterfaces(): Unit {
    let prefix = """
        interface Root { fn value(): i32; }
        interface Left: Root {}
        interface Right: Root {}
        interface Diamond: Left + Right {}
        copy type Number { value: i32 }
        extend Number implements Diamond {}
        extend Number implements Left {}
        extend Number implements Right {}
        """
    let cases = [
        ("""
        extend Number implements Root { fn value(): i32 { self.value } }
        fn inherited(read number: Diamond): i32 { number.value() }
        fn parent<T: Root>(): bool { true }
        fn forward<T: Diamond>(): bool { parent<T>() }
        fn check_forwarding(): bool { forward<Number>() }
        fn run(): i32 { let n = Number(42); inherited(read n) }
        """, ""),
        ("", "type does not implement this interface"),
        ("\ninterface Cycle: Loop {}\ninterface Loop: Cycle {}", "cyclic superinterface bounds")
    ]
    for (suffix, message) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted an invalid superinterface hierarchy") }
            let CheckPhase.Type = error.phase else { panic("expected a superinterface type diagnostic") }
            assert(error.message == message, "unexpected superinterface diagnostic")
        }
    }
}

@test
fn generic_associated_type_obligations(): Unit {
    let prefix = """
        interface Source { type Item; type Marker }
        copy type Good {}
        copy type Split {}
        @fallback
        extend Good implements Source { type Item = i32; type Marker = bool }
        extend Good implements Source { type Item = bool; type Marker = bool }
        @fallback
        extend Split implements Source { type Item = i32; type Marker = i32 }
        extend Split implements Source { type Item = bool; type Marker = bool }
        fn collect<I: Source<Item = i32, Marker = bool>>(): bool { true }
        """
    let cases = [
        ("\nfn relay<I: Source<type Item = i32, Marker = bool>>(): bool { collect<I>() }\nfn separate<I: Source<Item = i32> + Source<Marker = bool>>(): bool { true }\nfn run(): bool { relay<Good>() && separate<Split>() }", ""),
        ("\nfn run(): bool { collect<Split>() }", "interface witness does not satisfy the required associated type equality"),
        ("\nfn relay<I: Source<Item = bool, Marker = bool>>(): bool { collect<I>() }", "generic type argument does not satisfy the required associated type equality"),
        ("\nfn relay<I: Source>(): bool { collect<I>() }", "generic type argument does not satisfy the required associated type equality")
    ]
    for (suffix, message) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("associated type equality was ignored") }
            let CheckPhase.Type = error.phase else { panic("expected a type diagnostic for associated type equality") }
            assert(error.message == message, "unexpected associated type equality diagnostic")
        }
    }
}

@test
fn bounded_associated_type_witnesses(): Unit {
    let prefix = """
        interface Iterator { type Item }
        interface Source { type IntoIter: Iterator<Item = Self.Item>; type Item }
        copy type Value {}
        copy type Other {}
        copy type Cursor {}
        copy type Collection {}
        extend Collection implements Source { type Item = Value; type IntoIter = Cursor }
        """
    let cases = [
        ("\nextend Cursor implements Iterator { type Item = Value }", ""),
        ("\nextend Cursor implements Iterator { type Item = Other }",
            "interface witness does not satisfy the required associated type equality"),
        ("", "type does not implement this interface")
    ]
    for (suffix, message) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("associated type bound was ignored") }
            let CheckPhase.Type = error.phase else { panic("expected a type diagnostic for an associated type bound") }
            assert(error.message == message, "unexpected associated type bound diagnostic")
        }
    }
}

@test
fn taking_associated_product_result(): Unit {
    let prefix = """
        pub interface Iterator: Sized { type Item; }
        pub interface OwnedIterable: Sized {
            type Item;
            type IntoIter: Iterator<Item = Self.Item>;
            fn into_iter(receiver take self: Self): Self.IntoIter;
        }
        type Collection { value: i32 }
        type Cursor { value: i32 }
        type Other { value: i32 }
        extend Cursor implements Iterator { type Item = i32 }
        """
    let cases = [
        ("\nextend Collection implements OwnedIterable { type Item = i32; type IntoIter = Cursor; fn into_iter(receiver take self: Self): Cursor { Cursor(self.value) } }\nfn run(): i32 { let value = Collection(42); let cursor = value.into_iter(); cursor.value }", ""),
        ("\nextend Collection implements OwnedIterable { type Item = i32; type IntoIter = Cursor; fn into_iter(receiver take self: Self): Other { Other(self.value) } }",
            "method signature does not match the interface")
    ]
    for (suffix, message) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted a different nominal result") }
            let CheckPhase.Type = error.phase else { panic("expected a type diagnostic for a witness result") }
            assert(error.message == message, "unexpected taking witness diagnostic")
        }
    }
}

@test
fn generic_region_associated_type_obligations(): Unit {
    let prefix = """
        pub interface OwnedIterable: Sized { type Item; }
        fn consume<region r, I: OwnedIterable<Item = read char from r>>(take items: I): bool { true }
        """
    let cases = [
        ("\nfn relay<region other, region outer, I: OwnedIterable<Item = read char from outer>>(take items: I): bool { consume<region outer, I>(take items) }", ""),
        ("\nfn relay<region other, region outer, I: OwnedIterable<Item = read char from outer>>(take items: I): bool { consume<region other, I>(take items) }",
            "generic type argument does not satisfy the required associated type equality"),
        ("\nfn relay<region outer, I: OwnedIterable<Item = read char from missing>>(take items: I): bool { true }",
            "unknown generic region")
    ]
    for (suffix, message) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted an invalid region equality") }
            assert(error.message == message, "unexpected region equality diagnostic")
        }
    }
}

@test
fn mixed_product_region_storage_declarations(): Unit {
    let prefix = b"interface Writer {}\n"
    let cases = [
        ("type Slot<region r, T> { value: T }", ""),
        ("type Slot<region r, W: Writer + unsized> { inner: mut W from r }", ""),
        ("type Slot<region r, W: Writer + unsized> { inner: mut W from missing }", "unknown region or view source"),
        ("copy type Slot<region r, W: Writer + unsized> { inner: mut W from r }",
            "a Copy product cannot store an exclusive view")
    ]
    for (declaration, message) in cases {
        var source = prefix.to_vec()
        source.extend_from_slice(declaration.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted an invalid region-bearing product") }
            assert(error.message == message, "unexpected region-bearing product diagnostic")
        }
    }
}

@test
fn generic_region_text_identity(): Unit {
    let prefix = """
        import core.text.Text as CanonicalText
        type Text { bytes: [u8] }
        pub interface OwnedIterable: Sized { type Item; }
        fn consume<region r, I: OwnedIterable<Item = read CanonicalText from r>>(take items: I): bool { true }
        """
    let cases = [
        ("\nfn relay<region other, region outer, I: OwnedIterable<Item = read core.text.Text from outer>>(take items: I): bool { consume<region outer, I>(take items) }", true),
        ("\nfn relay<region other, region outer, I: OwnedIterable<Item = read Text from outer>>(take items: I): bool { consume<region outer, I>(take items) }", false),
        ("\nfn relay<region other, region outer, I: OwnedIterable<Item = read core.text.Text from outer>>(take items: I): bool { consume<region other, I>(take items) }", false)
    ]
    for (suffix, accepted) in cases {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(suffix.as_bytes())
        let result = take capture check_text_bound_modules(source.as_slice())
        if accepted {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted a different associated Text identity") }
            let CheckPhase.Type = error.phase else { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
            assert(error.message == "generic type argument does not satisfy the required associated type equality",
                "unexpected associated Text identity diagnostic")
        }
    }
}

fn check_text_bound_modules(read entry: [u8]): Unit throws CheckError {
    var libraries = Map<List<u8>, usize>()
    let _ = libraries.insert(b"core".to_vec(), 1usize)
    var mounts = List<Map<List<u8>, usize>>()
    mounts.push(Map<List<u8>, usize>())
    var sources = List<SourceModule>()
    let core_source: read [u8] = b"pub module text"
    let text_source: read [u8] = b"pub type Text { bytes: [u8] }"
    for index in 0usize..3usize {
        let bytes = if index == 0usize { read entry } else if index == 1usize { core_source } else { text_source }
        let parent = if index == 2usize { present(1usize) } else { none }
        let parsed = mettle_syntax.parse(bytes, index as u32)
        let items = try active_items(bytes, parsed, List<String>())
        var modules = Map<List<u8>, ModuleLink>()
        if index == 1usize {
            let _ = modules.insert(b"text".to_vec(), ModuleLink(2usize, ModuleVisibility.Public))
        }
        sources.push(SourceModule(present(SourceFile(bytes.to_vec(), take parsed, List<(u32, usize)>())),
            index, take modules, 0usize, parent, take items))
    }
    let _ = try check_modules(sources, mounts, false, libraries)
}

@test
fn generic_static_unsized_exact_specialization(): Unit {
    let (_, checked) = match take capture check_test_source(
        b"copy type First {}\ncopy type Second {}\ncopy type Result { tag: bool }\nconst fn token<T: Static + unsized>(): Result { Result(true) }\nconst fn relay<T: Static + unsized>(): Result { token<T>() }\nfn run(): bool { token<First>().tag && token<Second>().tag && relay<[u8]>().tag && token<First>().tag }"
    ) {
        success(result) => take result,
        failure(error) => { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
    }
    assert(checked.functions.len() == 5usize, "distinct nominal and slice arguments must not share an instance")
    let DataType.Product(result) = checked.functions[1usize].result else { panic("expected a nominal generic result") }
    assert(result.index == 2usize, "generic result must keep its declared type")
}

@test
fn generic_static_unsized_obligations(): Unit {
    let cases = [
        ("fn sized<T>(): bool { true }\nfn run(): bool { sized<[u8]>() }", "generic type argument must be sized"),
        ("fn native<T: Static>(): bool { true }\nfn relay<T>(): bool { native<T>() }", "generic type argument does not satisfy Static"),
        ("interface Static {}\nfn native<T: Static + unsized>(): bool { true }", "native nominal generic bounds are not supported yet"),
        ("fn runtime<T>(): bool { true }\nconst fn evaluate<T: Static + unsized>(): bool { runtime<T>() }", "const function requires a const callee")
    ]
    for (source, message) in cases {
        let failure(error) = take capture check_test_source(source.as_bytes()) else { panic("invalid generic bound accepted") }
        if error.message != message { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}; expected {message}") }
    }
}

@test
fn unused_generic_body_requires_owned_abstract_values(): Unit {
    let failure(error) = take capture check_test_source(b"fn bad<T>(x: T): T { x }\nfn run(): i32 { 42 }") else {
        panic("accepted an invalid unused generic")
    }
    let CheckPhase.Type = error.phase else { panic("expected a type diagnostic") }
}

@test
fn scalar_associated_type_selection(): Unit {
    let source = b"const OFFSET: i32 = 0\nfn keep(value: i32.(Pick<bool>).Output): i32.(Pick<bool>).Output { value }\ntype Flag { value: i32.(Pick<i32>).Output }\ninterface Pick<T> { static fn make(): Self.Output; type Output }\n@fallback\nextend i32 implements Pick<bool> { static fn make(): Self.Output { 1 }; type Output = bool }\nextend i32 implements Pick<bool> { type Output = i32; static fn make(): Self.Output { 7 } }\n@fallback\nextend i32 implements Pick<i32> { type Output = bool; static fn make(): bool { true } }\nfn run(): i32 { let n: i32.(Pick<bool>).Output = i32.(Pick<bool>).make(); if i32.(Pick<i32>).make() { keep(n + OFFSET) } else { 0 } }"
    let (parsed, checked) = (capture check_test_source(source)).or_panic()
    let FieldType.Scalar(Scalar.Bool) = checked.products[0usize].fields[0usize].field_type else {
        panic("field did not use the fallback's associated type")
    }
    let expected = ["{ 7 }", "{ true }", "{ value }"]
    var index = 0usize
    let run = read checked.bodies[1usize]
    for position in run.first..(run.first + run.expressions.len()) {
        if !parsed.nodes[position].kind.is(NodeKind.Call) { continue }
        let present(fact) = run.expression(NodeId(position as u32)) else { panic("call has no expression fact") }
        let present(Binding.Function(target)) = fact.binding else { panic("call has no selected function") }
        let span = node(parsed, checked.functions[target.index].body).span
        assert(read source[span.begin as usize..span.end as usize] == expected[index].as_bytes(),
            "associated projection did not match the selected method")
        index += 1usize
    }
    assert(index == expected.len(), "associated type fixture did not check all calls")
}

@test
fn typed_unsafe_interface_contract(): Unit {
    let prefix = b"copy type Layout { size: usize }\ncopy type Fault { size: usize }\ncopy type Other { size: usize }\ncopy type Global {}\npub unsafe interface Allocator {\nfn compatible(read other: Self): bool { false }\nmut unsafe fn grow(p: ptr<mut u8>, layout: Layout): ptr<mut u8> throws Fault;\n}\n"
    let witness = b"unsafe extend Global implements Allocator {\nfn compatible(read other: Global): bool { true }\n@inline(never)\nmut unsafe fn grow(p: ptr<mut u8>, layout: Layout): ptr<mut u8> throws Fault { p }\n}"
    var valid = prefix.to_vec()
    valid.extend_from_slice(witness)
    let (_, checked) = (capture check_test_source(valid.as_slice())).or_panic()
    let grow = read checked.functions[1usize]
    let DataType.ProductPlace(_) = grow.parameters[0usize] else { panic("lost the mutable receiver") }
    let DataType.Pointer(_) = grow.result else { panic("lost the raw pointer result") }
    assert(grow.error.is_present() && grow.unsafe_call, "lost the typed error or unsafe function contract")
    let cases = [
        "fn compatible(mut other: Global): bool { true }\nmut unsafe fn grow(p: ptr<mut u8>, layout: Layout): ptr<mut u8> throws Fault { p }",
        "fn compatible(read other: Global): bool { true }\nunsafe fn grow(p: ptr<mut u8>, layout: Layout): ptr<mut u8> throws Fault { p }",
        "fn compatible(read other: Global): bool { true }\nmut unsafe fn grow(p: ptr<mut u8>, layout: Layout): ptr<mut u8> throws Other { p }",
        "fn compatible(read other: Global): bool { true }\nmut unsafe fn grow(p: ptr<read u8>, layout: Layout): ptr<read u8> throws Fault { p }"
    ]
    for methods in cases {
        var source = prefix.to_vec()
        source.extend_from_slice(b"unsafe extend Global implements Allocator {\n")
        source.extend_from_slice(methods.as_bytes())
        source.extend_from_slice(b"\n}")
        let failure(error) = take capture check_test_source(source.as_slice()) else { panic("invalid unsafe witness was accepted") }
        let CheckPhase.Type = error.phase else { panic("expected a type diagnostic for an invalid witness") }
        assert(error.message == "method signature does not match the interface", "wrong witness diagnostic")
    }
}

@test
fn unsafe_interface_implementation_contract(): Unit {
    let _ = (capture check_test_source(
        b"pub unsafe interface Storage { static fn tag(): u8 }\ncopy type Global {}\nunsafe extend Global implements Storage { static fn tag(): u8 { 0u8 } }\ntype Buffer<A: Storage = Global> { allocator: A }\nfn run(): usize { core.mem.size_of<Buffer<Global>>() }"
    )).or_panic()
    let cases = [
        ("unsafe interface Storage {}\nextend u8 implements Storage {}",
            CheckPhase.Unsafe, "unsafe interface implementation requires an unsafe extend"),
        ("interface Storage {}\nunsafe extend u8 implements Storage {}",
            CheckPhase.Type, "unsafe extend requires an unsafe interface or native property")
    ]
    for (source, phase, message) in cases {
        let failure(error) = take capture check_test_source(source.as_bytes()) else {
            panic("incorrectly marked interface implementation was accepted")
        }
        assert((error.phase as u32) == (phase as u32) && error.message == message,
            "wrong unsafe implementation diagnostic")
    }
}

@test
fn scalar_associated_type_diagnostics(): Unit {
    let cases = [
        ("interface A { type Output }\nextend i32 implements A {}",
            CheckPhase.Type, "implementation is missing associated types"),
        ("interface A { type Output }\nextend i32 implements A { type Output = i32; type Output = i32 }",
            CheckPhase.Name, "duplicate associated type definition"),
        ("interface A { type Output = i32 }", CheckPhase.Feature,
            "native associated type declarations do not support defaults or families yet"),
        ("interface A { type Output }\nextend i32 implements A { type Output = i32.(A).Output }",
            CheckPhase.Feature, "native associated type definitions must be direct types")
    ]
    for (source, phase, message) in read cases {
        let failure(error) = capture check_test_source(source.as_bytes()) else { panic("invalid associated type accepted") }
        assert((error.phase as u32) == (phase as u32) && error.message == message, "wrong associated type diagnostic")
    }
}

@test
fn cfg_excludes_unsupported_attributes(): Unit {
    let (_, checked) = (capture check_test_source(
        b"@layout(i8) @cfg(target_os = \"windows\")\npub copy enum Hidden { Off; On }\nfn main(): i32 { 42 }"
    )).or_panic()
    assert(checked.functions.len() == 1usize, "inactive enum affected the active function")
}

@test
fn required_scalar_constant_diagnostics(): Unit {
    let cases = [
        ("const UNUSED: u16 = 65535 + 1", CheckPhase.Constant, "65535 + 1", "required integer constant overflows"),
        ("const UNUSED: u16 = 1 + (65535 + 1)", CheckPhase.Constant, "65535 + 1", "required integer constant overflows"),
        ("const UNUSED: u16 = 65536", CheckPhase.Type, "65536", "integer literal is outside the u16 range"),
        ("const BIG: u64 = 18446744073709551615u64 * 18446744073709551615u64", CheckPhase.Constant, "18446744073709551615u64 * 18446744073709551615u64", "required integer constant overflows"),
        ("const LOW: i64 = -9223372036854775808; const BAD: i64 = LOW % -1", CheckPhase.Constant, "LOW % -1", "required integer constant overflows"),
        ("const SHIFT: u8 = 1 << -1", CheckPhase.Constant, "1 << -1", "invalid shift in constant expression"),
        ("const BAD: i32 = 1 / 0", CheckPhase.Constant, "1 / 0", "division by zero in constant expression"),
        ("const FIRST: i32 = NEXT; const NEXT: i32 = FIRST", CheckPhase.Constant, "FIRST", "cycle"),
        ("const BAD: u32 = 1u8", CheckPhase.Type, "1u8", "scalar type does not match"),
        ("const BAD: bool = false < true", CheckPhase.Constant, "false < true", "ordering operator"),
        ("const BAD: i32 = f(); fn f(): i32 { 1 }", CheckPhase.Feature, "f()", "unsupported expression"),
        ("const EMPTY: Unit = ()", CheckPhase.Feature, "Unit", "unsupported type")
    ]
    for (source, phase, spelling, reason) in cases {
        let bytes = source.as_bytes()
        let failure(error) = take capture check_test_source(bytes) else { panic("accepted an invalid required constant") }
        assert((error.phase as u32) == (phase as u32), "unexpected constant diagnostic phase")
        assert(read bytes[error.span.begin as usize..error.span.end as usize] == spelling.as_bytes(), "unexpected constant diagnostic location")
        assert(error.message.starts_with(reason), "unexpected constant diagnostic")
    }
}

@test
fn c_product_field_layout(): Unit {
    let (_, checked) = (capture check_test_source(
        b"@layout( C )\npub copy type Packet { pub tag: u8; payload: ptr<mut Packet>; length: Length }\ncopy type Length { value: u32 }\ntype Empty {}"
    )).or_panic()
    let packet = read checked.products[0usize]
    assert(packet.c_layout && packet.copyable && packet.exported && packet.fields[0usize].exported,
        "product declaration lost its representation or modifiers")
    let FieldType.ThinPointer(PointerAccess.Mut, Pointee.Product(pointee)) = packet.fields[1usize].field_type else {
        panic("pointer field lost its access or pointee type")
    }
    let FieldType.Product(length) = packet.fields[2usize].field_type else { panic("expected a by-value field") }
    assert(pointee.is(ProductId(0usize, 0usize)) && length.is(ProductId(0usize, 1usize)), "wrong nominal field identity")
    let packet_layout = packet.layout
    let layout = packet_layout.or_panic()
    assert(packet.fields[0usize].offset == 0u64 && packet.fields[1usize].offset == 8u64 &&
        packet.fields[2usize].offset == 16u64 && layout.size == 24u64 && layout.alignment == 8u64,
        "product layout lost interior or trailing padding")
    let empty_layout = checked.products[2usize].layout
    let empty = empty_layout.or_panic()
    assert(empty.size == 0u64 && empty.alignment == 1u64, "empty product has nonempty storage")
}

@test
fn applied_product_annotation_identity(): Unit {
    let source = b"copy type Pair<T, U = u64> { left: T; right: U }\ncopy type Wrapper<T> { pair: Pair<T> }\ncopy type Use { first: Pair<u8>; same: Pair<u8, u64>; other: Pair<u16>; wrapped: Wrapper<u8> }\nfn inspect(read pair: Pair<u8, u64>): Unit {}"
    let (_, checked) = match take capture check_test_source(source) {
        success(result) => take result,
        failure(error) => panic(error.message)
    }
    let fields = read checked.products[2usize].fields
    let FieldType.Product(first) = fields[0usize].field_type else { panic("expected concrete product field") }
    let FieldType.Product(same) = fields[1usize].field_type else { panic("expected explicit default argument") }
    let FieldType.Product(other) = fields[2usize].field_type else { panic("expected distinct concrete product") }
    let FieldType.Product(wrapped) = fields[3usize].field_type else { panic("expected nested concrete product") }
    let FieldType.Product(nested) = checked.products[wrapped.index].fields[0usize].field_type else {
        panic("expected substituted nested application")
    }
    let DataType.ReadProductPlace(parameter) = checked.functions[0usize].parameters[0usize] else {
        panic("expected concrete parameter")
    }
    assert(first.is(same) && first.is(nested) && first.is(parameter) && !first.is(other),
        "concrete applications must share exact nominal identity")
    let present(layout) = checked.products[first.index].layout else { panic("expected a concrete object layout") }
    assert(layout.size == 16u64 && layout.alignment == 8u64, "concrete layout did not use substituted types")
}

@test
fn generic_product_layout(): Unit {
    let (_, checked) = (capture check_test_source(
        b"type Storage<T, U = T> { ptr: ptr<mut T>; len: usize; last: U; drop {} }\ntype Pair<T> { a: T; b: T }\nfn run(): usize { core.mem.size_of<Storage<u8>>() + core.mem.align_of<Pair<Storage<u8>>>() }"
    )).or_panic()
    let facts = read checked.bodies[0usize]
    var layouts = List<u128>()
    for expression in facts.expressions.as_slice() {
        if let present(fact) = expression, let present(value) = fact.integer { layouts.push(value) }
    }
    assert(layouts.len() == 2usize && layouts[0usize] == 24u128 && layouts[1usize] == 8u128,
        "concrete generic product layout does not match substituted fields")
}

@test
fn recursive_generic_product_layout(): Unit {
    let failure(error) = take capture check_test_source(
        b"type Cycle<T> { next: Cycle<T> }\nfn run(): usize { core.mem.size_of<Cycle<u8>>() }"
    ) else { panic("recursive generic product has a finite layout") }
    let CheckPhase.Type = error.phase else { panic("expected a type diagnostic for a recursive product") }
    assert(error.message == "recursive by-value product has no finite layout",
        "generic layout did not identify its active concrete instance")
}

@test
fn generic_layout_with_payload_enum_field(): Unit {
    let (_, checked) = (capture check_test_source(
        b"pub type PushError<T> { value: T; error: TryReserveError }\ntype TryReserveError { kind: ReserveErrorKind }\ncopy enum ReserveErrorKind { CapacityOverflow; AllocError(AllocError) }\ncopy type AllocError { size: usize; align: usize }\nfn run(): usize { core.mem.size_of<PushError<u8>>() }"
    )).or_panic()
    let present(layout) = checked.products[1usize].layout else { panic("missing reserve error layout") }
    assert(layout.size == 24u64 && layout.alignment == 8u64, "payload enum did not contribute its aligned layout")
    let facts = read checked.bodies[0usize]
    for expression in facts.expressions.as_slice() {
        if let present(fact) = expression, let present(size) = fact.integer {
            assert(size == 32u128, "generic field did not use the payload enum's layout")
            return
        }
    }
    panic("missing checked size")
}

@test
fn enum_payload_layout_preserves_nested_owned_fields(): Unit {
    let (_, checked) = (capture check_test_source(
        b"enum Task { Wide(Bits); Resource(Owner); Slot(usize?) }\ncopy enum Bits { Empty; Wide(u128) }\ntype Owner { handle: u64 }"
    )).or_panic()
    let present(layout) = checked.enumerations[0usize].payload_layout else { panic("missing owned enum layout") }
    assert(layout.size == 80u64 && layout.alignment == 16u64, "nested enum payload lost its layout")
    let DataType.Product(owner) = checked.enumerations[0usize].variants[1usize].types[0usize] else {
        panic("owned variant lost its nominal payload")
    }
    assert(!checked.products[owner.index].copyable, "owned variant payload was promoted to Copy")
}

@test
fn interface_self_default_arguments(): Unit {
    let head = b"pub interface PartialEq<Rhs: unsized = Self> {\n    fn eq(read other: Rhs): bool;\n    fn ne(read other: Rhs): bool { !self.eq(other) }\n}\nfn same<T: PartialEq>(): bool { true }\n"
    var valid = head.to_vec()
    valid.extend_from_slice(b"fn explicit<T: PartialEq<T>>(): bool { same<T>() }\nfn implicit<T: PartialEq>(): bool { explicit<T>() }\nfn unsized_rhs<L: PartialEq<R>, R: unsized>(): bool { true }")
    let _ = (capture check_test_source(valid.as_slice())).or_panic()

    var distinct = head.to_vec()
    distinct.extend_from_slice(b"fn required<T: PartialEq<T>, U>(): bool { true }\nfn actual<T: PartialEq<U>, U>(): bool { required<T, U>() }")
    let failure(error) = take capture check_test_source(distinct.as_slice()) else { panic("accepted an unrelated interface argument") }
    assert(error.message == "generic type argument does not satisfy the required interface", "wrong interface argument diagnostic")

    let failure(error) = take capture check_test_source(
        b"interface Contrasting<Rhs: unsized = Self> {\n    fn eq(read other: Rhs): bool;\n    fn ne(read other: Self): bool { !self.eq(other) }\n}"
    ) else { panic("treated a default as an equality in a method body") }
    assert(error.message == "argument does not match the interface parameter type", "wrong default method diagnostic")

    let failure(error) = take capture check_test_source(
        b"interface SizedArgument<Rhs> {}\nfn invalid<L: SizedArgument<R>, R: unsized>(): bool { true }"
    ) else { panic("accepted a potentially unsized argument for a sized interface parameter") }
    assert(error.message == "interface type argument must be sized", "wrong unsized argument diagnostic")
}

@test
fn applied_superinterface_arguments(): Unit {
    let head = b"interface Equal<Rhs: unsized = Self> { fn eq(read other: Rhs): bool; }\ninterface Reflexive: Equal {}\ninterface Project<Left: unsized, Right: unsized>: Equal<Right> {}\ninterface Reverse<First: unsized, Second: unsized>: Project<Second, First> {}\nfn requires<T: Equal<U>, U, V>(): bool { true }\nfn same<T: Equal>(): bool { true }\n"
    var valid = head.to_vec()
    valid.extend_from_slice(b"fn project<T: Project<V, U>, U, V>(): bool { requires<T, U, V>() }\nfn reverse<T: Reverse<U, V>, U, V>(): bool { requires<T, U, V>() }\nfn reflexive<T: Reflexive>(): bool { same<T>() }")
    let _ = (capture check_test_source(valid.as_slice())).or_panic()

    var distinct = head.to_vec()
    distinct.extend_from_slice(b"fn wrong<T: Reverse<V, U>, U, V>(): bool { requires<T, U, V>() }")
    let failure(error) = take capture check_test_source(distinct.as_slice()) else { panic("accepted an unrelated inherited argument") }
    assert(error.message == "generic type argument does not satisfy the required interface", "wrong inherited argument diagnostic")
}

@test
fn abstract_optional_enum_default(): Unit {
    let prefix = """
        @layout(i8)
        copy enum Order { Less = -1; Equal = 0; Greater = 1 }
        extend Order {
            fn is_lt(): bool { match self { Order.Less => true, Order.Equal => false, Order.Greater => false } }
            fn unchanged(): Order { self }
        }
        interface Equal<Rhs: unsized = Self> { fn eq(read other: Rhs): bool; }
        interface Compare<Rhs: unsized = Self>: Equal<Rhs> {
            fn order(read other: Rhs): Order?;
            fn less(read other: Rhs): bool {
                match self.order(other) {
        """
    for (arms, message) in [
        ("present(value) => value.is_lt(), none => false", ""),
        ("present(value) => value.unchanged(), none => false", "default body does not match the declared result type"),
        ("present(value) => value.is_lt(), none => value.is_lt()", "unresolved default method value"),
        ("present(value) => value.is_lt()", "nonexhaustive match")
    ] {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(arms.as_bytes())
        source.extend_from_slice(b"\n}\n}\n}")
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted an invalid abstract comparison default") }
            assert(error.message == message, "unexpected abstract comparison diagnostic")
        }
    }
}

@test
fn applied_scalar_read_witness(): Unit {
    let prefix = """
        @layout(i8)
        copy enum Order { Less = -1; Equal = 0 }
        extend Order {
            fn is_lt(): bool { match self { Order.Less => true, Order.Equal => false } }
        }
        interface Equal<Rhs: unsized = Self> {
            fn equals(read other: Rhs): bool;
            fn differs(read other: Rhs): bool { !self.equals(other) }
        }
        interface Reflexive: Equal {}
        interface Compare<Rhs: unsized = Self>: Equal<Rhs> {
            fn order(read other: Rhs): Order?;
            fn less(read other: Rhs): bool {
                match self.order(other) { present(value) => value.is_lt(), none => false }
            }
        }
        extend usize implements Compare {
            fn order(read other: usize): Order? {
                if self < other { present(Order.Less) } else { none }
            }
        }
        """
    for (tail, message) in [
        ("extend usize implements Equal { fn equals(read other: usize): bool { self == other } }\nextend usize implements Reflexive {}\nfn call(): bool { (40usize).less(42usize) && (42usize).differs(40usize) }", ""),
        ("extend usize implements Equal<i32> { fn equals(read other: i32): bool { other == 0i32 } }",
            "type does not implement this interface"),
        ("extend usize implements Equal { fn equals(other: usize): bool { self == other } }",
            "method signature does not match the interface")
    ] {
        var source = prefix.as_bytes().to_vec()
        source.extend_from_slice(tail.as_bytes())
        let result = take capture check_test_source(source.as_slice())
        if message.is_empty() {
            if let failure(error) = take result { core.panic.panic_fmt(f"{error.message} at byte {error.span.begin}") }
        } else {
            let failure(error) = take result else { panic("accepted an invalid applied witness") }
            assert(error.message == message, "unexpected applied witness diagnostic")
        }
    }
}

@test
fn mixed_generic_slice_signatures(): Unit {
    let head = b"interface Equal<U> {}\nfn length<T: Equal<U>, U, region r, region s>(read left: [T] from r, read right: [U] from s): usize { left.len() }\n"
    var valid = head.to_vec()
    valid.extend_from_slice(b"fn relay<T: Equal<U>, region a, U, region b>(read left: [T] from a, read right: [U] from b): usize { length<T, U, region a, region b>(left, right) }\nfn outer<T: Equal<U>, U, region a, region b>(read left: [T] from a, read right: [U] from b): usize { relay<T, region a, U, region b>(left, right) }")
    valid.extend_from_slice(b"\nfn reordered<T: Equal<U>, U, region a, region b>(read left: [T] from a, read right: [U] from b): usize { relay<region a, region b, T, U>(left, right) }")
    let _ = (capture check_test_source(valid.as_slice())).or_panic()
    for (tail, message) in [
        ("fn relay<T: Equal<U>, U, region a, region b>(read left: [T] from a, read right: [U] from b): usize { length<T, U, region b, region a>(left, right) }",
            "slice does not originate from the required region"),
        ("fn relay<T: Equal<T>, U, region a, region b>(read left: [T] from a, read right: [U] from b): usize { length<T, U, region a, region b>(left, right) }",
            "generic type argument does not satisfy the required interface"),
        ("fn relay<T: Equal<U>, U, region a, region b>(read left: [T] from missing, read right: [U] from b): usize { left.len() }",
            "unknown generic region"),
        ("fn relay<T: Equal<U, T>, U, region a>(read left: [T] from a): usize { left.len() }",
            "interface type argument count does not match"),
        ("fn relay<T: Equal, region a>(read left: [T] from a): usize { left.len() }",
            "interface type argument count does not match")
    ] {
        var source = head.to_vec()
        source.extend_from_slice(tail.as_bytes())
        let failure(error) = take capture check_test_source(source.as_slice()) else { panic("accepted an invalid dependent slice signature") }
        assert(error.message == message, "wrong dependent slice signature diagnostic")
    }
}

@test
fn regional_enum_template_payloads(): Unit {
    let valid = b"interface Owner { type Value; }\nenum Choice<region r, T: Owner + unsized> { View(read T from r); Owned(T.Value) }"
    let (_, checked) = (capture check_test_source(valid)).or_panic()
    let item = read checked.enumerations[0usize]
    assert(!item.value_eligible && item.payload_layout.is_none(), "an abstract enum must not have a concrete layout")
    for (source, message) in [
        (b"interface Owner { type Value; }\nenum Choice<region r, T: Owner + unsized> { View(read T from s); Owned(T.Value) }".to_vec(),
            "unknown region or view source"),
        (b"interface Owner { type Value; }\nenum Choice<region r, T: Owner + unsized> { View(read T from r); Owned(T.Missing) }".to_vec(),
            "associated type is not declared by this interface"),
        (b"enum Choice<region r, T: unsized> { View(read T from r); Owned(T.Value) }".to_vec(),
            "associated type requires an interface bound"),
        (b"enum Choice<region r, T: unsized> { View(read T from r); Owned(T) }".to_vec(),
            "by-value enum payload requires a sized type")
    ] {
        let failure(error) = take capture check_test_source(source.as_slice()) else { panic("accepted an invalid enum template") }
        assert(error.message == message, "wrong enum template diagnostic")
    }
}

@test
fn enum_payload_layout_tracks_named_borrows(): Unit {
    let (_, checked) = (capture check_test_source(
        b"type Bytes { data: [u8] }\ncopy enum Mode<region r> { Object; Executable(read Bytes from r) }"
    )).or_panic()
    let present(layout) = checked.enumerations[0usize].payload_layout else { panic("missing borrowed enum layout") }
    assert(layout.size == 24u64 && layout.alignment == 8u64, "unsized view lost its descriptor layout");
    let failure(error) = take capture check_test_source(
        b"type Bytes { data: [u8] }\ncopy enum Mode<region r> { Executable(read Bytes from missing) }"
    ) else { panic("enum accepted a view from an undeclared region") }
    let CheckPhase.Region = error.phase else { panic("expected a region diagnostic") }
}

@test
fn enum_payload_layout_rejects_recursive_fields(): Unit {
    let failure(error) = take capture check_test_source(
        b"enum First { Link(Second) }\nenum Second { Link(First) }"
    ) else { panic("recursive enum payload has a finite layout") }
    let CheckPhase.Type = error.phase else { panic("expected a type diagnostic for a recursive enum") }
    assert(error.message == "recursive by-value enum has no finite layout", "missed enum backedge in layout dependencies")
}

@test
fn reject_mixed_by_value_layout_cycle(): Unit {
    let failure(error) = take capture check_test_source(
        b"copy type Wrapper { kind: Kind }\ncopy enum Kind { Unit; Recursive(Wrapper) }"
    ) else { panic("mixed product and enum cycle has a finite layout") }
    let CheckPhase.Type = error.phase else { panic("expected a type diagnostic for a recursive product") }
    assert(error.message == "recursive by-value product has no finite layout",
        "mixed layout cycle did not identify its active product")
}

@test
fn generic_layout_checks_exact_bound(): Unit {
    let declarations = b"interface Storage { static fn tag(): u8 }\ncopy type Default {}\ncopy type Other {}\nextend Default implements Storage { static fn tag(): u8 { 0u8 } }\ntype Buffer<T, A: Storage = Default> { value: T; allocator: A }\n"
    let mut_bytes = {
        var source = declarations.to_vec()
        source.extend_from_slice(b"fn run(): usize { core.mem.size_of<Buffer<u8>>() }")
        take source
    }
    let _ = (capture check_test_source(mut_bytes.as_slice())).or_panic()
    var invalid = declarations.to_vec()
    invalid.extend_from_slice(b"fn run(): usize { core.mem.size_of<Buffer<u8, Other>>() }")
    let failure(error) = take capture check_test_source(invalid.as_slice()) else {
        panic("same-layout allocator bypassed its bound")
    }
    let CheckPhase.Type = error.phase else { panic("expected a type diagnostic for an unsatisfied bound") }
}

@test
fn fieldless_enum_layout(): Unit {
    let (_, checked) = (capture check_test_source(
        b"@layout(C) type Record { head: u8; first: First; second: Second }\n@layout(i8) pub copy enum Ordering { Less = -1; Equal = 0; Greater = 1 }\n@layout(i16) copy enum First { Min = -32768i16; Next; Max = 32767; Reset = -1; Zero }\n@layout(i16) copy enum Second { Zero }\n@layout(u128) enum Wide { Zero = -0; Almost = 340282366920938463463374607431768211454u128; Max }"
    )).or_panic()
    let ordering = read checked.enumerations[0usize]
    let ordering_layout = ordering.representation.hosted_layout()
    assert(ordering.copyable && ordering.visibility.exported() && ordering_layout.size == 1u64 && ordering_layout.alignment == 1u64 &&
        ordering.variants[0usize].discriminant_bits == 255u128 && ordering.variants[1usize].discriminant_bits == 0u128 &&
        ordering.variants[2usize].discriminant_bits == 1u128, "Ordering lost its signed i8 representation")
    let first = read checked.enumerations[1usize]
    assert(first.variants[0usize].discriminant_bits == 32768u128 && first.variants[1usize].discriminant_bits == 32769u128 &&
        first.variants[2usize].discriminant_bits == 32767u128 && first.variants[4usize].discriminant_bits == 0u128,
        "signed progression did not advance or reset correctly")
    let wide = read checked.enumerations[3usize]
    assert(wide.variants[0usize].discriminant_bits == 0u128 &&
        wide.variants[2usize].discriminant_bits == 340282366920938463463374607431768211455u128,
        "wide unsigned progression lost high bits")
    let record = read checked.products[0usize]
    let FieldType.Enumeration(first_id) = record.fields[1usize].field_type else { panic("expected nominal field") }
    let FieldType.Enumeration(second_id) = record.fields[2usize].field_type else { panic("expected nominal field") }
    let record_layout = record.layout
    let layout = record_layout.or_panic()
    assert(first_id.index == 1usize && second_id.index == 2usize &&
        record.fields[1usize].offset == 2u64 && record.fields[2usize].offset == 4u64 &&
        layout.size == 6u64 && layout.alignment == 2u64, "enum fields lost identity or layout")
}

@test
fn native_fieldless_enum_layout(): Unit {
    let (_, checked) = (capture check_test_source(
        b"copy enum Empty {}\ncopy enum PackageOption { Accepted; Invalid; Other }\nenum Codes { Min = -2147483648i32; Next; Max = 2147483647; Reset = -1; Zero }\ncopy type Record { head: u8; empty: Empty; tag: PackageOption }"
    )).or_panic()
    let empty = read checked.enumerations[0usize]
    let options = read checked.enumerations[1usize]
    let codes = read checked.enumerations[2usize]
    let EnumRepresentation.Uninhabited = empty.representation else { panic("expected an uninhabited enum") }
    let EnumRepresentation.Native = options.representation else { panic("expected native enum storage") }
    assert(empty.variants.is_empty() && options.variants[2usize].discriminant_bits == 2u128,
        "default discriminants must start at zero and follow declaration order")
    assert(codes.variants[0usize].discriminant_bits == 2147483648u128 &&
        codes.variants[1usize].discriminant_bits == 2147483649u128 &&
        codes.variants[2usize].discriminant_bits == 2147483647u128 &&
        codes.variants[4usize].discriminant_bits == 0u128, "default discriminants must follow signed i32 progression")
    let record = read checked.products[0usize]
    let record_layout = record.layout
    let layout = record_layout.or_panic()
    assert(record.fields[1usize].offset == 1u64 && record.fields[2usize].offset == 4u64 &&
        layout.size == 8u64 && layout.alignment == 4u64, "default enum fields lost their storage layout")
}

@test
fn fieldless_enum_diagnostics(): Unit {
    let cases = [
        ("@layout(i8) enum E { A; A }", CheckPhase.Name, "A", "duplicate enum variant"),
        ("@layout(u8) enum E { A = -0; B = 0 }", CheckPhase.Type, "B = 0", "duplicate enum discriminant"),
        ("@layout(i8) enum E { A = -129 }", CheckPhase.Type, "-129", "enum discriminant is outside its representation"),
        ("@layout(i8) enum E { A = 127; B }", CheckPhase.Type, "B", "enum discriminant is outside its representation"),
        ("@layout(u8) enum E { A = -1 }", CheckPhase.Type, "-1", "enum discriminant is outside its representation"),
        ("@layout(u8) enum E { A = 255; B }", CheckPhase.Type, "B", "enum discriminant is outside its representation"),
        ("@layout(i8) enum E { A = 1u8 }", CheckPhase.Type, "1u8", "discriminant suffix does not match the enum representation"),
        ("@layout(i8) enum E { A }\ncopy type Record { field: E }", CheckPhase.Type, "field: E", "Copy product field is not Copy"),
        ("@layout(i8) enum E {}", CheckPhase.Attribute, "@layout(i8) enum E {}", "an uninhabited enum cannot specify a tag representation"),
        ("@layout(i8) enum E { A(u8) }", CheckPhase.Feature, "u8", "native semantic checking does not support this construct yet"),
        ("@layout(i8) enum E { A = 1 + 2 }", CheckPhase.Feature, "1 + 2", "native semantic checking does not support this construct yet"),
        ("enum E { A = -0; B = 0 }", CheckPhase.Type, "B = 0", "duplicate enum discriminant"),
        ("enum E { A = 2147483647; B }", CheckPhase.Type, "B", "enum discriminant is outside its representation"),
        ("enum E { A = -2147483649 }", CheckPhase.Type, "-2147483649", "enum discriminant is outside its representation"),
        ("enum E { A = 1u32 }", CheckPhase.Type, "1u32", "discriminant suffix does not match the enum representation"),
        ("enum E { A = 1 + 2 }", CheckPhase.Feature, "1 + 2", "native semantic checking does not support this construct yet")
    ]
    for (source, phase, lexeme, message) in read cases {
        let failure(error) = capture check_test_source(source.as_bytes()) else { panic("invalid or unimplemented enum accepted") }
        let span = error.span
        let bytes = source.as_bytes()
        assert((error.phase as u32) == (phase as u32) && error.message == message &&
            read bytes[span.begin as usize..span.end as usize] == lexeme.as_bytes(), "wrong enum diagnostic")
    }
}

@test
fn assembly_expansion_diagnostics(): Unit {
    let cases = [
        ("extend Map {\n@cfg(target_arch = \"x86_64\")\n@inline(always)\nfn find() { asm!(\"nop\", options(nomem)) }\n}", "", none),
        ("extend Map {\n@cfg(not(target_arch = \"x86_64\"))\nfn find() { asm!(strange(reg) 0) }\n}", "", none),
        ("fn f() { other.arch.asm!(\"nop\", strange(reg) 0) }", "(", present(CheckPhase.Parse)),
        ("macro asm { () => { 42 }; }\nfn f(): i32 { asm!{} + self.asm!{} }", "", none)
    ]
    for (text, lexeme, expected) in cases {
        let bytes = text.as_bytes()
        let parsed = mettle_syntax.parse(bytes, 0u32)
        let features = List<String>()
        let items = (take capture active_items(bytes, parsed, features)).or_panic()
        var sources = List<SourceModule>()
        sources.push(SourceModule(present(SourceFile(bytes.to_vec(), take parsed, List<(u32, usize)>())),
            0usize, Map<List<u8>, ModuleLink>(), 0usize, none, take items))
        var mounts = List<Map<List<u8>, usize>>()
        mounts.push(Map<List<u8>, usize>())
        let libraries = Map<List<u8>, usize>()
        let feature_sets = List<List<String>>()
        var detail = alloc.string.new()
        let result = take capture expand_modules(sources, mounts, libraries, feature_sets, true, mut detail)
        if let present(phase) = expected {
            match read result {
                failure(error) => {
                    let span = error.span
                    assert(error.phase as u32 == phase as u32 &&
                        read bytes[span.begin as usize..span.end as usize] == lexeme.as_bytes(),
                        "assembly diagnostic changed its phase or location")
                },
                success(_) => { assert(false, "assembly was silently accepted") }
            }
        } else {
            assert(result.is_success(), "cfg-inactive or shadowed assembly reached builtin parsing")
        }
    }
}

fn assert_local(read body: BodyFacts, id: NodeId, expected: usize, scalar: Scalar): Unit {
    let stored = body.expression(id)
    let fact = stored.or_panic()
    let present(Binding.Local(index)) = fact.binding else { panic("expected a local binding fact") }
    let present(actual) = fact.scalar else { panic("expected a scalar binding fact") }
    assert(index == expected && actual.is(scalar), "wrong local identity or type")
}

@test
fn scalar_local_facts(): Unit {
    let (parsed, checked) = (capture check_test_source(
        b"fn first(x: i32): i32 { var x: i32 = { let inner = x; inner }; x += 2; x -= 1; x *= 3; x /= 2; x %= 2; (x) = { let x = true; let _ = x; 5 }; let x = x; x }\nfn second(): bool { let flag = false; flag }"
    )).or_panic()
    let first = read checked.functions[0usize]
    let second = read checked.functions[1usize]
    let first_facts = read checked.bodies[0usize]
    let second_facts = read checked.bodies[1usize]
    assert(first.local_count == 4usize && second.local_count == 1usize, "local counts include a discard or cross function boundaries")
    assert(first_facts.expression(second.body).is_none() && second_facts.expression(first.body).is_none(),
        "body fact lookup crossed a function boundary")
    let block = node(parsed, first.body)
    let outer = child(parsed, block, 0u32)
    assert_local(first_facts, outer, 0usize, Scalar.Unit)
    let initial = node(parsed, child(parsed, node(parsed, outer), 2u32))
    let inner = child(parsed, initial, 0u32)
    assert_local(first_facts, inner, 1usize, Scalar.Unit)
    let parameter = child(parsed, node(parsed, inner), 1u32)
    let parameter_fact = first_facts.expression(parameter)
    let present(Binding.Parameter(index)) = parameter_fact.or_panic().binding else {
        panic("initializer did not resolve the shadowed parameter")
    }
    assert(index == 0usize, "wrong parameter identity")
    assert_local(first_facts, child(parsed, initial, 1u32), 1usize, Scalar.I32)
    for offset in 1u32..7u32 { assert_local(first_facts, child(parsed, block, offset), 0usize, Scalar.Unit) }
    let replacement = node(parsed, child(parsed, node(parsed, child(parsed, block, 6u32)), 1u32))
    assert_local(first_facts, child(parsed, replacement, 0u32), 2usize, Scalar.Unit)
    let discard = child(parsed, replacement, 1u32)
    let stored = first_facts.expression(discard)
    let discard_fact = stored.or_panic()
    let present(scalar) = discard_fact.scalar else { panic("discard did not complete") }
    let present(Binding.DiscardPlace) = discard_fact.binding else { panic("discard did not preserve place access") }
    assert(scalar.is(Scalar.Unit), "discard did not produce Unit")
    assert_local(first_facts, child(parsed, node(parsed, discard), 1u32), 2usize, Scalar.Bool)
    let shadow = child(parsed, block, 7u32)
    assert_local(first_facts, shadow, 3usize, Scalar.Unit)
    assert_local(first_facts, child(parsed, node(parsed, shadow), 1u32), 0usize, Scalar.I32)
    assert_local(first_facts, child(parsed, block, 8u32), 3usize, Scalar.I32)
    assert_local(second_facts, child(parsed, node(parsed, second.body), 1u32), 0usize, Scalar.Bool)
}

@test
fn scalar_local_diagnostics(): Unit {
    let cases = [
        ("fn f(): i32 { let n = 1; n += 2; n }", CheckPhase.Type, "n += 2", "cannot assign immutable binding more than once"),
        ("fn f(): i32 { var n = 1; n = false; n }", CheckPhase.Type, "n = false", "expected i32, found bool"),
        ("fn f(): bool { let n: bool = 1; n }", CheckPhase.Type, "let n: bool = 1", "expected bool, found i32"),
        ("fn f(): bool { var n = true; n %= false; n }", CheckPhase.Type, "n %= false", "operator is not available for this scalar type"),
        ("fn f(): i32 { let n = n; n }", CheckPhase.Name, "n", "unresolved value"),
        ("fn f(): i32 { let _ = { let hidden = 1; hidden }; hidden }", CheckPhase.Name, "hidden", "unresolved value"),
        ("fn f(): i32 { 1 }\nfn g(): Unit { let _ = f }", CheckPhase.Feature, "f", "native semantic checking does not support this construct yet"),
        ("fn f(): Unit { var n: i32; () }", CheckPhase.Feature, "i32", "native semantic checking does not support this construct yet"),
        ("fn f(): i32 { var n = 1; n &= 2; n }", CheckPhase.Feature, "&=", "native semantic checking does not support this construct yet")
    ]
    for (source, phase, lexeme, message) in read cases {
        let failure(error) = capture check_test_source(source.as_bytes()) else { panic("invalid scalar local accepted") }
        let span = error.span
        let bytes = source.as_bytes()
        assert((error.phase as u32) == (phase as u32) && error.message == message &&
            read bytes[span.begin as usize..span.end as usize] == lexeme.as_bytes(), "wrong local diagnostic")
    }
}

@test
fn macro_caller_location_provenance(): Unit {
    let cases = [
        "copy type Site { file: read [u8] from static; line: u64; column: u64 }\nmacro here { () => { core.intrinsics.caller_location<Site>().line }; }\nfn main(): i32 { let core = 0i32; here!() as i32 }",
        "copy type Site { file: read [u8] from static; line: u64; column: u64 }\nmacro helpers { () => { fn site(): u64 { core.intrinsics.caller_location<Site>().line } }; }\nhelpers!{}\nfn main(): i32 { site() as i32 }"
    ]
    for text in cases {
        let bytes = text.as_bytes()
        let parsed = mettle_syntax.parse(bytes, 0u32)
        let features = List<String>()
        let items = (take capture active_items(bytes, parsed, features)).or_panic()
        var sources = List<SourceModule>()
        sources.push(SourceModule(present(SourceFile(bytes.to_vec(), take parsed, List<(u32, usize)>())),
            0usize, Map<List<u8>, ModuleLink>(), 0usize, none, take items))
        var mounts = List<Map<List<u8>, usize>>()
        mounts.push(Map<List<u8>, usize>())
        let libraries = Map<List<u8>, usize>()
        let feature_sets = List<List<String>>()
        var detail = alloc.string.new()
        var expansions = (take capture expand_modules(sources, mounts, libraries, feature_sets, true, mut detail)).or_panic()
        let (expanded, references) = expansions.pop().or_panic().or_panic()
        let syntax = mettle_syntax.parse(expanded.bytes.as_slice(), 0u32)
        let items = (take capture active_items(expanded.bytes.as_slice(), syntax, features)).or_panic()
        sources[0usize].items = take items
        var found = false
        for origin in expanded.origins.as_slice() {
            if !origin.reference { continue }
            let call = origin.invocation.or_panic()
            let spelling = origin.spelling
            let target = read bytes[call.begin as usize..call.end as usize]
            let token = read bytes[spelling.begin as usize..spelling.end as usize]
            assert((target == b"here!()" || target == b"helpers!{}") && spelling.begin < call.begin &&
                (token == b"core" || token == b"line"), "definition and invocation spans were lost")
            found = found || token == b"core"
        }
        sources[0usize].content = present(SourceFile(take expanded.bytes, take syntax, take references))
        let checked = (take capture check_modules(sources, mounts, true, libraries)).or_panic()
        var resolved = false
        for body in checked[0usize].bodies.as_slice() {
            for candidate in body.expressions.as_slice() {
                if let present(fact) = candidate, let present(Binding.CallerLocation(_)) = fact.binding {
                    resolved = true
                }
            }
        }
        assert(found && resolved, "fixed macro reference did not resolve as a caller location")
    }
}
