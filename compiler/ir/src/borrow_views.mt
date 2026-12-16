// Where a type keeps views, and the other type-level queries of
// bootstrap/analysis/origins.cpp.
import alloc.vec.List
import super.borrow_ir.{ copy_projections }
import mettle_types.{ DataType, SliceBacking, TypeStore }
import mettle_types.store.records.{ AggregateKind, ParameterMode, TypeId }
import mettle_types.store.regions.{ RegionId, RegionKind }
import super.borrow_ir.{ BorrowFunction, BorrowInstruction, BorrowOp, Projection, projected_type }
import super.borrow_flow.Origins

// A projection path inside a value.
pub type Path { pub steps: List<Projection> }

extend Path {
    pub static fn root(): Path { Path(List<Projection>()) }

    pub static fn single(step: Projection): Path {
        var steps = List<Projection>()
        { let copied0 = step; steps.push(copied0) }
        Path(take steps)
    }

    pub fn len(): usize { self.steps.len() }
    pub fn is_empty(): bool { self.steps.is_empty() }
    pub fn duplicate(): Path { Path(copy_projections(self.steps.as_slice())) }

    pub fn same(read other: Path): bool {
        if self.steps.len() != other.steps.len() { return false }
        for index in 0usize..self.steps.len() {
            if !self.steps[index].same(other.steps[index]) { return false }
        }
        true
    }

    pub fn then(step: Projection): Path {
        var result = self.duplicate()
        { let copied0 = step; result.steps.push(copied0) }
        result
    }

    pub fn under(step: Projection): Path {
        var result = Path.single(step)
        for index in 0usize..self.steps.len() { { let copied0 = self.steps[index]; result.steps.push(copied0) } }
        result
    }

    pub fn joined(read tail: Path): Path {
        var result = self.duplicate()
        for index in 0usize..tail.steps.len() { { let copied0 = tail.steps[index]; result.steps.push(copied0) } }
        result
    }

    // The path without its first `count` steps.
    pub fn skip(count: usize): Path {
        var result = Path.root()
        for index in count..self.steps.len() { { let copied0 = self.steps[index]; result.steps.push(copied0) } }
        result
    }

    // Projection types identify opaque steps only, not the logical path.
    pub fn logical(): Path {
        var result = self.duplicate()
        for index in 0usize..result.steps.len() {
            let step = result.steps[index]
            result.steps[index] = Projection(step.kind, step.index, step.count, TypeId.unknown())
        }
        result
    }
}

// Whether a summary path pattern covers an actual path; an opaque step
// stands for any field.
pub fn return_path(read pattern: Path, read actual: Path): bool {
    if pattern.len() != actual.len() { return false }
    for index in 0usize..pattern.len() {
        let left = pattern.steps[index]
        let right = actual.steps[index]
        if !left.same(right) && !(left.is_opaque() && right.is_field()) && !(right.is_opaque() && left.is_field()) {
            return false
        }
    }
    true
}

pub type ViewPathEntry { pub path: Path; pub ty: TypeId }

fn owner_name(read spelled: [u8]): bool {
    let name = read spelled[..]
    name == b"alloc::boxed::Heap" || name == b"alloc::arc::Shared" || name == b"alloc::rc::LocalShared" ||
        name == b"alloc::boxed::Pinned" || name == b"alloc::arc::Pinned" || name == b"alloc::rc::Pinned"
}

pub fn owning_handle(ty: TypeId, read types: TypeStore): bool {
    if !types.is_product(ty) { return false }
    let origin = types.product(ty).generic_origin
    if origin.is_unknown() { return false }
    owner_name(types.product(origin).name.as_slice())
}

// True only when no value of `ty` can hold a view or loan: scalars, and products, slices and
// owning handles built only from such types. Pointers, parameters, erased and callable types
// are never view-free.
pub fn view_free(ty: TypeId, read types: TypeStore): bool {
    var active = List<TypeId>()
    view_free_in(ty, types, mut active)
}

fn native_backing_of(read types: TypeStore, ty: TypeId): SliceBacking? {
    let dt = DataType.Store(ty)
    if let present(backing) = types.text_backing_of(dt) { return present(backing) }
    if let present(backing) = types.mutable_bytes_of(dt) { return present(backing) }
    if let present((_, backing)) = types.tracked_slice_of(dt) { return present(backing) }
    if let present((_, backing)) = types.region_product_of(dt) { return present(backing) }
    if let present((_, backing)) = types.exclusive_byte_descriptor_of(dt) { return present(backing) }
    none
}

fn is_native_view_or_erased(read types: TypeStore, ty: TypeId): bool {
    let dt = DataType.Store(ty)
    types.erased_of(dt).is_present() || native_backing_of(types, ty).is_present() ||
        types.byte_slice_pointer_of(dt).is_present() || types.read_byte_product_of(dt).is_present()
}

fn view_free_in(ty: TypeId, read types: TypeStore, mut active: List<TypeId>): bool {
    if !types.contains(ty) { return false }
    for index in 0usize..active.len() {
        if active[index].index == ty.index { return true }
    }
    if is_native_view_or_erased(types, ty) { return false }
    if types.is_slice(ty) {
        { let copied0 = ty; active.push(copied0) }
        let free = view_free_in(types.slice(ty).element, types, mut active)
        let _ = active.pop()
        return free
    }
    if !types.is_product(ty) { return false }
    { let copied0 = ty; active.push(copied0) }
    var free = true
    if owning_handle(ty, types) {
        let arguments = read types.product(ty).generic_arguments
        for index in 0usize..arguments.len() {
            if free && !view_free_in(arguments[index], types, mut active) { free = false }
        }
    } else {
        let aggregate = read types.product(ty)
        for index in 0usize..aggregate.components.len() {
            if free && !view_free_in(aggregate.components[index], types, mut active) { free = false }
        }
        for index in 0usize..aggregate.fields.len() {
            if free && !view_free_in(aggregate.fields[index].ty, types, mut active) { free = false }
        }
        for index in 0usize..aggregate.generic_arguments.len() {
            if free && !view_free_in(aggregate.generic_arguments[index], types, mut active) { free = false }
        }
    }
    let _ = active.pop()
    free
}

// True when `ty` holds views and every one of them is a static view, so a value of it can
// return only static loans.
pub fn only_static_views(ty: TypeId, read types: TypeStore): bool {
    if view_paths(ty, types).is_empty() { return false }
    var active = List<TypeId>()
    static_only_in(ty, types, mut active, false)
}

// A declared product or enum with no region or type parameters can hold only static views:
// the frontend rejects any other. Views and erased values written into its fields may still
// carry no region of their own here.
fn static_only_in(ty: TypeId, read types: TypeStore, mut active: List<TypeId>, region_free: bool): bool {
    if !types.contains(ty) { return false }
    for index in 0usize..active.len() {
        if active[index].index == ty.index { return true }
    }
    if types.is_view(ty) {
        let lifetime = types.view(ty).lifetime
        return static_region(types, lifetime) || (region_free && lifetime.is_unspecified())
    }
    if types.is_erased(ty) {
        let bound = types.erased(ty).bound
        return static_region(types, bound) || (region_free && bound.is_unspecified())
    }
    let dt = DataType.Store(ty)
    if types.erased_of(dt).is_present() || types.byte_slice_pointer_of(dt).is_present() || types.read_byte_product_of(dt).is_present() {
        return region_free
    }
    if let present(backing) = native_backing_of(types, ty) {
        return match backing {
            SliceBacking.Static => true,
            SliceBacking.Anonymous => region_free,
            _ => false
        }
    }
    if types.is_slice(ty) {
        { let copied0 = ty; active.push(copied0) }
        let fixed = static_only_in(types.slice(ty).element, types, mut active, region_free)
        let _ = active.pop()
        return fixed
    }
    if !types.is_product(ty) { return true }
    { let copied0 = ty; active.push(copied0) }
    let aggregate = read types.product(ty)
    var fixed = true
    if is_kind(types, ty, AggregateKind.Coroutine) || aggregate.name.as_slice() == b"Coroutine" {
        fixed = false
    } else if owning_handle(ty, types) && !aggregate.generic_arguments.is_empty() {
        fixed = static_only_in(aggregate.generic_arguments[0usize], types, mut active, region_free)
    } else if is_kind(types, ty, AggregateKind.Array) && !aggregate.array_count.is_unknown() && !aggregate.components.is_empty() {
        fixed = static_only_in(aggregate.components[0usize], types, mut active, region_free)
    } else {
        let declared = region_free || ((is_kind(types, ty, AggregateKind.Product) || is_kind(types, ty, AggregateKind.Enumeration))
            && aggregate.region_arguments.is_empty() && aggregate.region_origin.is_unknown() && aggregate.generic_arguments.is_empty())
        for index in 0usize..aggregate.fields.len() {
            if fixed && !static_only_in(aggregate.fields[index].ty, types, mut active, declared) { fixed = false }
        }
        for index in 0usize..aggregate.generic_arguments.len() {
            if fixed && !static_only_in(aggregate.generic_arguments[index], types, mut active, region_free) { fixed = false }
        }
    }
    let _ = active.pop()
    fixed
}

// Whether one view path's type is a view (or erased value) bounded by the static region.
pub fn static_view(read types: TypeStore, ty: TypeId): bool {
    if types.is_view(ty) || types.is_erased(ty) {
        return static_region(types, view_or_erased_region(types, ty))
    }
    if let present(SliceBacking.Static) = native_backing_of(types, ty) { return true }
    false
}

fn is_kind(read types: TypeStore, ty: TypeId, kind: AggregateKind): bool {
    types.is_product(ty) && mettle_types.store.records.same_aggregate(types.product(ty).kind, kind)
}

// A large array keeps no per-element fields.
pub fn compact_array(read types: TypeStore, ty: TypeId): bool {
    is_kind(types, ty, AggregateKind.Array) && types.product(ty).fields.is_empty() && !types.product(ty).components.is_empty()
}

pub fn view_paths(ty: TypeId, read types: TypeStore): List<ViewPathEntry> {
    var result = List<ViewPathEntry>()
    var active = List<TypeId>()
    var path = Path.root()
    visit_views(ty, types, mut active, mut path, mut result)
    result
}

fn visit_nested(step: Projection, next: TypeId, read types: TypeStore, mut active: List<TypeId>, mut path: Path,
    mut result: List<ViewPathEntry>): Unit {
    { let copied0 = step; path.steps.push(copied0) }
    visit_views(next, types, mut active, mut path, mut result)
    let _ = path.steps.pop()
}

fn visit_views(current: TypeId, read types: TypeStore, mut active: List<TypeId>, mut path: Path,
    mut result: List<ViewPathEntry>): Unit {
    if !types.contains(current) { return }
    for index in 0usize..active.len() {
        if active[index].index == current.index { return }
    }
    // The hidden contents of an erased type or native reverse-map view retain
    // loans even after lifetime erasure or product lowering.
    if types.is_view(current) || types.is_erased(current) || is_native_view_or_erased(types, current) {
        result.push(ViewPathEntry(path.duplicate(), current))
        return
    }
    { let copied0 = current; active.push(copied0) }
    if types.is_slice(current) {
        let element = types.slice(current).element
        visit_nested(Projection.opaque(element), element, types, mut active, mut path, mut result)
    } else if types.is_product(current) {
        let aggregate = read types.product(current)
        if is_kind(types, current, AggregateKind.Array) && !aggregate.array_count.is_unknown() && !aggregate.components.is_empty() {
            let element = aggregate.components[0usize]
            visit_nested(Projection.opaque(element), element, types, mut active, mut path, mut result)
        } else if is_kind(types, current, AggregateKind.Coroutine) && aggregate.components.len() > 1usize {
            let inner = aggregate.components[1usize]
            visit_nested(Projection.opaque(inner), inner, types, mut active, mut path, mut result)
        } else if owning_handle(current, types) && !aggregate.generic_arguments.is_empty() {
            visit_views(aggregate.generic_arguments[0usize], types, mut active, mut path, mut result)
        } else {
            let prior = result.len()
            // Payload fields retain their type even inside opaque generic storage.
            for index in 0usize..aggregate.fields.len() {
                let field = aggregate.fields[index].ty
                visit_nested(Projection.element(index as u32, field), field, types, mut active, mut path, mut result)
            }
            if result.len() == prior && !aggregate.generic_origin.is_unknown() {
                for index in 0usize..aggregate.generic_arguments.len() {
                    visit_views(aggregate.generic_arguments[index], types, mut active, mut path, mut result)
                }
            }
        }
    }
    let _ = active.pop()
}

fn region_named(read types: TypeStore, lifetime: RegionId, read name: [u8]): bool {
    types.regions.contains(lifetime) && types.regions.get(lifetime).name.as_slice() == name
}

pub fn view_region_is(read types: TypeStore, view: TypeId, read name: [u8]): bool {
    types.is_view(view) && region_named(types, types.view(view).lifetime, name)
}

fn view_or_erased_region(read types: TypeStore, ty: TypeId): RegionId {
    if types.is_view(ty) { return types.view(ty).lifetime }
    if types.is_erased(ty) { return types.erased(ty).bound }
    RegionId.unspecified()
}

fn static_region(read types: TypeStore, lifetime: RegionId): bool {
    types.regions.contains(lifetime) && (if let RegionKind.Static = types.regions.get(lifetime).kind { true } else { false })
}

type PathFlag { path: Path; flag: bool }
copy type PayloadFlag { declaration: u32; flag: bool }

fn add_declared(declared: TypeId, field: u32?, read types: TypeStore, mut paths: List<PathFlag>,
    mut payloads: List<PayloadFlag>): Unit {
    let entries = view_paths(declared, types)
    for index in 0usize..entries.len() {
        let ty = entries[index].ty
        let payload = types.is_erased(ty) && static_region(types, types.erased(ty).bound)
        if types.is_erased(ty) {
            let declaration = types.erased(ty).declaration
            var found = false
            for at in 0usize..payloads.len() {
                if payloads[at].declaration == declaration {
                    payloads[at].flag = payloads[at].flag && payload
                    found = true
                }
            }
            if !found { payloads.push(PayloadFlag(declaration, payload)) }
        }
        let path = if let present(position) = field { entries[index].path.under(Projection.field(position)) } else { entries[index].path.duplicate() }
        let logical = path.logical()
        var found = false
        for at in 0usize..paths.len() {
            if paths[at].path.same(logical) {
                paths[at].flag = paths[at].flag && payload
                found = true
            }
        }
        if !found { paths.push(PathFlag(take logical, payload)) }
    }
}

// Result paths whose erased payload is declared `static`.
pub fn contents_only_result_paths(read function: BorrowFunction, read types: TypeStore): List<Path> {
    var result = List<Path>()
    if !types.is_callable(function.region_signature) { return result }
    var declared = List<PathFlag>()
    // Regional products may lower to a different shape; their payloads match by
    // erased declaration, static only if every declared occurrence is.
    var payloads = List<PayloadFlag>()
    let signature = read types.callable(function.region_signature)
    if signature.error.is_unknown() {
        add_declared(signature.result, none, types, mut declared, mut payloads)
    } else if is_kind(types, function.result, AggregateKind.Outcome) {
        add_declared(signature.result, present(1u32), types, mut declared, mut payloads)
        add_declared(signature.error, present(2u32), types, mut declared, mut payloads)
    }
    let entries = view_paths(function.result, types)
    for index in 0usize..entries.len() {
        let logical = entries[index].path.logical()
        var matched = false
        for at in 0usize..declared.len() {
            if declared[at].path.same(logical) {
                matched = true
                if declared[at].flag { result.push(entries[index].path.duplicate()) }
            }
        }
        let ty = entries[index].ty
        if !matched && types.is_erased(ty) {
            let declaration = types.erased(ty).declaration
            for at in 0usize..payloads.len() {
                if payloads[at].declaration == declaration && payloads[at].flag { result.push(entries[index].path.duplicate()) }
            }
        }
    }
    result
}

fn uncertain(read types: TypeStore, lifetime: RegionId): bool {
    if !types.regions.contains(lifetime) { return true }
    match types.regions.get(lifetime).kind {
        RegionKind.Unspecified | RegionKind.Inference | RegionKind.Intersection => true,
        _ => false
    }
}

fn listed(read regions: List<RegionId>, lifetime: RegionId): bool {
    for index in 0usize..regions.len() {
        if regions[index].index == lifetime.index { return true }
    }
    false
}

// Per parameter, the input paths a `static` result payload may still come from.
pub fn static_input_contents(read function: BorrowFunction, read types: TypeStore): List<List<Path>> {
    var result = List<List<Path>>()
    if !types.is_callable(function.region_signature) { return result }
    let signature = read types.callable(function.region_signature)
    if signature.parameters.len() != function.parameters { return result }
    var possible = List<RegionId>()
    var pending = List<RegionId>()
    for index in 0usize..types.regions.len() {
        let lifetime = RegionId(index as u32)
        if static_region(types, lifetime) {
            { let copied0 = lifetime; possible.push(copied0) }
            { let copied0 = lifetime; pending.push(copied0) }
        }
    }
    for index in 0usize..signature.region_requirements.len() {
        let shorter = signature.region_requirements[index].shorter
        if uncertain(types, shorter) && !listed(possible, shorter) {
            { let copied0 = shorter; possible.push(copied0) }
            { let copied0 = shorter; pending.push(copied0) }
        }
    }
    while let present(lifetime) = pending.pop() {
        for index in 0usize..signature.region_requirements.len() {
            let requirement = signature.region_requirements[index]
            if requirement.shorter.index != lifetime.index { continue }
            if !listed(possible, requirement.longer) {
                { let copied0 = requirement.longer; possible.push(copied0) }
                { let copied0 = requirement.longer; pending.push(copied0) }
            }
        }
    }
    for source in 0usize..function.parameters {
        var paths = List<Path>()
        let entries = view_paths(signature.parameters[source].ty, types)
        for index in 0usize..entries.len() {
            let lifetime = view_or_erased_region(types, entries[index].ty)
            if uncertain(types, lifetime) || listed(possible, lifetime) { paths.push(entries[index].path.logical()) }
        }
        result.push(take paths)
    }
    result
}

// The source path of a value repacked between a concrete and an opaque type.
pub fn repack_path(read types: TypeStore, source: TypeId, target: TypeId, read path: Path, opaque: TypeId): Path {
    if source.index == target.index { return path.duplicate() }
    if source.index == opaque.index && types.is_product(source) && !types.product(source).fields.is_empty() {
        let inner = repack_path(types, types.product(source).fields[0usize].ty, target, path, opaque)
        return inner.under(Projection.field(0u32))
    }
    if target.index == opaque.index && types.is_product(target) && !types.product(target).fields.is_empty() {
        if path.is_empty() { return Path.root() }
        let rest = path.skip(1usize)
        return repack_path(types, source, types.product(target).fields[0usize].ty, rest, opaque)
    }
    if !path.is_empty() && types.is_product(source) && types.is_product(target) {
        let field = path.steps[0usize]
        if (field.index as usize) < types.product(source).fields.len() &&
            (field.index as usize) < types.product(target).fields.len() {
            let rest = path.skip(1usize)
            let inner = repack_path(types, types.product(source).fields[field.index as usize].ty,
                types.product(target).fields[field.index as usize].ty, rest, opaque)
            return inner.under(field)
        }
    }
    path.duplicate()
}

pub fn interior_storage(read types: TypeStore, ty: TypeId): bool {
    is_kind(types, ty, AggregateKind.Cell) || is_kind(types, ty, AggregateKind.RefCell)
}

pub fn guard_authority(read types: TypeStore, root: TypeId, read path: Path): bool {
    if path.is_empty() || !path.steps[path.len() - 1usize].same(Projection.field(0u32)) { return false }
    var owner_path = path.duplicate()
    let _ = owner_path.steps.pop()
    let present(owner) = projected_type(types, root, owner_path.steps.as_slice()) else { return false }
    is_kind(types, owner, AggregateKind.Ref) || is_kind(types, owner, AggregateKind.RefMut)
}

fn cleanup_uses(read types: TypeStore, ty: TypeId): bool {
    let record = read types.product(ty)
    record.has_destructor || (if let mettle_types.store.records.NativeCleanup.None = record.native_cleanup { false } else { true })
}

pub fn suppresses_cleanup(read types: TypeStore, ty: TypeId): bool {
    is_kind(types, ty, AggregateKind.Uninit) || is_kind(types, ty, AggregateKind.ManualDrop) ||
        is_kind(types, ty, AggregateKind.Atomic)
}

// Whether dropping a value of `root` can read the view at `path`.
pub fn destructor_uses(read types: TypeStore, root: TypeId, read path: Path, constructed_root: bool = true): bool {
    var ty = root
    var constructed = constructed_root
    for index in 0usize..path.len() {
        let step = path.steps[index]
        if suppresses_cleanup(types, ty) { return false }
        if constructed && types.is_product(ty) && cleanup_uses(types, ty) { return true }
        if step.is_opaque() || (step.is_field() && !step.ty.is_unknown()) {
            ty = step.ty
            constructed = true
            continue
        }
        if !types.is_product(ty) { return false }
        if is_kind(types, ty, AggregateKind.Array) && !types.product(ty).array_count.is_unknown() &&
            !types.product(ty).components.is_empty() {
            ty = types.product(ty).components[0usize]
        }
        if !types.is_product(ty) { return false }
        if constructed && cleanup_uses(types, ty) { return true }
        if step.index as usize >= types.product(ty).fields.len() { return false }
        ty = types.product(ty).fields[step.index as usize].ty
        constructed = true
    }
    constructed && !suppresses_cleanup(types, ty) && types.is_product(ty) && cleanup_uses(types, ty)
}

pub copy type TypePair { pub from: TypeId; pub to: TypeId }

fn pair_types(from: TypeId, to: TypeId, read types: TypeStore, mut result: List<TypePair>): Unit {
    if from.index == to.index { return }
    for index in 0usize..result.len() {
        if result[index].from.index == from.index { return }
    }
    result.push(TypePair(from, to))
    if types.is_view(from) && types.is_view(to) {
        pair_types(types.view(from).payload, types.view(to).payload, types, mut result)
    }
    if types.is_slice(from) && types.is_slice(to) {
        pair_types(types.slice(from).element, types.slice(to).element, types, mut result)
    }
    if types.is_product(from) && types.is_product(to) {
        let a = read types.product(from)
        let b = read types.product(to)
        for index in 0usize..a.components.len() {
            if index < b.components.len() { pair_types(a.components[index], b.components[index], types, mut result) }
        }
        for index in 0usize..a.generic_arguments.len() {
            if index < b.generic_arguments.len() {
                pair_types(a.generic_arguments[index], b.generic_arguments[index], types, mut result)
            }
        }
        if a.fields.len() == b.fields.len() {
            for index in 0usize..a.fields.len() { pair_types(a.fields[index].ty, b.fields[index].ty, types, mut result) }
        }
    }
    if types.is_erased(from) && types.is_erased(to) {
        let a = read types.erased(from)
        let b = read types.erased(to)
        for index in 0usize..a.arguments.len() {
            if index < b.arguments.len() { pair_types(a.arguments[index], b.arguments[index], types, mut result) }
        }
    }
}

// How a callee's parameter and result types read at one call.
pub fn call_types(read callee: BorrowFunction, read call: BorrowInstruction, read types: TypeStore): List<TypePair> {
    var result = List<TypePair>()
    for index in 0usize..callee.parameters {
        if index < call.operands.len() { pair_types(callee.locals[index].ty, call.operands[index].ty, types, mut result) }
    }
    if let BorrowOp.CatchCall = call.op {} else { pair_types(callee.result, call.result.ty, types, mut result) }
    result
}

// A path with its projection types rewritten for one call.
pub fn rebased(read path: Path, read pairs: List<TypePair>): Path {
    var result = path.duplicate()
    for index in 0usize..result.steps.len() {
        let step = result.steps[index]
        for at in 0usize..pairs.len() {
            if pairs[at].from.index == step.ty.index {
                result.steps[index] = Projection(step.kind, step.index, step.count, pairs[at].to)
                break
            }
        }
    }
    result
}

// The origins a value may carry, by view path.
pub type PathOrigins { pub path: Path; pub sources: Origins }
pub type ViewOrigins { pub entries: List<PathOrigins> }

extend ViewOrigins {
    pub static fn empty(): ViewOrigins { ViewOrigins(List<PathOrigins>()) }

    pub static fn root(sources: usize): ViewOrigins {
        var result = ViewOrigins.empty()
        result.entries.push(PathOrigins(Path.root(), Origins.single(sources)))
        result
    }

    pub fn is_empty(): bool { self.entries.is_empty() }

    pub fn find(read path: Path): usize? {
        for index in 0usize..self.entries.len() {
            if self.entries[index].path.same(path) { return present(index + 0usize) }
        }
        none
    }

    // The entry for a path, created empty if absent.
    pub mut fn at(read path: Path): usize {
        if let present(index) = self.find(path) { return index }
        self.entries.push(PathOrigins(path.duplicate(), Origins.empty()))
        self.entries.len() - 1usize
    }

    pub mut fn add(read path: Path, read sources: Origins): bool {
        let before = self.entries.len()
        let index = self.at(path)
        let grown = self.entries[index].sources.join(sources)
        grown || before != self.entries.len()
    }

    pub mut fn insert(read path: Path, id: usize): Unit {
        let index = self.at(path)
        let _ = { let copied0 = id; self.entries[index].sources.insert(copied0) }
    }

    pub mut fn join(read other: ViewOrigins): bool {
        var changed = false
        for index in 0usize..other.entries.len() {
            if self.add(other.entries[index].path, other.entries[index].sources) { changed = true }
        }
        changed
    }

    pub fn flatten(): Origins {
        var result = Origins.empty()
        for index in 0usize..self.entries.len() { let _ = result.join(self.entries[index].sources) }
        result
    }

    pub fn get(read path: Path): Origins {
        if let present(index) = self.find(path) { return self.entries[index].sources.duplicate() }
        Origins.empty()
    }

    pub fn duplicate(): ViewOrigins {
        var result = ViewOrigins.empty()
        for index in 0usize..self.entries.len() {
            result.entries.push(PathOrigins(self.entries[index].path.duplicate(), self.entries[index].sources.duplicate()))
        }
        result
    }
}
