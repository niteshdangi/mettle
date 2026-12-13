// The borrow-level program the ownership analyses run on: places, explicit
// borrow operations and lexical scopes. Ported from bootstrap/places/place.cpp
// and the parts of bootstrap/ir/ir.h that origins.cpp and loans.cpp read.
// The value IR keeps no places, so lowering fills this in beside it.
import alloc.vec.List
import mettle_foundation.Span
import mettle_types.TypeStore
import mettle_types.store.records.{ AggregateKind, NumericLiteral, ParameterMode, TypeId }

pub copy enum ProjectionKind { Field, Dereference, Slice, Opaque }

pub copy type Projection { pub kind: ProjectionKind; pub index: u32; pub count: u32; pub ty: TypeId }

extend Projection {
    pub static fn field(index: u32): Projection { Projection(ProjectionKind.Field, index, 0u32, TypeId.unknown()) }
    pub static fn dereference(): Projection { Projection(ProjectionKind.Dereference, 0u32, 0u32, TypeId.unknown()) }
    pub static fn slice(first: u32, count: u32, ty: TypeId): Projection { Projection(ProjectionKind.Slice, first, count, ty) }
    // Analysis-only logical referent under a conservative backing place.
    pub static fn opaque(ty: TypeId): Projection { Projection(ProjectionKind.Opaque, 0u32, 0u32, ty) }
    pub static fn element(index: u32, ty: TypeId): Projection { Projection(ProjectionKind.Field, index, 0u32, ty) }

    pub fn is_field(): bool { if let ProjectionKind.Field = self.kind { true } else { false } }
    pub fn is_dereference(): bool { if let ProjectionKind.Dereference = self.kind { true } else { false } }
    pub fn is_slice(): bool { if let ProjectionKind.Slice = self.kind { true } else { false } }
    pub fn is_opaque(): bool { if let ProjectionKind.Opaque = self.kind { true } else { false } }

    // A field's element type only qualifies an indexed access; it is not part
    // of its identity.
    pub fn same(other: Projection): bool {
        self.kind as u32 == other.kind as u32 && self.index == other.index && self.count == other.count &&
            (self.is_field() || self.ty.index == other.ty.index)
    }
}

// A negative root names storage outside the function that a parameter's views
// refer to.
pub type Place { pub root: i64; pub fields: List<Projection> }

extend Place {
    pub static fn of_local(root: usize): Place { Place(root as i64, List<Projection>()) }
    pub static fn at(root: i64): Place { Place(root, List<Projection>()) }

    pub fn duplicate(): Place { Place(self.root, copy_projections(self.fields.as_slice())) }

    pub fn same(read other: Place): bool {
        if self.root != other.root || self.fields.len() != other.fields.len() { return false }
        for index in 0usize..self.fields.len() {
            if !self.fields[index].same(other.fields[index]) { return false }
        }
        true
    }

    // The first `length` projections.
    pub fn prefix(length: usize): Place {
        var fields = List<Projection>()
        for index in 0usize..length { { let copied0 = self.fields[index]; fields.push(copied0) } }
        Place(self.root, take fields)
    }

    pub mut fn project(projection: Projection): Unit {
        var next = projection
        if next.is_opaque() {
            var position = self.fields.len()
            while position > 0usize {
                let field = self.fields[position - 1usize]
                if field.is_opaque() || field.is_dereference() {
                    if field.is_opaque() {
                        while self.fields.len() >= position { let _ = self.fields.pop() }
                    }
                    break
                }
                position -= 1usize
            }
        }
        if self.fields.len() > 0usize {
            let last = self.fields[self.fields.len() - 1usize]
            if last.is_slice() && (next.is_field() || next.is_slice()) {
                next = Projection(next.kind, next.index + last.index, next.count, next.ty)
                let _ = self.fields.pop()
            }
        }
        { let copied0 = next; self.fields.push(copied0) }
    }

    // Rebuilds the place through `project`, merging slice and opaque steps.
    pub fn canonical(): Place {
        var result = Place.at(self.root)
        for index in 0usize..self.fields.len() { result.project(self.fields[index]) }
        result
    }

    pub fn contains(read child: Place): bool {
        if self.root != child.root || self.fields.len() > child.fields.len() { return false }
        for index in 0usize..self.fields.len() {
            let a = self.fields[index]
            let b = child.fields[index]
            if a.is_opaque() || b.is_opaque() { return false }
            if a.same(b) { continue }
            if !a.is_slice() || b.is_dereference() { return false }
            let width = if b.is_slice() { b.count } else { 1u32 }
            if b.index < a.index || width > a.count || b.index - a.index > a.count - width { return false }
        }
        true
    }

    pub fn overlaps(read other: Place): bool {
        if self.root != other.root { return false }
        let length = if self.fields.len() < other.fields.len() { self.fields.len() } else { other.fields.len() }
        for index in 0usize..length {
            let a = self.fields[index]
            let b = other.fields[index]
            if a.is_opaque() || b.is_opaque() { return true }
            if a.same(b) { continue }
            if a.is_slice() || b.is_slice() {
                let a_end = a.index as u64 + (if a.is_slice() { a.count as u64 } else { 1u64 })
                let b_end = b.index as u64 + (if b.is_slice() { b.count as u64 } else { 1u64 })
                return (a.index as u64) < b_end && (b.index as u64) < a_end
            }
            return false
        }
        true
    }

    // Fields of a union share storage.
    pub fn overlaps_in(read types: TypeStore, root: TypeId, read other: Place): bool {
        if self.root != other.root { return false }
        let length = if self.fields.len() < other.fields.len() { self.fields.len() } else { other.fields.len() }
        for index in 0usize..length {
            if self.fields[index].same(other.fields[index]) { continue }
            let owner = self.prefix(index)
            if let present(ty) = projected_type(types, root, owner.fields.as_slice()),
                types.is_product(ty), types.product(ty).layout.union_type { return true }
            break
        }
        self.overlaps(other)
    }

    pub fn imprecise(): bool {
        for index in 0usize..self.fields.len() {
            if self.fields[index].is_opaque() { return true }
        }
        false
    }

    pub fn analysis_only(): bool {
        if self.imprecise() { return true }
        for index in 0usize..self.fields.len() {
            let field = self.fields[index]
            if field.is_field() && !field.ty.is_unknown() { return true }
        }
        false
    }
}

fn is_array(read types: TypeStore, ty: TypeId): bool {
    types.is_product(ty) && (if let AggregateKind.Array = types.product(ty).kind { true } else { false })
}

pub fn projected_type(read types: TypeStore, root: TypeId, read fields: [Projection]): TypeId? {
    if !types.contains(root) { return none }
    var current = root
    for position in 0usize..fields.len() {
        let projection = fields[position]
        if projection.is_opaque() {
            if !types.contains(projection.ty) { return none }
            current = projection.ty
        } else if projection.is_slice() {
            if !is_array(types, current) || !is_array(types, projection.ty) { return none }
            let source = read types.product(current)
            let target = read types.product(projection.ty)
            if source.components.is_empty() || target.components.is_empty() ||
                source.components[0usize].index != target.components[0usize].index ||
                target.fields.len() != projection.count as usize || projection.index as usize > source.fields.len() ||
                projection.count as usize > source.fields.len() - projection.index as usize { return none }
            current = projection.ty
        } else if projection.is_dereference() {
            if types.is_view(current) { current = types.view(current).payload }
            else if types.is_pointer(current) { current = types.pointer(current).payload }
            else { return none }
        } else if !projection.ty.is_unknown() && (types.is_slice(current) || is_array(types, current)) {
            let element = if types.is_slice(current) { types.slice(current).element } else {
                let prod = read types.product(current)
                if prod.components.is_empty() { return none }
                prod.components[0usize]
            }
            if projection.ty.index != element.index { return none }
            current = element
        } else {
            if !types.is_product(current) { return none }
            let record = read types.product(current)
            if projection.index as usize >= record.fields.len() { return none }
            current = record.fields[projection.index as usize].ty
            if !types.contains(current) { return none }
        }
    }
    present(current)
}

pub copy enum BorrowOp {
    Constant, Declare, Load, Store, Unary, Binary, Call, Phi, Construct, Project, Move,
    BorrowRead, BorrowMut, ReserveMut, Activate, ViewRead, ViewMut, ScopeExit, CatchCall,
    VariantConstruct, VariantTest, Panic, FunctionAddress, IndirectCall, ArrayBorrowRead,
    ArrayBorrowMut, ArrayRepeat, ArrayTake, CallableCoerce, EraseView, OwnerUnsize, ErasedUpcast,
    WitnessMethod, OpaqueRepack, UnsizeView, SliceLength, SliceBorrowRead, SliceBorrowMut, Cast,
    Machine, StorageWrite, DropPlace, Assembly, FeatureTest, TextLiteral, RawAddress
}

extend BorrowOp {
    // The operations whose result borrows its operand place.
    pub fn borrows(): bool {
        match self {
            BorrowOp.ErasedUpcast | BorrowOp.UnsizeView | BorrowOp.SliceBorrowRead | BorrowOp.SliceBorrowMut | BorrowOp.EraseView | BorrowOp.BorrowRead | BorrowOp.BorrowMut | BorrowOp.ReserveMut | BorrowOp.ViewRead | BorrowOp.ViewMut | BorrowOp.ArrayBorrowRead | BorrowOp.ArrayBorrowMut => true,
            _ => false
        }
    }

    // The operations that name a place the place tree must contain.
    pub fn names_place(): bool {
        match self {
            BorrowOp.RawAddress | BorrowOp.BorrowRead | BorrowOp.VariantTest | BorrowOp.BorrowMut | BorrowOp.ReserveMut | BorrowOp.ViewRead | BorrowOp.ArrayBorrowRead | BorrowOp.ArrayBorrowMut | BorrowOp.ArrayTake | BorrowOp.EraseView | BorrowOp.ErasedUpcast | BorrowOp.UnsizeView | BorrowOp.SliceLength | BorrowOp.SliceBorrowRead | BorrowOp.SliceBorrowMut | BorrowOp.ViewMut | BorrowOp.Load | BorrowOp.Move | BorrowOp.Store | BorrowOp.StorageWrite | BorrowOp.DropPlace | BorrowOp.Declare => true,
            _ => false
        }
    }
}

pub fn copy_projections(read items: [Projection]): List<Projection> {
    var result = List<Projection>()
    for index in 0usize..items.len() {
        let copied0 = items[index]
        result.push(copied0)
    }
    result
}

pub fn copy_sizes(read items: [usize]): List<usize> {
    var result = List<usize>()
    for index in 0usize..items.len() { result.push(items[index] + 0usize) }
    result
}

pub copy enum ValueAccess { Owned, Read, Mut }

// A value named by an instruction; `id` is absent for a literal or unit.
pub copy type BorrowValue { pub id: usize?; pub ty: TypeId; pub access: ValueAccess }

pub type BorrowInstruction {
    pub op: BorrowOp
    pub result: BorrowValue
    pub operands: List<BorrowValue>
    pub place: Place?
    pub callee: usize?
    pub span: Span
    // Source lexical scope active when this instruction was lowered.
    pub scope: usize
    // For a phi, the predecessor block of each operand.
    pub predecessors: List<usize>
    // The callee value of an indirect call.
    pub target: BorrowValue?
    // The intrinsic a `Machine` instruction performs.
    pub text: List<u8>
    // A scope, variant, field or constant element, by operation.
    pub number: i64
    pub type_arguments: List<TypeId>
    pub opaque_type: TypeId
    // A `Constant` that is the integer zero.
    pub zero_constant: bool
    // A const-generic parameter referenced by a `Constant`, evaluated during specialization.
    pub constant_parameter: TypeId
    // Concrete indirect-call / coercion target type substituted during specialization.
    pub indirect_type: TypeId
    // Evaluated full-precision integer/floating constant payload.
    pub numeric: NumericLiteral?
}

pub copy enum BorrowExit { None, Jump, Branch, Return, Unreachable, Suspend }

extend BorrowExit {
    pub fn continues(): bool {
        match self { BorrowExit.Jump | BorrowExit.Suspend => true, _ => false }
    }
}

pub type BorrowTerminator {
    pub kind: BorrowExit
    pub value: BorrowValue?
    pub first: usize
    pub second: usize
    pub span: Span
}

extend BorrowTerminator {
    pub fn successors(): List<usize> {
        var result = List<usize>()
        let branch = if let BorrowExit.Branch = self.kind { true } else { false }
        if self.kind.continues() || branch { { let copied0 = self.first; result.push(copied0) } }
        if branch { { let copied0 = self.second; result.push(copied0) } }
        result
    }
}

pub type BorrowBlock { pub instructions: List<BorrowInstruction>; pub exit: BorrowTerminator }

pub type BorrowLocal {
    pub name: List<u8>
    pub ty: TypeId
    pub mutable_binding: bool
    pub span: Span
    pub mode: ParameterMode
    pub scope: usize
    pub order: u32
    pub static_storage: bool
    // The static a `static_storage` local stands for.
    pub static_index: usize
}

// (source, target) parameters from `Within` bounds.
pub copy type WithinFlow { pub source: usize; pub target: usize }

pub type BorrowFunction {
    pub name: List<u8>
    pub result: TypeId
    pub parameters: usize
    pub locals: List<BorrowLocal>
    pub blocks: List<BorrowBlock>
    // Parent of each lexical scope; scope 0 is the function body.
    pub scope_parents: List<usize?>
    pub result_sources: List<usize>
    pub result_contents: List<usize>
    pub within_flows: List<WithinFlow>
    pub two_phase_receiver: bool
    pub indirect_contract: bool
    pub declaration_only: bool
    pub unsafe_function: bool
    pub span: Span
    // Number of value ids; origin ids for values are below it.
    pub values: usize
    // The declared function-pointer signature, or unknown.
    pub region_signature: TypeId
    pub constructor_self_slot: usize?
    // Access parameters whose views a called value cannot retain.
    pub call_local_parameters: List<usize>
    pub external: bool
    // Generic type/const parameters of a template function; empty for concrete functions.
    pub generic_parameters: List<TypeId>
    // Generic parameter positions that become view result sources when substituted with views.
    pub generic_result_sources: List<usize>
    pub exported_definition: bool
}

pub copy enum ConstantKind { Address, Aggregate, Repeat, Other }

// The view structure of a static's initializer.
pub type BorrowConstant {
    pub kind: ConstantKind
    pub ty: TypeId
    pub symbol: usize
    pub projections: List<u32>
    pub fields: List<BorrowConstant>
}

pub type BorrowStatic {
    pub name: List<u8>
    pub ty: TypeId
    pub mutable_binding: bool
    pub span: Span
    pub initializer: BorrowConstant?
}

pub copy type Destructor { pub ty: TypeId; pub function: usize }

pub type BorrowProgram {
    pub functions: List<BorrowFunction>
    pub statics: List<BorrowStatic>
    pub destructors: List<Destructor>
    pub entry: usize?
}
