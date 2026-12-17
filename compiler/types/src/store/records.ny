// Port of the type records of bootstrap/types/type.h (the owned-storage forms; the seed's
// borrowed/imported record views serve its package cache and are not ported).
import alloc.vec.List
import super.regions.{ RegionId, RegionRequirement }

pub copy type TypeId { pub index: u32 }

pub const BUILTIN_TYPE_COUNT: u32 = 19u32

extend TypeId {
    pub static fn unknown(): TypeId { TypeId(0u32) }
    pub static fn i32(): TypeId { TypeId(1u32) }
    pub static fn bool(): TypeId { TypeId(2u32) }
    pub static fn unit(): TypeId { TypeId(3u32) }
    pub static fn never(): TypeId { TypeId(4u32) }
    pub static fn char(): TypeId { TypeId(5u32) }
    pub static fn u8(): TypeId { TypeId(6u32) }
    pub static fn i8(): TypeId { TypeId(7u32) }
    pub static fn i16(): TypeId { TypeId(8u32) }
    pub static fn i64(): TypeId { TypeId(9u32) }
    pub static fn i128(): TypeId { TypeId(10u32) }
    pub static fn isize(): TypeId { TypeId(11u32) }
    pub static fn u16(): TypeId { TypeId(12u32) }
    pub static fn u32(): TypeId { TypeId(13u32) }
    pub static fn u64(): TypeId { TypeId(14u32) }
    pub static fn u128(): TypeId { TypeId(15u32) }
    pub static fn usize(): TypeId { TypeId(16u32) }
    pub static fn f32(): TypeId { TypeId(17u32) }
    pub static fn f64(): TypeId { TypeId(18u32) }
    pub fn same(other: TypeId): bool { self.index == other.index }
    pub fn is_unknown(): bool { self.index == 0u32 }
    pub fn builtin(): bool { self.index < BUILTIN_TYPE_COUNT }
}

pub fn same_types(read left: [TypeId], read right: [TypeId]): bool {
    if left.len() != right.len() { return false }
    for index in 0usize..left.len() {
        if left[index].index != right[index].index { return false }
    }
    true
}

pub fn same_regions(read left: [RegionId], read right: [RegionId]): bool {
    if left.len() != right.len() { return false }
    for index in 0usize..left.len() {
        if left[index].index != right[index].index { return false }
    }
    true
}

pub copy enum VaListAbi { SysV64, Aapcs64, Pointer }
pub copy enum ParameterMode { Value, Take, Read, Mut }

extend ParameterMode {
    pub fn ordinal(): u8 {
        match self { ParameterMode.Value => 0u8, ParameterMode.Take => 1u8, ParameterMode.Read => 2u8, ParameterMode.Mut => 3u8 }
    }
}

pub type NumericLiteral {
    pub low: u64
    pub high: u64
    pub floating: List<u8>
    pub negative: bool
    // Exact IEEE bits preserve signed zero and NaN payloads without a text round-trip.
    pub floating_bits: u64?
}

extend NumericLiteral {
    pub static fn zero(): NumericLiteral { NumericLiteral(0u64, 0u64, List<u8>(), false, none) }
    pub static fn integer(value: i64): NumericLiteral {
        if value < 0i64 {
            let magnitude = (0i64 - (value + 1i64)) as u64 + 1u64
            NumericLiteral(magnitude, 0u64, List<u8>(), true, none)
        } else { NumericLiteral(value as u64, 0u64, List<u8>(), false, none) }
    }
    pub fn duplicate(): NumericLiteral {
        NumericLiteral(self.low, self.high, self.floating.as_slice().to_vec(), self.negative, self.floating_bits)
    }
    pub fn same(read other: NumericLiteral): bool {
        self.low == other.low && self.high == other.high && self.negative == other.negative &&
        self.floating.as_slice() == other.floating.as_slice() && self.floating_bits == other.floating_bits
    }
}

pub type CallableParameter { pub ty: TypeId; pub mode: ParameterMode; pub name: List<u8> }

extend CallableParameter {
    pub fn duplicate(): CallableParameter { CallableParameter(self.ty, self.mode, self.name.as_slice().to_vec()) }
}

pub type CallableType {
    pub parameters: List<CallableParameter>
    pub result: TypeId
    pub error: TypeId
    pub abi_result: TypeId
    pub result_sources: List<usize>
    pub mode: ParameterMode
    pub regions: List<List<u8>>
    pub environment: TypeId
    pub function: i64
    pub name: List<u8>
    pub region_parameters: List<RegionId>
    pub parameter_regions: List<RegionId>
    pub region_universe: u32
    pub region_requirements: List<RegionRequirement>
    pub result_from_environment: bool
    // Hidden environment passing is separate from the source call capability.
    pub environment_mode: ParameterMode
    pub unsafe_call: bool
    pub abi: List<u8>
    pub variadic: bool
    pub target_features: List<List<u8>>
}

fn copy_texts(read values: List<List<u8>>): List<List<u8>> {
    var result = List<List<u8>>()
    for value in values.as_slice() { result.push(value.as_slice().to_vec()) }
    result
}

extend CallableType {
    pub static fn new(): CallableType {
        CallableType(List<CallableParameter>(), TypeId.unit(), TypeId.unknown(), TypeId.unit(), List<usize>(),
            ParameterMode.Read, List<List<u8>>(), TypeId.unknown(), -1i64, List<u8>(), List<RegionId>(),
            List<RegionId>(), 0u32, List<RegionRequirement>(), false, ParameterMode.Read, false, List<u8>(), false,
            List<List<u8>>())
    }
    pub fn duplicate(): CallableType {
        var parameters = List<CallableParameter>()
        for parameter in self.parameters.as_slice() { parameters.push(parameter.duplicate()) }
        CallableType(take parameters, self.result, self.error, self.abi_result, copy_usizes(self.result_sources.as_slice()),
            self.mode, copy_texts(self.regions), self.environment, self.function, self.name.as_slice().to_vec(),
            copy_lifetimes(self.region_parameters.as_slice()), copy_lifetimes(self.parameter_regions.as_slice()), self.region_universe,
            copy_requirements(self.region_requirements.as_slice()), self.result_from_environment, self.environment_mode,
            self.unsafe_call, self.abi.as_slice().to_vec(), self.variadic, copy_texts(self.target_features))
    }
}

pub type TypeField { pub name: List<u8>; pub ty: TypeId }

extend TypeField {
    pub static fn named(read name: [u8], ty: TypeId): TypeField { TypeField(name.to_vec(), ty) }
    pub fn duplicate(): TypeField { TypeField(self.name.as_slice().to_vec(), self.ty) }
}

pub copy enum AggregateKind {
    Product, Enumeration, Optional, Outcome, Tuple, Array, Range, Opaque, Uninit, ManualDrop, UnsafeCell, Cell,
    RefCell, Ref, RefMut, BorrowError, BorrowMutError, Pin, Atomic, Ordering, PhantomPinned, VarArgs, NativeVector,
    // Inline state of a compiler-generated future: components are the output and the coroutine
    // closure; the backend owns its layout.
    Coroutine
}

pub fn aggregate_ordinal(kind: AggregateKind): u8 {
    match kind { AggregateKind.Product => 0u8, AggregateKind.Enumeration => 1u8, AggregateKind.Optional => 2u8, AggregateKind.Outcome => 3u8, AggregateKind.Tuple => 4u8, AggregateKind.Array => 5u8, AggregateKind.Range => 6u8, AggregateKind.Opaque => 7u8, AggregateKind.Uninit => 8u8, AggregateKind.ManualDrop => 9u8, AggregateKind.UnsafeCell => 10u8, AggregateKind.Cell => 11u8, AggregateKind.RefCell => 12u8, AggregateKind.Ref => 13u8, AggregateKind.RefMut => 14u8, AggregateKind.BorrowError => 15u8, AggregateKind.BorrowMutError => 16u8, AggregateKind.Pin => 17u8, AggregateKind.Atomic => 18u8, AggregateKind.Ordering => 19u8, AggregateKind.PhantomPinned => 20u8, AggregateKind.VarArgs => 21u8, AggregateKind.NativeVector => 22u8, AggregateKind.Coroutine => 23u8 }
}

pub fn same_aggregate(left: AggregateKind, right: AggregateKind): bool { aggregate_ordinal(left) == aggregate_ordinal(right) }

pub copy enum NativeCleanup { None, RefRelease, RefMutRelease, VaListEnd }

pub fn cell_payload_field(kind: AggregateKind): u32 { if (if let AggregateKind.RefCell = kind { true } else { false }) { 1u32 } else { 0u32 } }

pub type VariantType { pub name: List<u8>; pub fields: List<u32> }

extend VariantType {
    pub static fn named(read name: [u8], read fields: [u32]): VariantType { VariantType(name.to_vec(), copy_u32s(fields)) }
    pub fn duplicate(): VariantType { VariantType(self.name.as_slice().to_vec(), copy_u32s(self.fields.as_slice())) }
}

pub copy enum LayoutKind { Native, C, Transparent, Integer }

pub type ProductLayout {
    pub kind: LayoutKind
    pub alignment: u64
    pub packing: u64
    pub union_type: bool
    pub tag: TypeId
    pub pinned_fields: List<u32>
    pub discriminants: List<NumericLiteral>
    pub unpin: i64
    pub unpin_conditions: List<(u32, u32)>
    pub conditional_unpin: bool
}

extend ProductLayout {
    pub static fn new(): ProductLayout {
        ProductLayout(LayoutKind.Native, 0u64, 0u64, false, TypeId.i32(), List<u32>(), List<NumericLiteral>(), -1i64,
            List<(u32, u32)>(), false)
    }
}

pub const UNKNOWN_PACKAGE: u32 = 4294967295u32

pub copy type NativeVectorShape { pub element: TypeId; pub lanes: u32; pub alignment: u32 }

pub type ProductType {
    pub name: List<u8>
    pub fields: List<TypeField>
    pub copy_requested: bool
    // A generic Copy product is Copy only when the type arguments at `copy_conditions` are; the
    // other parameters never reach a non-Copy field.
    pub conditional_copy: bool
    pub copy_conditions: List<usize>
    pub has_destructor: bool
    pub destructor: i64
    pub kind: AggregateKind
    pub variants: List<VariantType>
    pub components: List<TypeId>
    pub callable: i64
    pub generic_parameters: List<TypeId>
    pub generic_origin: TypeId
    pub generic_arguments: List<TypeId>
    pub array_count: TypeId
    pub opaque_bounds: List<TypeId>
    pub package: u32
    pub region_origin: TypeId
    pub region_arguments: List<RegionId>
    pub region_pattern: TypeId
    pub layout: ProductLayout
    pub native_cleanup: NativeCleanup
    pub vector: NativeVectorShape?
    pub normalized_fields: bool
}

extend ProductType {
    pub static fn new(take name: List<u8>, copy_requested: bool): ProductType {
        ProductType(take name, List<TypeField>(), copy_requested, false, List<usize>(), false, -1i64, AggregateKind.Product,
            List<VariantType>(), List<TypeId>(), -1i64, List<TypeId>(), TypeId.unknown(), List<TypeId>(), TypeId.unknown(),
            List<TypeId>(), UNKNOWN_PACKAGE, TypeId.unknown(), List<RegionId>(), TypeId.unknown(), ProductLayout.new(),
            NativeCleanup.None, none, false)
    }
}

pub copy enum TypeParameterKind { Type, Constant, Value, Expression, Projection }

pub type TypeParameter {
    pub name: List<u8>
    pub copy_requested: bool
    pub sized: bool
    pub kind: TypeParameterKind
    pub value_type: TypeId
    // Projection ordinals are identities, not scalar constant payloads.
    pub value: i64
    pub operation: List<u8>
    pub operands: List<TypeId>
    pub callable_constraint: TypeId
    // Access parameters of the callable bound without a declared source region.
    pub callable_local_parameters: List<usize>
    pub region_arguments: List<RegionId>
    pub unpin: bool
    pub thin: bool
    pub numeric: NumericLiteral
    pub erased_callable_constraint: TypeId
}

extend TypeParameter {
    pub static fn new(take name: List<u8>): TypeParameter {
        TypeParameter(take name, false, true, TypeParameterKind.Type, TypeId.unknown(), 0i64, List<u8>(), List<TypeId>(),
            TypeId.unknown(), List<usize>(), List<RegionId>(), false, false, NumericLiteral.zero(), TypeId.unknown())
    }
    pub fn duplicate(): TypeParameter {
        TypeParameter(self.name.as_slice().to_vec(), self.copy_requested, self.sized, self.kind, self.value_type, self.value,
            self.operation.as_slice().to_vec(), copy_ids(self.operands.as_slice()), self.callable_constraint,
            copy_usizes(self.callable_local_parameters.as_slice()), copy_lifetimes(self.region_arguments.as_slice()), self.unpin,
            self.thin, self.numeric.duplicate(), self.erased_callable_constraint)
    }
}

pub copy type TypeBinding { pub parameter: TypeId; pub argument: TypeId }

pub type ErasedType {
    pub name: List<u8>
    pub declaration: u32
    pub arguments: List<TypeId>
    pub associated: List<TypeBinding>
    pub methods: List<CallableType>
    pub method_types: List<TypeId>
    pub method_owners: List<TypeId>
    pub method_slots: List<usize>
    pub parent_interfaces: List<TypeId>
    pub region_arguments: List<RegionId>
    pub region_parameters: List<RegionId>
    pub region_universe: u32
    pub region_requirements: List<RegionRequirement>
    // Lifetime bound of an owned erased payload (`heap any I from r`): every borrow held by the
    // hidden value outlives it. Unspecified outside the region pass and for erased types reached
    // through a view.
    pub bound: RegionId
}

extend ErasedType {
    pub static fn new(take name: List<u8>, declaration: u32): ErasedType {
        ErasedType(take name, declaration, List<TypeId>(), List<TypeBinding>(), List<CallableType>(), List<TypeId>(),
            List<TypeId>(), List<usize>(), List<TypeId>(), List<RegionId>(), List<RegionId>(), 0u32,
            List<RegionRequirement>(), RegionId.unspecified())
    }
    pub fn duplicate(): ErasedType {
        var methods = List<CallableType>()
        for method in self.methods.as_slice() { methods.push(method.duplicate()) }
        ErasedType(self.name.as_slice().to_vec(), self.declaration, copy_ids(self.arguments.as_slice()),
            copy_bindings(self.associated.as_slice()), take methods, copy_ids(self.method_types.as_slice()),
            copy_ids(self.method_owners.as_slice()), copy_usizes(self.method_slots.as_slice()),
            copy_ids(self.parent_interfaces.as_slice()), copy_lifetimes(self.region_arguments.as_slice()),
            copy_lifetimes(self.region_parameters.as_slice()), self.region_universe, copy_requirements(self.region_requirements.as_slice()),
            self.bound)
    }
}

pub type ViewType { pub payload: TypeId; pub mode: ParameterMode; pub name: List<u8>; pub lifetime: RegionId }

pub copy enum PointerMetadata { None, ElementCount, Witness, Dependent }

pub type SliceType { pub element: TypeId; pub name: List<u8>; pub metadata: PointerMetadata }

pub fn copy_ids(read values: [TypeId]): List<TypeId> {
    var result = List<TypeId>()
    for value in values { { let copied0 = value; result.push(copied0) } }
    result
}

pub fn copy_lifetimes(read values: [RegionId]): List<RegionId> {
    var result = List<RegionId>()
    for value in values { { let copied0 = value; result.push(copied0) } }
    result
}

pub fn copy_u32s(read values: [u32]): List<u32> {
    var result = List<u32>()
    for value in values { { let copied0 = value; result.push(copied0) } }
    result
}

pub fn copy_usizes(read values: [usize]): List<usize> {
    var result = List<usize>()
    for value in values { { let copied0 = value; result.push(copied0) } }
    result
}

pub fn copy_bindings(read values: [TypeBinding]): List<TypeBinding> {
    var result = List<TypeBinding>()
    for value in values { { let copied0 = value; result.push(copied0) } }
    result
}

pub fn copy_requirements(read values: [RegionRequirement]): List<RegionRequirement> {
    var result = List<RegionRequirement>()
    for value in values { { let copied0 = value; result.push(copied0) } }
    result
}

pub fn copy_pairs(read values: [(u32, u32)]): List<(u32, u32)> {
    var result = List<(u32, u32)>()
    for value in values { { let copied0 = value; result.push(copied0) } }
    result
}
