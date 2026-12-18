// Which loans each value and place may carry: a port of `origins` in
// bootstrap/analysis/origins.cpp. Every instruction must name a distinct result
// value id, including instructions that produce nothing.
import alloc.vec.List
import super.borrow_ir.{ copy_projections, copy_sizes }
import nylon_foundation.Span
import nylon_types.TypeStore
import nylon_types.store.records.{ AggregateKind, ParameterMode, TypeId, cell_payload_field, same_aggregate }
import super.borrow_ir.{ BorrowConstant, BorrowExit, BorrowFunction, BorrowInstruction, BorrowOp, BorrowProgram,
    BorrowValue, ConstantKind, Place, Projection, ValueAccess, projected_type }
import super.borrow_flow.{ Loan, LoanTable, Memory, Origins, PlaceSet, Target, ViewEffects, cyclic_blocks, overwrites,
    retain_within, reverse_postorder }
import super.borrow_check.{ ACTIVE_LOAN_LIMIT, Escape, ExternalSource, OriginFacts, Point }
import super.borrow_views.{ Path, TypePair, view_free, only_static_views, ViewOrigins, ViewPathEntry, call_types, compact_array,
    contents_only_result_paths, destructor_uses, guard_authority, interior_storage, owning_handle, rebased, repack_path,
    return_path, static_input_contents, suppresses_cleanup, view_paths, view_region_is }
import super.borrow_effects.{ FunctionEffects, PathEffects, same_places }

pub const TYPE_DEPTH_LIMIT: usize = 256usize

pub type AnalysisLimit { pub span: Span }

pub type OriginResult {
    pub facts: OriginFacts
    pub effects: FunctionEffects
    // Callees whose summaries this function consulted.
    pub reads: Origins
}

type ExternalPlace { root: i64; place: Place }
type ExternalContent { key: Place; id: usize }
type IdKey { value: usize; place: Place; id: usize }
copy type Definition { block: usize; index: usize }

type State {
    loans: LoanTable
    points: List<List<Point>>
    values: List<ViewOrigins>
    returns: List<Origins>
    stored_in: List<Origins>
    external_sources: List<ExternalSource>
    external_places: List<ExternalPlace>
    external_contents: List<ExternalContent>
    escapes: List<Escape>
    effects: FunctionEffects
    memory: Memory
    bases: List<Place>
    effect_ids: List<IdKey>
    wild_ids: List<IdKey>
    // Origin ids each instruction introduces, by its result value.
    created: List<List<usize>>
    definitions: List<Definition?>
    synthetic: usize
    next_external: i64
    changed: bool
    reads: Origins
}

fn value_id(value: BorrowValue): usize {
    let present(id) = value.id else { panic("borrow instruction without a value id") }
    id
}

fn value_of(read state: State, value: BorrowValue): ViewOrigins {
    if let present(id) = value.id, id < state.values.len() { return state.values[id].duplicate() }
    ViewOrigins.empty()
}

fn flat(read state: State, value: BorrowValue): Origins {
    let origins = value_of(state, value)
    origins.flatten()
}

fn ancestors(read state: State, read origins: Origins): Origins { state.loans.ancestors(origins) }

fn copy_targets(read targets: List<Target>): List<Target> {
    var result = List<Target>()
    for index in 0usize..targets.len() { result.push(targets[index].duplicate()) }
    result
}

fn same_origins(read left: Origins, read right: Origins): bool {
    if left.len() != right.len() { return false }
    for index in 0usize..left.len() {
        if left.items[index] != right.items[index] { return false }
    }
    true
}

fn add_target(mut targets: List<Target>, read target: Target): Unit {
    for index in 0usize..targets.len() {
        if targets[index].place.same(target.place) && same_origins(targets[index].authority, target.authority) { return }
    }
    targets.push(target.duplicate())
}

fn add_targets(mut targets: List<Target>, read more: List<Target>): Unit {
    for index in 0usize..more.len() { add_target(mut targets, more[index]) }
}

fn single_precise(read targets: List<Target>): bool { targets.len() == 1usize && !targets[0usize].place.imprecise() }

fn loan_is_mut(read state: State, id: usize): bool {
    if let present(loan) = state.loans.find(id) { loan.exclusive } else { false }
}

fn view_is_mut(read types: TypeStore, ty: TypeId): bool {
    if types.is_view(ty) {
        return if let ParameterMode.Mut = types.view(ty).mode { true } else { false }
    }
    let dt = nylon_types.DataType.Store(ty)
    if types.mutable_bytes_of(dt).is_present() || types.exclusive_byte_descriptor_of(dt).is_present() {
        return true
    }
    if let present(access) = types.byte_slice_pointer_of(dt) {
        return if let nylon_types.PointerAccess.Mut = access { true } else { false }
    }
    false
}

fn is_kind(read types: TypeStore, ty: TypeId, kind: AggregateKind): bool {
    types.is_product(ty) && same_aggregate(types.product(ty).kind, kind)
}

fn is_sum(read types: TypeStore, ty: TypeId): bool {
    is_kind(types, ty, AggregateKind.Enumeration) || is_kind(types, ty, AggregateKind.Optional) ||
        is_kind(types, ty, AggregateKind.Outcome)
}

fn view_payload(read types: TypeStore, ty: TypeId): TypeId {
    if types.is_view(ty) { types.view(ty).payload } else { TypeId.unknown() }
}

fn reference_mode(mode: ParameterMode): bool {
    match mode { ParameterMode.Read | ParameterMode.Mut => true, _ => false }
}

fn contains_size(read values: List<usize>, value: usize): bool {
    for index in 0usize..values.len() {
        if values[index] == value { return true }
    }
    false
}

fn contains_path(read paths: List<Path>, read path: Path): bool {
    for index in 0usize..paths.len() {
        if paths[index].same(path) { return true }
    }
    false
}

fn with_fields(root: i64, read path: Path): Place { Place(root, copy_projections(path.steps.as_slice())) }

fn append(mut place: Place, read path: Path): Unit {
    for index in 0usize..path.len() { place.project(path.steps[index]) }
}

fn path_of(read place: Place, from: usize): Path {
    var path = Path.root()
    for index in from..place.fields.len() { { let copied0 = place.fields[index]; path.steps.push(copied0) } }
    path
}

fn destructor_of(read program: BorrowProgram, ty: TypeId): usize? {
    for index in 0usize..program.destructors.len() {
        if program.destructors[index].ty.index == ty.index { return present(program.destructors[index].function + 0usize) }
    }
    none
}

// Whether dropping a value of this type runs a destructor anywhere inside it.
fn destructor_tree(read types: TypeStore, ty: TypeId, depth: usize): bool {
    if depth > TYPE_DEPTH_LIMIT || !types.is_product(ty) || suppresses_cleanup(types, ty) { return false }
    if types.product(ty).has_destructor { return true }
    for field in 0usize..types.product(ty).fields.len() {
        if destructor_tree(types, types.product(ty).fields[field].ty, depth + 1usize) { return true }
    }
    false
}

fn cleanup_location(read function: BorrowFunction, read types: TypeStore, read location: Place): bool {
    let root = location.root as usize
    let constructed = if let present(slot) = function.constructor_self_slot { slot != root } else { true }
    let path = path_of(location, 0usize)
    destructor_uses(types, function.locals[root].ty, path, constructed)
}

fn external_place(read state: State, root: i64): Place {
    for index in 0usize..state.external_places.len() {
        if state.external_places[index].root == root { return state.external_places[index].place.duplicate() }
    }
    panic("unknown external storage root")
}

fn external_parameter(read state: State, root: i64): usize? {
    for index in 0usize..state.external_sources.len() {
        if state.external_sources[index].root == root { return present(state.external_sources[index].parameter + 0usize) }
    }
    none
}

// The parameter-relative spelling of a place in external storage.
fn relative_place(read state: State, read place: Place): Place {
    var source = external_place(state, place.root)
    let path = path_of(place, 0usize)
    append(mut source, path)
    source
}

fn new_id(mut state: State): usize {
    let id = state.synthetic
    state.synthetic += 1usize
    id
}

// The loan standing for whatever storage a parameter's view at `key` refers to.
fn external_loan(mut state: State, read types: TypeStore, read key: Place, ty: TypeId, parameter: usize?): usize {
    for index in 0usize..state.external_contents.len() {
        if state.external_contents[index].key.same(key) { return state.external_contents[index].id + 0usize }
    }
    let id = new_id(mut state)
    state.loans.ensure(id)
    let exclusive = types.is_view(ty) && view_is_mut(types, ty)
    state.loans.items[id].exclusive = exclusive
    state.loans.items[id].interior_root = types.is_view(ty) && !exclusive && interior_storage(types, types.view(ty).payload)
    state.loans.items[id].parameter = parameter
    let root = state.next_external
    state.next_external -= 1i64
    if let present(slot) = parameter { state.external_sources.push(ExternalSource(root, slot)) }
    var relative = if key.root >= 0i64 { Place.at(key.root) } else { external_place(state, key.root) }
    let path = path_of(key, 0usize)
    append(mut relative, path)
    relative.fields.push(Projection.dereference())
    state.external_places.push(ExternalPlace(root, take relative))
    let target = Target(Place.at(root), Origins.single(id))
    state.loans.items[id].targets.push(take target)
    state.external_contents.push(ExternalContent(key.duplicate(), id))
    id
}

// The places `raw` may denote, following the views it passes through.
fn resolve(mut state: State, read function: BorrowFunction, read types: TypeStore, read raw: Place,
    mut uses: Origins): List<Target> {
    var targets = List<Target>()
    targets.push(Target(state.bases[raw.root as usize].duplicate(), Origins.empty()))
    var current = function.locals[raw.root as usize].ty
    for position in 0usize..raw.fields.len() {
        let projection = raw.fields[position]
        if !projection.is_dereference() {
            if !projection.ty.is_unknown() {
                current = projection.ty
            } else if types.is_product(current) && (projection.index as usize) < types.product(current).fields.len() {
                current = types.product(current).fields[projection.index as usize].ty
            }
            var next = List<Target>()
            for index in 0usize..targets.len() {
                var target = targets[index].duplicate()
                target.place.project(projection)
                add_target(mut next, target)
            }
            targets = take next
            continue
        }
        var next = List<Target>()
        for index in 0usize..targets.len() {
            let target = targets[index].duplicate()
            var sources = state.memory.contents(target.place)
            if sources.is_empty() && target.place.root < 0i64 {
                var parameter: usize? = if (raw.root as usize) < function.parameters { present(raw.root as usize) } else { none }
                let authority = ancestors(state, target.authority)
                for at in 0usize..authority.len() {
                    if let present(loan) = state.loans.find(authority.items[at]), let present(slot) = loan.parameter {
                        parameter = present(slot)
                    }
                }
                let id = external_loan(mut state, types, target.place, current, parameter)
                let _ = { let copied0 = id; sources.insert(copied0) }
            }
            let _ = uses.join(sources)
            for at in 0usize..sources.len() {
                let id = sources.items[at]
                let present(loan) = state.loans.find(id) else { continue }
                let referents = copy_targets(loan.targets)
                for r in 0usize..referents.len() {
                    var referent = referents[r].duplicate()
                    if target.place.imprecise() { referent.place.project(Projection.opaque(view_payload(types, current))) }
                    let _ = { let copied0 = id; referent.authority.insert(copied0) }
                    let is_view = types.is_view(current)
                    // A precise exclusive-view slot contains only one origin.
                    if is_view && view_is_mut(types, current) && !target.place.imprecise() {
                        let stored = state.memory.get(target.place)
                        if same_origins(stored, sources) { let _ = referent.authority.join(sources) }
                    }
                    // A shared view copied out of a precisely known slot stands
                    // alone; behind an imprecise place the container's exclusive
                    // authority is what the read goes through.
                    if !is_view || view_is_mut(types, current) || target.place.imprecise() {
                        let _ = referent.authority.join(target.authority)
                    }
                    add_target(mut next, referent)
                }
            }
        }
        targets = take next
        // A raw pointer's pointee has no further view type to follow.
        if !types.is_view(current) { return targets }
        current = types.view(current).payload
    }
    targets
}

// A raw pointer does not carry loans: a view read through one is backed by the
// object that owns the pointer, so cut the place at the last view.
fn view_backing(read function: BorrowFunction, read types: TypeStore, read place: Place): Place {
    var ty = function.locals[place.root as usize].ty
    var kept = 0usize
    for index in 0usize..place.fields.len() {
        let projection = place.fields[index]
        if projection.is_opaque() { return place.duplicate() }
        if projection.is_dereference() {
            if !types.is_view(ty) {
                if owning_handle(ty, types) && !types.product(ty).generic_arguments.is_empty() {
                    ty = types.product(ty).generic_arguments[0usize]
                    kept = index + 1usize
                    continue
                }
                return place.prefix(kept)
            }
            ty = types.view(ty).payload
            kept = index + 1usize
        } else if !projection.ty.is_unknown() {
            ty = projection.ty
        } else if types.is_product(ty) && (projection.index as usize) < types.product(ty).fields.len() {
            ty = types.product(ty).fields[projection.index as usize].ty
        } else {
            return place.duplicate()
        }
    }
    place.duplicate()
}

// A store of `value` into `targets`: writes into external storage are effects,
// and views stored in caller-owned or static storage must not escape.
fn record(mut state: State, read function: BorrowFunction, read targets: List<Target>, read value: ViewOrigins,
    span: Span): Unit {
    for t in 0usize..targets.len() {
        let place = targets[t].place.duplicate()
        if place.root >= 0i64 {
            if function.locals[place.root as usize].static_storage {
                for e in 0usize..value.entries.len() {
                    state.escapes.push(Escape(value.entries[e].sources.duplicate(), span))
                }
            }
            continue
        }
        for e in 0usize..value.entries.len() {
            var destination = relative_place(state, place)
            append(mut destination, value.entries[e].path)
            let sources = value.entries[e].sources.duplicate()
            record_sources(mut state, destination, sources, false)
            let all = ancestors(state, sources)
            record_sources(mut state, destination, all, true)
            state.escapes.push(Escape(take sources, span))
        }
    }
}

fn record_sources(mut state: State, read destination: Place, read sources: Origins, dependency: bool): Unit {
    for s in 0usize..sources.len() {
        let present(loan) = state.loans.find(sources.items[s]) else { continue }
        let referents = copy_targets(loan.targets)
        for r in 0usize..referents.len() {
            if referents[r].place.root >= 0i64 { continue }
            let source = relative_place(state, referents[r].place)
            if dependency { let _ = state.effects.write_dependencies.add(destination, source) } else { let _ = state.effects.writes.add(destination, source) }
        }
    }
}

fn keyed_id(mut keys: List<IdKey>, value: usize, read place: Place, mut synthetic: usize): usize {
    for index in 0usize..keys.len() {
        if keys[index].value == value && keys[index].place.same(place) { return keys[index].id + 0usize }
    }
    let id = synthetic
    synthetic += 1usize
    keys.push(IdKey(value, place.duplicate(), id))
    id
}

fn find_id(read keys: List<IdKey>, value: usize, read place: Place): usize? {
    for index in 0usize..keys.len() {
        if keys[index].value == value && keys[index].place.same(place) { return present(keys[index].id + 0usize) }
    }
    none
}

// The callee's formal place inside a destructor, spelled from the dropped place.
fn destructor_actual(read types: TypeStore, read place: Place, ty: TypeId, read formal: Place): Place {
    var skip = 0usize
    let is_pinned = types.is_product(ty) && !types.product(ty).layout.pinned_fields.is_empty()
    if is_pinned && formal.fields.len() >= 2usize && formal.fields[0usize].same(Projection.field(0u32)) &&
        formal.fields[1usize].is_dereference() { skip = 2usize } else if formal.fields.len() > 0usize && formal.fields[0usize].is_dereference() { skip = 1usize }
    var raw = place.duplicate()
    let path = path_of(formal, skip)
    append(mut raw, path)
    raw
}

// Applies the writeback effects of every destructor run by dropping `place`.
fn drop_place(mut state: State, read function: BorrowFunction, read types: TypeStore, read program: BorrowProgram,
    read summaries: List<FunctionEffects>, read place: Place, ty: TypeId, value: usize, block: usize, at: usize,
    span: Span, mut uses: Origins, depth: usize): Unit {
    if !destructor_tree(types, ty, depth) { return }
    let self_value = if let present(slot) = function.constructor_self_slot {
        place.root == slot as i64 && place.fields.is_empty()
    } else { false }
    if types.is_product(ty) && types.product(ty).has_destructor && !self_value, let present(callee) = destructor_of(program, ty) {
        let _ = { let copied0 = callee; state.reads.insert(copied0) }
        let effects = read summaries[callee]
        for w in 0usize..effects.writes.items.len() {
            let destination = effects.writes.items[w].destination.duplicate()
            let raw = destructor_actual(types, place, ty, destination)
            let id = keyed_id(mut state.effect_ids, value, raw, mut state.synthetic)
            state.loans.ensure(id)
            let old_targets = state.loans.items[id].targets.len()
            let old_parents = state.loans.items[id].parents.len()
            if let present(view) = projected_type(types, function.locals[raw.root as usize].ty, raw.fields.as_slice()),
                types.is_view(view) { state.loans.items[id].exclusive = view_is_mut(types, view) }
            let sources = read effects.writes.items[w].sources
            for s in 0usize..sources.items.len() {
                let actual = destructor_actual(types, place, ty, sources.items[s])
                let found = resolve(mut state, function, types, actual, mut uses)
                for f in 0usize..found.len() {
                    add_target(mut state.loans.items[id].targets, found[f])
                    let _ = state.loans.items[id].parents.join(found[f].authority)
                }
            }
            if let present(d) = effects.write_dependencies.find(destination) {
                let dependencies = read effects.write_dependencies.items[d].sources
                for s in 0usize..dependencies.items.len() {
                    let actual = destructor_actual(types, place, ty, dependencies.items[s])
                    let found = resolve(mut state, function, types, actual, mut uses)
                    for f in 0usize..found.len() { let _ = state.loans.items[id].parents.join(found[f].authority) }
                }
            }
            let destinations = resolve(mut state, function, types, raw, mut uses)
            let written = Origins.single(id)
            for d in 0usize..destinations.len() { let _ = state.memory.add(destinations[d].place, written) }
            let stored = ViewOrigins.root(id)
            record(mut state, function, destinations, stored, span)
            let _ = { let copied0 = id; state.points[block][at].defines.insert(copied0) }
            if old_targets != state.loans.items[id].targets.len() || old_parents != state.loans.items[id].parents.len() {
                state.changed = true
            }
        }
    }
    for field in 0usize..types.product(ty).fields.len() {
        var child = place.duplicate()
        child.fields.push(Projection.field(field as u32))
        drop_place(mut state, function, types, program, summaries, child, types.product(ty).fields[field].ty,
            value, block, at, span, mut uses, depth + 1usize)
    }
}

fn drop_owner(mut state: State, read function: BorrowFunction, read types: TypeStore, read program: BorrowProgram,
    read summaries: List<FunctionEffects>, read owner: Place, value: usize, block: usize, at: usize, span: Span,
    mut uses: Origins): Unit {
    if let present(ty) = projected_type(types, function.locals[owner.root as usize].ty, owner.fields.as_slice()) {
        drop_place(mut state, function, types, program, summaries, owner, ty, value, block, at, span, mut uses, 0usize)
    }
}

// Every origin reachable through the storage the given origins borrow.
fn reachable_contents(read state: State, mut uses: Origins): Unit {
    var work = copy_sizes(uses.items.as_slice())
    while let present(id) = work.pop() {
        let present(loan) = state.loans.find(id) else { continue }
        for t in 0usize..loan.targets.len() {
            let place = read loan.targets[t].place
            for e in 0usize..state.memory.entries.len() {
                let location = read state.memory.entries[e].place
                if location.root != place.root { continue }
                if !(place.contains(location) || (place.imprecise() && place.overlaps(location))) { continue }
                let sources = read state.memory.entries[e].sources
                for s in 0usize..sources.len() {
                    if { let copied0 = sources.items[s]; uses.insert(copied0) } { { let copied0 = sources.items[s]; work.push(copied0) } }
                }
            }
        }
    }
}

// The external loan for a slot that nothing has written yet.
fn seed_external(mut state: State, read types: TypeStore, read key: Place, ty: TypeId): Unit {
    if key.root >= 0i64 { return }
    let current = state.memory.get(key)
    if !current.is_empty() { return }
    let parameter = external_parameter(state, key.root)
    let id = external_loan(mut state, types, key, ty, parameter)
    let sources = Origins.single(id)
    let _ = state.memory.add(key, sources)
}

fn transfer_load(mut state: State, read types: TypeStore, read instruction: BorrowInstruction, read targets: List<Target>,
    block: usize, at: usize, mut value: ViewOrigins, mut uses: Origins): Unit {
    let entries = view_paths(instruction.result.ty, types)
    for e in 0usize..entries.len() {
        for t in 0usize..targets.len() {
            var key = targets[t].place.duplicate()
            append(mut key, entries[e].path)
            seed_external(mut state, types, key, entries[e].ty)
            let found = state.memory.contents(key)
            let _ = value.add(entries[e].path, found)
        }
    }
    let loaded = value.flatten()
    let _ = uses.join(loaded)
    if let BorrowOp.Move = instruction.op {
        for e in 0usize..entries.len() {
            if view_is_mut(types, entries[e].ty) {
                let moved = value.get(entries[e].path)
                let _ = state.points[block][at].moved_views.join(moved)
            }
        }
        for t in 0usize..targets.len() { state.memory.remove_under(targets[t].place) }
    }
}

fn transfer_store(mut state: State, read function: BorrowFunction, read types: TypeStore, read program: BorrowProgram,
    read summaries: List<FunctionEffects>, read instruction: BorrowInstruction, read targets: List<Target>, block: usize,
    at: usize, mut uses: Origins): Unit {
    let overwrite = if let BorrowOp.Store = instruction.op { true } else { false }
    let present(place) = instruction.place.as_view() else { return }
    if overwrite {
        let id = value_id(instruction.result)
        drop_owner(mut state, function, types, program, summaries, place, id, block, at, instruction.span, mut uses)
    }
    let rhs = value_of(state, instruction.operands[0usize])
    record(mut state, function, targets, rhs, instruction.span)
    let precise = single_precise(targets)
    if precise {
        let entries = view_paths(instruction.operands[0usize].ty, types)
        for e in 0usize..entries.len() {
            var key = targets[0usize].place.duplicate()
            append(mut key, entries[e].path)
            let _ = { let copied0 = key; state.points[block][at].overwrites.insert(copied0) }
        }
    }
    for t in 0usize..targets.len() {
        if precise {
            let target = targets[t].place.duplicate()
            for e in 0usize..state.memory.entries.len() {
                let location = read state.memory.entries[e].place
                if !overwrite || !target.contains(location) { continue }
                let path = path_of(location, target.fields.len())
                let present(owner) = projected_type(types, function.locals[place.root as usize].ty, place.fields.as_slice()) else { continue }
                let self_value = if let present(slot) = function.constructor_self_slot {
                    place.root == slot as i64 && place.fields.is_empty()
                } else { false }
                if destructor_uses(types, owner, path, !self_value) {
                    let stored = state.memory.entries[e].sources.duplicate()
                    let _ = uses.join(stored)
                    let _ = state.points[block][at].drops.join(stored)
                }
            }
            state.memory.remove_under(target)
        }
        for e in 0usize..rhs.entries.len() {
            var key = targets[t].place.duplicate()
            append(mut key, rhs.entries[e].path)
            let _ = state.memory.add(key, rhs.entries[e].sources)
        }
    }
}

fn operand_targets(read state: State, value: BorrowValue): List<Target> {
    var referents = List<Target>()
    let ids = flat(state, value)
    for i in 0usize..ids.len() {
        let id = ids.items[i]
        let present(loan) = state.loans.find(id) else { continue }
        for t in 0usize..loan.targets.len() {
            var target = loan.targets[t].duplicate()
            let _ = { let copied0 = id; target.authority.insert(copied0) }
            add_target(mut referents, target)
        }
    }
    referents
}

fn read_value(mut state: State, read types: TypeStore, read referents: List<Target>, ty: TypeId): ViewOrigins {
    var contents = ViewOrigins.empty()
    let entries = view_paths(ty, types)
    for e in 0usize..entries.len() {
        for t in 0usize..referents.len() {
            var key = referents[t].place.duplicate()
            append(mut key, entries[e].path)
            seed_external(mut state, types, key, entries[e].ty)
            let found = state.memory.contents(key)
            let _ = contents.add(entries[e].path, found)
        }
    }
    contents
}

fn install(mut state: State, read function: BorrowFunction, read destinations: List<Target>, read rhs: ViewOrigins,
    block: usize, at: usize, span: Span): Unit {
    record(mut state, function, destinations, rhs, span)
    let precise = single_precise(destinations)
    for d in 0usize..destinations.len() {
        if precise { state.memory.remove_under(destinations[d].place) }
        for e in 0usize..rhs.entries.len() {
            var key = destinations[d].place.duplicate()
            append(mut key, rhs.entries[e].path)
            let _ = state.memory.add(key, rhs.entries[e].sources)
            if precise { let _ = { let copied0 = key; state.points[block][at].overwrites.insert(copied0) } }
        }
    }
}

// `mem.replace`/`mem.swap` exchange the referents of their exclusive views
// directly; cells exchange their payload fields.
fn transfer_exchange(mut state: State, read function: BorrowFunction, read types: TypeStore,
    read instruction: BorrowInstruction, block: usize, at: usize, mut value: ViewOrigins, mut uses: Origins): Unit {
    let name = instruction.text.as_slice()
    let direct = starts(instruction.text, b"mem.")
    let wrapper = instruction.type_arguments[0usize]
    let kind = if direct || !types.is_product(wrapper) { AggregateKind.Product } else { types.product(wrapper).kind }
    let guard = same_aggregate(kind, AggregateKind.Ref) || same_aggregate(kind, AggregateKind.RefMut)
    let referents = operand_targets(state, instruction.operands[0usize])
    let ids = read state.created[value_id(instruction.result)]
    if guard {
        var cells = List<Target>()
        for r in 0usize..referents.len() {
            var target = referents[r].duplicate()
            target.place.project(Projection.field(0u32))
            let stored = state.memory.contents(target.place)
            for s in 0usize..stored.len() {
                let id = stored.items[s]
                let _ = { let copied0 = id; uses.insert(copied0) }
                let present(loan) = state.loans.find(id) else { continue }
                for t in 0usize..loan.targets.len() {
                    var cell = loan.targets[t].duplicate()
                    let _ = { let copied0 = id; cell.authority.insert(copied0) }
                    add_target(mut cells, cell)
                }
            }
        }
        if name == b"cell.clone" || name == b"cell.split_token_unchecked" || name == b"cell.project_unchecked" {
            let path = Path.single(Projection.field(0u32))
            for c in 0usize..cells.len() { let _ = value.add(path, cells[c].authority) }
        } else {
            let id = ids[0usize]
            state.loans.ensure(id)
            let old_targets = state.loans.items[id].targets.len()
            let old_parents = state.loans.items[id].parents.len()
            state.loans.items[id].exclusive = name == b"cell.get_mut" || view_is_mut(types, instruction.result.ty)
            state.loans.items[id].interior_payload = true
            let base = flat(state, instruction.operands[0usize])
            let _ = state.loans.items[id].parents.join(base)
            for c in 0usize..cells.len() {
                var cell = cells[c].duplicate()
                let _ = state.loans.items[id].parents.join(cell.authority)
                cell.place.project(Projection.field(1u32))
                add_target(mut state.loans.items[id].targets, cell)
            }
            if old_targets != state.loans.items[id].targets.len() || old_parents != state.loans.items[id].parents.len() {
                state.changed = true
            }
            let root = Path.root()
            value.insert(root, id)
            let _ = { let copied0 = id; state.points[block][at].defines.insert(copied0) }
        }
    } else if name == b"cell.try_borrow_unguarded" {
        let id = ids[0usize]
        state.loans.ensure(id)
        let old_targets = state.loans.items[id].targets.len()
        let old_parents = state.loans.items[id].parents.len()
        state.loans.items[id].exclusive = false
        state.loans.items[id].interior_payload = true
        let base = flat(state, instruction.operands[0usize])
        let _ = state.loans.items[id].parents.join(base)
        for r in 0usize..referents.len() {
            var target = referents[r].duplicate()
            let _ = state.loans.items[id].parents.join(target.authority)
            target.place.project(Projection.field(1u32))
            add_target(mut state.loans.items[id].targets, target)
        }
        if old_targets != state.loans.items[id].targets.len() || old_parents != state.loans.items[id].parents.len() {
            state.changed = true
        }
        let path = Path.single(Projection.field(1u32))
        value.insert(path, id)
        let _ = { let copied0 = id; state.points[block][at].defines.insert(copied0) }
    } else if name == b"cell.borrow" || name == b"cell.borrow_mut" || name == b"cell.try_borrow" ||
        name == b"cell.try_borrow_mut" {
        var path = Path.single(Projection.field(0u32))
        if starts(instruction.text, b"cell.try_") { path = path.under(Projection.field(1u32)) }
        let base = flat(state, instruction.operands[0usize])
        let _ = value.add(path, base)
    } else {
        var payloads = List<Target>()
        for r in 0usize..referents.len() {
            var target = referents[r].duplicate()
            if !direct { target.place.project(Projection.field(cell_payload_field(kind))) }
            add_target(mut payloads, target)
        }
        let payload = if direct || !types.is_product(wrapper) || types.product(wrapper).components.is_empty() { wrapper } else { types.product(wrapper).components[0usize] }
        // Exchange snapshots the old sources before installing the new ones.
        value = read_value(mut state, types, payloads, payload)
        if name == b"cell.replace" || name == b"mem.replace" {
            let rhs = value_of(state, instruction.operands[1usize])
            install(mut state, function, payloads, rhs, block, at, instruction.span)
        } else if name == b"cell.swap" || name == b"mem.swap" {
            var other = List<Target>()
            let second = operand_targets(state, instruction.operands[1usize])
            for r in 0usize..second.len() {
                var target = second[r].duplicate()
                if !direct { target.place.project(Projection.field(cell_payload_field(kind))) }
                add_target(mut other, target)
            }
            let right = read_value(mut state, types, other, payload)
            install(mut state, function, payloads, right, block, at, instruction.span)
            install(mut state, function, other, value, block, at, instruction.span)
            value = ViewOrigins.empty()
        }
    }
    let result = value.flatten()
    let _ = uses.join(result)
}

fn borrow_is_read(read types: TypeStore, read instruction: BorrowInstruction): bool {
    match instruction.op {
        BorrowOp.EraseView | BorrowOp.ErasedUpcast | BorrowOp.UnsizeView => !view_is_mut(types, instruction.result.ty),
        BorrowOp.BorrowRead | BorrowOp.ViewRead | BorrowOp.ArrayBorrowRead | BorrowOp.SliceBorrowRead => true,
        _ => false
    }
}

fn transfer_borrow(mut state: State, read types: TypeStore, read instruction: BorrowInstruction,
    read targets: List<Target>, block: usize, at: usize, mut value: ViewOrigins): Unit {
    let id = state.created[value_id(instruction.result)][0usize]
    state.loans.ensure(id)
    let old_targets = state.loans.items[id].targets.len()
    let old_parents = state.loans.items[id].parents.len()
    let read_only = borrow_is_read(types, instruction)
    let reserved = if let BorrowOp.ReserveMut = instruction.op { true } else { false }
    state.loans.items[id].exclusive = !read_only
    state.loans.items[id].reserved = reserved
    state.loans.items[id].interior_root = read_only && types.is_view(instruction.result.ty) &&
        interior_storage(types, types.view(instruction.result.ty).payload)
    add_targets(mut state.loans.items[id].targets, targets)
    for t in 0usize..targets.len() { let _ = state.loans.items[id].parents.join(targets[t].authority) }
    let old_frozen = state.loans.items[id].frozen.len()
    let borrows_place = match instruction.op {
        BorrowOp.BorrowRead | BorrowOp.BorrowMut | BorrowOp.ReserveMut | BorrowOp.ViewRead | BorrowOp.ViewMut => true,
        _ => false
    }
    if borrows_place {
        var visited = PlaceSet.empty()
        var work = copy_targets(targets)
        while let present(target) = work.pop() {
            if !visited.insert(target.place) { continue }
            for e in 0usize..state.memory.entries.len() {
                if !target.place.contains(state.memory.entries[e].place) { continue }
                let stored = state.memory.entries[e].sources.duplicate()
                for s in 0usize..stored.len() {
                    let content = stored.items[s]
                    if content == id || !loan_is_mut(state, content) { continue }
                    let referents = copy_targets(state.loans.items[content].targets)
                    for r in 0usize..referents.len() {
                        var referent = referents[r].duplicate()
                        let _ = { let copied0 = content; referent.authority.insert(copied0) }
                        let _ = { let copied0 = content; state.loans.items[id].parents.insert(copied0) }
                        add_target(mut state.loans.items[id].frozen, referent)
                        work.push(take referent)
                    }
                }
            }
        }
    }
    if old_targets != state.loans.items[id].targets.len() || old_parents != state.loans.items[id].parents.len() ||
        old_frozen != state.loans.items[id].frozen.len() { state.changed = true }
    if borrows_place && !read_only && !reserved {
        let frozen = copy_targets(state.loans.items[id].frozen)
        for f in 0usize..frozen.len() {
            var target = frozen[f].duplicate()
            let _ = { let copied0 = id; target.authority.insert(copied0) }
            add_target(mut state.points[block][at].targets, target)
        }
    }
    let is_view_op = match instruction.op { BorrowOp.ViewRead | BorrowOp.ViewMut => true, _ => false }
    if is_view_op && !types.is_view(instruction.result.ty) {
        let entries = view_paths(instruction.result.ty, types)
        if entries.is_empty() {
            let root = Path.root()
            value.insert(root, id)
        } else {
            for e in 0usize..entries.len() {
                value.insert(entries[e].path, id)
            }
        }
    } else {
        let root = Path.root()
        value.insert(root, id)
    }
    let _ = { let copied0 = id; state.points[block][at].defines.insert(copied0) }
}

// The field a variant constructor's operand lands in. A constructor whose type has no such
// variant (its result type was not resolved to the enum) falls back to the operand position.
fn variant_field(read types: TypeStore, ty: TypeId, number: i64, field: usize): u32 {
    if !types.is_product(ty) { return field as u32 }
    let variants = read types.product(ty).variants
    if number >= 0i64 && (number as usize) < variants.len() && field < variants[number as usize].fields.len() {
        return variants[number as usize].fields[field]
    }
    field as u32
}

fn transfer_construct(read state: State, read types: TypeStore, read instruction: BorrowInstruction,
    mut value: ViewOrigins): Unit {
    let ty = instruction.result.ty
    let niche_variant = (if let BorrowOp.VariantConstruct = instruction.op { true } else { false }) &&
        !types.is_product(ty) && (types.is_pointer(ty) || types.is_view(ty))
    for field in 0usize..instruction.operands.len() {
        let source = value_of(state, instruction.operands[field])
        for e in 0usize..source.entries.len() {
            if niche_variant {
                let _ = value.add(source.entries[e].path, source.entries[e].sources)
                continue
            }
            let index = if let BorrowOp.VariantConstruct = instruction.op {
                variant_field(types, ty, instruction.number, field)
            } else if types.is_product(ty) && types.product(ty).layout.union_type { instruction.number as u32 } else { field as u32 }
            let repeated = if let BorrowOp.ArrayRepeat = instruction.op { true } else { false }
            let step = if (repeated || compact_array(types, ty)) && types.is_product(ty) && !types.product(ty).components.is_empty() {
                Projection.opaque(types.product(ty).components[0usize])
            } else { Projection.field(index) }
            let projected = source.entries[e].path.under(step)
            let _ = value.add(projected, source.entries[e].sources)
        }
    }
}

fn transfer_from_mut(mut state: State, read types: TypeStore, read instruction: BorrowInstruction, block: usize,
    at: usize, mut value: ViewOrigins): Unit {
    let id = state.created[value_id(instruction.result)][0usize]
    state.loans.ensure(id)
    state.loans.items[id].exclusive = true
    let parents = flat(state, instruction.operands[0usize])
    let old_targets = state.loans.items[id].targets.len()
    let old_parents = state.loans.items[id].parents.len()
    let _ = state.loans.items[id].parents.join(parents)
    let element_ty = if types.is_view(instruction.result.ty) { types.view(instruction.result.ty).payload } else { instruction.result.ty }
    for p in 0usize..parents.len() {
        let parent = parents.items[p]
        let present(loan) = state.loans.find(parent) else { continue }
        let referents = copy_targets(loan.targets)
        for r in 0usize..referents.len() {
            var target = referents[r].duplicate()
            let _ = { let copied0 = parent; target.authority.insert(copied0) }
            target.place.project(Projection.opaque(element_ty))
            add_target(mut state.loans.items[id].targets, target)
        }
    }
    if old_targets != state.loans.items[id].targets.len() || old_parents != state.loans.items[id].parents.len() {
        state.changed = true
    }
    let root = Path.root()
    value.insert(root, id)
    let source = value_of(state, instruction.operands[0usize])
    for e in 0usize..source.entries.len() {
        if source.entries[e].path.is_empty() { continue }
        var wrapped = source.entries[e].path.duplicate()
        if wrapped.steps[0usize].is_dereference() {
            var rebuilt = Path.single(wrapped.steps[0usize]).then(Projection.field(0u32))
            let rest = wrapped.skip(1usize)
            wrapped = rebuilt.joined(rest)
        }
        let _ = value.add(wrapped, source.entries[e].sources)
    }
    let _ = { let copied0 = id; state.points[block][at].defines.insert(copied0) }
}

fn transfer_repack(mut state: State, read types: TypeStore, read instruction: BorrowInstruction, block: usize,
    at: usize, mut value: ViewOrigins): Unit {
    let source = value_of(state, instruction.operands[0usize])
    let borrowed_value = if let ValueAccess.Owned = instruction.result.access { false } else { true }
    var paths = view_paths(instruction.result.ty, types)
    if borrowed_value {
        paths = List<ViewPathEntry>()
        paths.push(ViewPathEntry(Path.root(), instruction.result.ty))
    }
    let operand = instruction.operands[0usize].ty
    for p in 0usize..paths.len() {
        let source_path = if borrowed_value { Path.root() } else { repack_path(types, operand, instruction.result.ty, paths[p].path, instruction.opaque_type) }
        let present(found) = source.find(source_path) else { continue }
        var from = TypeId.unknown()
        var to = TypeId.unknown()
        if borrowed_value {
            from = operand
            to = instruction.result.ty
        } else if types.is_view(paths[p].ty) {
            if let present(inner) = projected_type(types, operand, source_path.steps.as_slice()) {
                from = view_payload(types, inner)
            }
            to = types.view(paths[p].ty).payload
        }
        let id = state.created[value_id(instruction.result)][p]
        state.loans.ensure(id)
        let sources = source.entries[found].sources.duplicate()
        var exclusive = if borrowed_value { if let ValueAccess.Read = instruction.result.access { false } else { true } } else { types.is_view(paths[p].ty) && view_is_mut(types, paths[p].ty) }
        if !borrowed_value && !types.is_view(paths[p].ty) {
            for s in 0usize..sources.len() {
                if loan_is_mut(state, sources.items[s]) { exclusive = true }
            }
        }
        state.loans.items[id].exclusive = exclusive
        let old_targets = state.loans.items[id].targets.len()
        let old_parents = state.loans.items[id].parents.len()
        let _ = state.loans.items[id].parents.join(sources)
        for s in 0usize..sources.len() {
            let parent = sources.items[s]
            let present(loan) = state.loans.find(parent) else { continue }
            let referents = copy_targets(loan.targets)
            for r in 0usize..referents.len() {
                var target = referents[r].duplicate()
                let _ = { let copied0 = parent; target.authority.insert(copied0) }
                if from.index != to.index {
                    if from.index == instruction.opaque_type.index { target.place.project(Projection.field(0u32)) } else { target.place.project(Projection.opaque(to)) }
                }
                add_target(mut state.loans.items[id].targets, target)
            }
        }
        if old_targets != state.loans.items[id].targets.len() || old_parents != state.loans.items[id].parents.len() {
            state.changed = true
        }
        value.insert(paths[p].path, id)
        let _ = { let copied0 = id; state.points[block][at].defines.insert(copied0) }
    }
}

fn transfer_project(read state: State, read types: TypeStore, read instruction: BorrowInstruction,
    mut value: ViewOrigins): Unit {
    let name = instruction.text.as_slice()
    let field = if let BorrowOp.Project = instruction.op { instruction.number as u32 } else if name == b"cell.into_inner" && types.is_product(instruction.operands[0usize].ty) { cell_payload_field(types.product(instruction.operands[0usize].ty).kind) } else { 0u32 }
    let source = value_of(state, instruction.operands[0usize])
    let step = Projection.field(field)
    for e in 0usize..source.entries.len() {
        let path = read source.entries[e].path
        if path.is_empty() || !path.steps[0usize].same(step) { continue }
        let inner = path.skip(1usize)
        let _ = value.add(inner, source.entries[e].sources)
    }
}

fn transfer_result(mut state: State, read types: TypeStore, read instruction: BorrowInstruction, block: usize,
    at: usize, mut value: ViewOrigins): Unit {
    let paths = view_paths(instruction.result.ty, types)
    let result = value_id(instruction.result)
    for p in 0usize..paths.len() {
        let id = state.created[result][p]
        state.loans.ensure(id)
        if types.is_view(paths[p].ty) { state.loans.items[id].exclusive = view_is_mut(types, paths[p].ty) }
        state.loans.items[id].interior_root = guard_authority(types, instruction.result.ty, paths[p].path)
        value.insert(paths[p].path, id)
        let _ = { let copied0 = id; state.points[block][at].defines.insert(copied0) }
    }
}

fn scope_exit(mut state: State, read function: BorrowFunction, read types: TypeStore, read program: BorrowProgram,
    read summaries: List<FunctionEffects>, read instruction: BorrowInstruction, block: usize, at: usize,
    mut uses: Origins): Unit {
    state.points[block][at].dead = List<Place>()
    let scope = instruction.number as usize
    for local_id in 0usize..function.locals.len() {
        let slot = read function.locals[local_id]
        let reference = local_id < function.parameters && reference_mode(slot.mode)
        if slot.static_storage || reference || slot.scope != scope { continue }
        let root = Place.of_local(local_id)
        let id = value_id(instruction.result)
        drop_owner(mut state, function, types, program, summaries, root, id, block, at, instruction.span, mut uses)
        state.points[block][at].dead.push(root.duplicate())
        for e in 0usize..state.memory.entries.len() {
            if state.memory.entries[e].place.root != root.root { continue }
            if cleanup_location(function, types, state.memory.entries[e].place) {
                let stored = state.memory.entries[e].sources.duplicate()
                let _ = uses.join(stored)
                let _ = state.points[block][at].drops.join(stored)
            }
        }
        state.memory.remove_root(root.root)
    }
}

// The referents of a callee place spelled relative to the call's argument.
fn argument_place(mut state: State, read types: TypeStore, read instruction: BorrowInstruction,
    read pairs: List<TypePair>, read formal: Place): List<Target> {
    let argument = instruction.operands[formal.root as usize]
    var ty = argument.ty
    var referents = List<Target>()
    var path = Path.root()
    var located = if let ValueAccess.Owned = argument.access { false } else { true }
    var opaque_contents = false
    if located { referents = operand_targets(state, argument) }
    let formal_path = path_of(formal, 0usize)
    let steps = rebased(formal_path, pairs)
    for position in 0usize..steps.len() {
        let projection = steps.steps[position]
        let prior = ty
        // A summary path whose projection types did not resolve is retyped
        // structurally; where the structure does not admit the field the type
        // is unknown, which only costs precision.
        ty = if !projection.ty.is_unknown() { projection.ty } else if projection.is_field() {
                if types.is_product(ty) && (projection.index as usize) < types.product(ty).fields.len() {
                    types.product(ty).fields[projection.index as usize].ty
                } else { TypeId.unknown() }
            } else if projection.is_slice() { projection.ty } else if projection.is_opaque() { prior } else if types.is_view(ty) { types.view(ty).payload } else if owning_handle(ty, types) { ty } else { TypeId.unknown() }
        if !located {
            if !projection.is_dereference() {
                { let copied0 = projection; path.steps.push(copied0) }
                continue
            }
            let source = value_of(state, argument)
            let ids = source.get(path)
            for i in 0usize..ids.len() {
                let present(loan) = state.loans.find(ids.items[i]) else { continue }
                for t in 0usize..loan.targets.len() {
                    var target = loan.targets[t].duplicate()
                    let _ = { let copied0 = ids.items[i]; target.authority.insert(copied0) }
                    add_target(mut referents, target)
                }
            }
            located = true
        } else if !projection.is_dereference() {
            var next = List<Target>()
            for r in 0usize..referents.len() {
                var target = referents[r].duplicate()
                target.place.project(projection)
                add_target(mut next, target)
            }
            referents = take next
        } else {
            var next = List<Target>()
            for r in 0usize..referents.len() {
                let referent = referents[r].duplicate()
                seed_external(mut state, types, referent.place, prior)
                let ids = state.memory.contents(referent.place)
                for i in 0usize..ids.len() {
                    let id = ids.items[i]
                    let present(loan) = state.loans.find(id) else { continue }
                    let inherits = if types.is_view(prior) { view_is_mut(types, prior) } else { !opaque_contents || loan.exclusive }
                    let targets = copy_targets(loan.targets)
                    for t in 0usize..targets.len() {
                        var target = targets[t].duplicate()
                        if referent.place.imprecise() { target.place.project(Projection.opaque(ty)) }
                        let _ = { let copied0 = id; target.authority.insert(copied0) }
                        if inherits { let _ = target.authority.join(referent.authority) }
                        add_target(mut next, target)
                    }
                }
            }
            referents = take next
        }
        opaque_contents = projection.is_opaque() && projection.ty.is_unknown()
    }
    referents
}

// Whether every place a loan borrows lies inside one of the holders.
fn holds(read state: State, parent: usize, read holders: List<Target>): bool {
    let present(loan) = state.loans.find(parent) else { return false }
    if loan.targets.is_empty() { return false }
    for t in 0usize..loan.targets.len() {
        var held = false
        for h in 0usize..holders.len() {
            if loan.targets[t].place.contains(holders[h].place) { held = true }
        }
        if !held { return false }
    }
    true
}

fn location_type(read state: State, read function: BorrowFunction, read types: TypeStore, read place: Place): TypeId? {
    if place.root >= 0i64 {
        return projected_type(types, function.locals[place.root as usize].ty, place.fields.as_slice())
    }
    let path = relative_place(state, place)
    projected_type(types, function.locals[path.root as usize].ty, path.fields.as_slice())
}

fn inherit_parent(mut state: State, id: usize, parent: usize, source_root: i64, destination_root: i64,
    read objects: List<Target>): Unit {
    if parent != id && (source_root != destination_root || !holds(state, parent, objects)) {
        let _ = { let copied0 = parent; state.loans.items[id].parents.insert(copied0) }
    }
}

type Slot { place: Place; ty: TypeId }
type Reach { target: Target; writable: bool }

// Views a callee may store anywhere reachable from `destination`.
fn apply_wild_write(mut state: State, read function: BorrowFunction, read types: TypeStore,
    read instruction: BorrowInstruction, read callee: BorrowFunction, read summary: FunctionEffects,
    read pairs: List<TypePair>, read destination: Place, read sources: PlaceSet, block: usize, at: usize): Unit {
    let objects = argument_place(mut state, types, instruction, pairs, destination)
    var slots = List<Slot>()
    var visited = PlaceSet.empty()
    var work = copy_targets(objects)
    while let present(object) = work.pop() {
        if !visited.insert(object.place) { continue }
        if object.place.root < 0i64 {
            let forwarded = relative_place(state, object.place)
            for s in 0usize..sources.items.len() {
                let inputs = argument_place(mut state, types, instruction, pairs, sources.items[s])
                for i in 0usize..inputs.len() {
                    if inputs[i].place.root < 0i64 {
                        let spelled = relative_place(state, inputs[i].place)
                        let _ = state.effects.wild_writes.add(forwarded, spelled)
                    } else {
                        state.escapes.push(Escape(inputs[i].authority.duplicate(), instruction.span))
                    }
                }
            }
        }
        let present(ty) = location_type(state, function, types, object.place) else { continue }
        let entries = view_paths(ty, types)
        for e in 0usize..entries.len() {
            var slot = object.place.duplicate()
            append(mut slot, entries[e].path)
            var known = false
            for k in 0usize..slots.len() {
                if slots[k].place.same(slot) { known = true }
            }
            if !known { slots.push(Slot(slot.duplicate(), entries[e].ty)) }
            let ids = state.memory.contents(slot)
            for i in 0usize..ids.len() {
                if !loan_is_mut(state, ids.items[i]) { continue }
                let referents = copy_targets(state.loans.items[ids.items[i]].targets)
                for r in 0usize..referents.len() { work.push(referents[r].duplicate()) }
            }
        }
    }
    let result = value_id(instruction.result)
    for k in 0usize..slots.len() {
        let slot = slots[k].place.duplicate()
        let view = slots[k].ty
        let id = keyed_id(mut state.wild_ids, result, slot, mut state.synthetic)
        state.loans.ensure(id)
        let old_targets = state.loans.items[id].targets.len()
        let old_parents = state.loans.items[id].parents.len()
        let exclusive = types.is_view(view) && view_is_mut(types, view)
        state.loans.items[id].exclusive = exclusive
        let payload = view_payload(types, view)
        for s in 0usize..sources.items.len() {
            let source = sources.items[s].duplicate()
            let mutable_source = if let ParameterMode.Read = callee.locals[source.root as usize].mode { false } else { true }
            var candidates = argument_place(mut state, types, instruction, pairs, source)
            if source.root != destination.root {
                let origins = flat(state, instruction.operands[source.root as usize])
                for c in 0usize..candidates.len() { let _ = candidates[c].authority.join(origins) }
            }
            // A retained value keeps every loan it carries, whatever the type
            // of the borrowed place.
            if let present(kept) = summary.retained.find(destination),
                summary.retained.items[kept].sources.contains(source) {
                for c in 0usize..candidates.len() {
                    let authority = candidates[c].authority.duplicate()
                    for i in 0usize..authority.len() {
                        inherit_parent(mut state, id, authority.items[i], source.root, destination.root, objects)
                    }
                }
            }
            var seen_writable = PlaceSet.empty()
            var seen_read = PlaceSet.empty()
            var pending = List<Reach>()
            for c in 0usize..candidates.len() { pending.push(Reach(candidates[c].duplicate(), mutable_source)) }
            while let present(reach) = pending.pop() {
                let writable = reach.writable
                let target = reach.target.duplicate()
                let fresh = if writable { seen_writable.insert(target.place) } else { seen_read.insert(target.place) }
                if !fresh { continue }
                let present(ty) = location_type(state, function, types, target.place) else { continue }
                if ty.index == payload.index && (!exclusive || writable) {
                    add_target(mut state.loans.items[id].targets, target)
                    for i in 0usize..target.authority.len() {
                        inherit_parent(mut state, id, target.authority.items[i], source.root, destination.root, objects)
                    }
                }
                if types.is_view(ty) {
                    let mutable_view = view_is_mut(types, ty)
                    let origins = state.memory.contents(target.place)
                    for i in 0usize..origins.len() {
                        let origin = origins.items[i]
                        if origin == id { continue }
                        let present(loan) = state.loans.find(origin) else { continue }
                        let referents = copy_targets(loan.targets)
                        for r in 0usize..referents.len() {
                            var referent = referents[r].duplicate()
                            let _ = { let copied0 = origin; referent.authority.insert(copied0) }
                            if mutable_view { let _ = referent.authority.join(target.authority) }
                            pending.push(Reach(take referent, writable && mutable_view))
                        }
                    }
                } else if types.is_product(ty) {
                    for field in 0usize..types.product(ty).fields.len() {
                        var child = target.duplicate()
                        child.place.project(Projection.field(field as u32))
                        pending.push(Reach(take child, writable))
                    }
                } else if types.is_erased(ty) || types.is_parameter(ty) {
                    var hidden = target.duplicate()
                    hidden.place.project(Projection.opaque(payload))
                    add_target(mut state.loans.items[id].targets, hidden)
                    for i in 0usize..hidden.authority.len() {
                        inherit_parent(mut state, id, hidden.authority.items[i], source.root, destination.root, objects)
                    }
                }
            }
        }
        let written = Origins.single(id)
        let _ = state.memory.add(slot, written)
        var destinations = List<Target>()
        destinations.push(Target(slot.duplicate(), Origins.empty()))
        let stored = ViewOrigins.root(id)
        record(mut state, function, destinations, stored, instruction.span)
        let _ = { let copied0 = id; state.points[block][at].defines.insert(copied0) }
        if old_targets != state.loans.items[id].targets.len() || old_parents != state.loans.items[id].parents.len() {
            state.changed = true
        }
    }
}

fn static_slot(read function: BorrowFunction, identity: usize): usize {
    for local_id in 0usize..function.locals.len() {
        if function.locals[local_id].static_storage && function.locals[local_id].static_index == identity { return local_id + 0usize }
    }
    panic("missing resolved static storage root")
}

// The borrows each result path carries after a call.
fn apply_returns(mut state: State, read types: TypeStore, read function: BorrowFunction,
    read instruction: BorrowInstruction, read callee: BorrowFunction, read summary: FunctionEffects,
    read pairs: List<TypePair>): Unit {
    let catching = if let BorrowOp.CatchCall = instruction.op { true } else { false }
    let contents_only = contents_only_result_paths(callee, types)
    var contents_call = List<Path>()
    for c in 0usize..contents_only.len() { contents_call.push(rebased(contents_only[c], pairs)) }
    let paths = view_paths(instruction.result.ty, types)
    let result = value_id(instruction.result)
    // A callee whose declared result can hold only static views, and spells no region, names no
    // result source (borrow_lowering `result_sources`); its result borrows no argument, even where a
    // nested view's region was left unwritten (`Parsed` holding `Diag { read Text from static }`).
    let static_only = callee.result_sources.is_empty() && callee.generic_result_sources.is_empty() &&
        only_static_views(instruction.result.ty, types)
    for p in 0usize..state.created[result].len() {
        let id = state.created[result][p]
        state.loans.ensure(id)
        if !catching {
            var absent = false
            for a in 0usize..summary.absent_returns.len() {
                let pattern = rebased(summary.absent_returns[a], pairs)
                if return_path(pattern, paths[p].path) { absent = true }
            }
            if absent { continue }
        }
        // A view bounded by the static region (a diagnostic's `read Text from static`) borrows no argument.
        if static_only || super.borrow_views.static_view(types, paths[p].ty) { continue }
        let old_targets = state.loans.items[id].targets.len()
        let old_parents = state.loans.items[id].parents.len()
        var returned_sources = List<usize>()
        for r in 0usize..summary.returns.items.len() {
            let pattern = rebased(summary.returns.items[r].path, pairs)
            if !return_path(pattern, paths[p].path) { continue }
            let sources = read summary.returns.items[r].places
            for s in 0usize..sources.items.len() {
                returned_sources.push(sources.items[s].root as usize)
                let referents = argument_place(mut state, types, instruction, pairs, sources.items[s])
                add_targets(mut state.loans.items[id].targets, referents)
            }
        }
        for r in 0usize..summary.static_returns.items.len() {
            let pattern = rebased(summary.static_returns.items[r].path, pairs)
            if !return_path(pattern, paths[p].path) { continue }
            let sources = read summary.static_returns.items[r].places
            for s in 0usize..sources.items.len() {
                var source = sources.items[s].duplicate()
                source.root = static_slot(function, source.root as usize) as i64
                let target = Target(take source, Origins.empty())
                add_target(mut state.loans.items[id].targets, target)
            }
        }
        var shadowed = Origins.empty()
        var retained = Origins.empty()
        let from_contents = contains_path(contents_call, paths[p].path)
        for s in 0usize..callee.result_sources.len() {
            let source = callee.result_sources[s]
            if from_contents && !contains_size(returned_sources, source) { continue }
            let borrow = flat(state, instruction.operands[source])
            var parents = borrow.duplicate()
            reachable_contents(state, mut parents)
            // A result that names only regions carried inside a borrowed value
            // depends on the shared loans stored there, not on the borrow of
            // the value itself.
            let by_value = match callee.locals[source].mode { ParameterMode.Value | ParameterMode.Take => true, _ => false }
            if (from_contents || contains_size(callee.result_contents, source)) && !by_value {
                var carried = Origins.empty()
                for i in 0usize..parents.len() {
                    if !borrow.contains(parents.items[i]) { let _ = { let copied0 = parents.items[i]; carried.insert(copied0) } }
                }
                var all_read = true
                for i in 0usize..carried.len() {
                    if loan_is_mut(state, carried.items[i]) { all_read = false }
                }
                if all_read {
                    parents = take carried
                } else if !carried.is_empty() {
                    // Exclusive contents stay reachable only through the
                    // container borrow while it is live, but the result does
                    // not borrow the container's own storage.
                    let _ = shadowed.join(borrow)
                    for i in 0usize..parents.len() {
                        if !borrow.contains(parents.items[i]) { let _ = { let copied0 = parents.items[i]; retained.insert(copied0) } }
                    }
                    let _ = state.loans.items[id].parents.join(parents)
                    continue
                }
            }
            let _ = retained.join(parents)
            let _ = state.loans.items[id].parents.join(parents)
        }
        var borrowed = Origins.empty()
        for i in 0usize..shadowed.len() {
            if !retained.contains(shadowed.items[i]) { let _ = { let copied0 = shadowed.items[i]; borrowed.insert(copied0) } }
        }
        for d in 0usize..summary.disjoint_writes.items.len() {
            let pattern = rebased(summary.disjoint_writes.items[d].path, pairs)
            if !return_path(pattern, paths[p].path) { continue }
            let destinations = read summary.disjoint_writes.items[d].places
            for n in 0usize..destinations.items.len() {
                let holders = argument_place(mut state, types, instruction, pairs, destinations.items[n])
                var kept = Origins.empty()
                for i in 0usize..borrowed.len() {
                    let parent = borrowed.items[i]
                    if holds(state, parent, holders) {
                        var parents = Origins.empty()
                        for k in 0usize..state.loans.items[id].parents.len() {
                            let other = state.loans.items[id].parents.items[k]
                            if other != parent { let _ = { let copied0 = other; parents.insert(copied0) } }
                        }
                        state.loans.items[id].parents = take parents
                    } else { let _ = { let copied0 = parent; kept.insert(copied0) } }
                }
                borrowed = take kept
                var targets = List<Target>()
                let current = copy_targets(state.loans.items[id].targets)
                for t in 0usize..current.len() {
                    var authority = Origins.empty()
                    for i in 0usize..current[t].authority.len() {
                        let parent = current[t].authority.items[i]
                        if !holds(state, parent, holders) { let _ = { let copied0 = parent; authority.insert(copied0) } }
                    }
                    let target = Target(current[t].place.duplicate(), take authority)
                    add_target(mut targets, target)
                }
                state.loans.items[id].targets = take targets
            }
        }
        let borrowed_changed = !same_origins(borrowed, state.loans.items[id].borrowed)
        state.loans.items[id].borrowed = take borrowed
        if !types.is_view(paths[p].ty) {
            for k in 0usize..state.loans.items[id].parents.len() {
                if loan_is_mut(state, state.loans.items[id].parents.items[k]) { state.loans.items[id].exclusive = true }
            }
        }
        if borrowed_changed || old_targets != state.loans.items[id].targets.len() ||
            old_parents != state.loans.items[id].parents.len() { state.changed = true }
    }
}

type Argument { formal: Place; referents: List<Target> }

fn argument_index(read arguments: List<Argument>, read formal: Place): usize? {
    for index in 0usize..arguments.len() {
        if arguments[index].formal.same(formal) { return present(index + 0usize) }
    }
    none
}

fn remember(mut state: State, read types: TypeStore, read instruction: BorrowInstruction, read pairs: List<TypePair>,
    mut arguments: List<Argument>, read formal: Place): Unit {
    if argument_index(arguments, formal).is_present() { return }
    let referents = argument_place(mut state, types, instruction, pairs, formal)
    arguments.push(Argument(formal.duplicate(), take referents))
}

fn recalled(read arguments: List<Argument>, read formal: Place): List<Target> {
    let present(index) = argument_index(arguments, formal) else { panic("call argument was not evaluated") }
    copy_targets(arguments[index].referents)
}

// Views the callee writes into its arguments.
fn apply_writes(mut state: State, read function: BorrowFunction, read types: TypeStore,
    read instruction: BorrowInstruction, read callee: BorrowFunction, read summary: FunctionEffects,
    read pairs: List<TypePair>, block: usize, at: usize): Unit {
    var arguments = List<Argument>()
    for w in 0usize..summary.writes.items.len() {
        remember(mut state, types, instruction, pairs, mut arguments, summary.writes.items[w].destination)
        for s in 0usize..summary.writes.items[w].sources.items.len() {
            remember(mut state, types, instruction, pairs, mut arguments, summary.writes.items[w].sources.items[s])
        }
    }
    for w in 0usize..summary.write_dependencies.items.len() {
        for s in 0usize..summary.write_dependencies.items[w].sources.items.len() {
            remember(mut state, types, instruction, pairs, mut arguments, summary.write_dependencies.items[w].sources.items[s])
        }
    }
    for o in 0usize..summary.overwrites.items.len() {
        remember(mut state, types, instruction, pairs, mut arguments, summary.overwrites.items[o])
    }
    if let BorrowOp.Call = instruction.op {
        for o in 0usize..summary.overwrites.items.len() {
            let destinations = recalled(arguments, summary.overwrites.items[o])
            if !single_precise(destinations) { continue }
            let _ = state.points[block][at].overwrites.insert(destinations[0usize].place)
            state.memory.remove_under(destinations[0usize].place)
        }
    }
    let result = value_id(instruction.result)
    for w in 0usize..summary.writes.items.len() {
        let destination = summary.writes.items[w].destination.duplicate()
        let sources = summary.writes.items[w].sources.duplicate()
        let present(id) = find_id(state.effect_ids, result, destination) else { continue }
        state.loans.ensure(id)
        let old_targets = state.loans.items[id].targets.len()
        let old_parents = state.loans.items[id].parents.len()
        var exclusive = false
        if let present(view) = projected_type(types, callee.locals[destination.root as usize].ty,
            destination.fields.as_slice()), types.is_view(view) { exclusive = view_is_mut(types, view) }
        state.loans.items[id].exclusive = exclusive
        // Views moved within the written argument were reached through loans of
        // the object that holds the destination; those loans govern the access
        // to it, not the stored views.
        let holders = recalled(arguments, destination)
        let argument = instruction.operands[destination.root as usize]
        let base = Place.at(destination.root)
        let argument_holder = argument_place(mut state, types, instruction, pairs, base)
        let access = if let ValueAccess.Owned = argument.access { Origins.empty() } else { let ids = flat(state, argument); ancestors(state, ids) }
        for s in 0usize..sources.items.len() {
            let source_root = sources.items[s].root
            let referents = recalled(arguments, sources.items[s])
            for r in 0usize..referents.len() {
                var stored = referents[r].duplicate()
                if source_root == destination.root {
                    var authority = Origins.empty()
                    for i in 0usize..stored.authority.len() {
                        let parent = stored.authority.items[i]
                        if !access_only(state, parent, referents[r], holders, access, argument_holder) {
                            let _ = { let copied0 = parent; authority.insert(copied0) }
                        }
                    }
                    stored.authority = take authority
                }
                add_target(mut state.loans.items[id].targets, stored)
                inherit_access(mut state, id, source_root, destination.root, referents[r], holders, access, argument_holder)
            }
        }
        if let present(d) = summary.write_dependencies.find(destination) {
            let dependencies = summary.write_dependencies.items[d].sources.duplicate()
            for s in 0usize..dependencies.items.len() {
                let referents = recalled(arguments, dependencies.items[s])
                for r in 0usize..referents.len() {
                    inherit_access(mut state, id, dependencies.items[s].root, destination.root, referents[r], holders,
                        access, argument_holder)
                }
            }
        }
        if holders.len() == 1usize && state.points[block][at].overwrites.contains(holders[0usize].place) {
            let _ = { let copied0 = id; state.points[block][at].replaced_views.insert(copied0) }
        }
        let written = Origins.single(id)
        for d in 0usize..holders.len() { let _ = state.memory.add(holders[d].place, written) }
        let stored = ViewOrigins.root(id)
        record(mut state, function, holders, stored, instruction.span)
        let _ = { let copied0 = id; state.points[block][at].defines.insert(copied0) }
        if old_targets != state.loans.items[id].targets.len() || old_parents != state.loans.items[id].parents.len() {
            state.changed = true
        }
    }
}

fn access_only(read state: State, parent: usize, read referent: Target, read holders: List<Target>, read access: Origins,
    read argument_holder: List<Target>): bool {
    if holds(state, parent, holders) { return true }
    if !access.contains(parent) || !holds(state, parent, argument_holder) { return false }
    let present(prior) = state.loans.find(parent) else { return false }
    for t in 0usize..prior.targets.len() {
        if prior.targets[t].place.overlaps(referent.place) { return false }
    }
    true
}

fn inherit_access(mut state: State, id: usize, source_root: i64, destination_root: i64, read referent: Target,
    read holders: List<Target>, read access: Origins, read argument_holder: List<Target>): Unit {
    for i in 0usize..referent.authority.len() {
        let parent = referent.authority.items[i]
        if source_root != destination_root || !access_only(state, parent, referent, holders, access, argument_holder) {
            let _ = { let copied0 = parent; state.loans.items[id].parents.insert(copied0) }
        }
    }
}

// A result that aliases storage the call just wrote depends on that write.
fn link_written(mut state: State, read instruction: BorrowInstruction, read summary: FunctionEffects,
    read pairs: List<TypePair>, read types: TypeStore): Unit {
    let result = value_id(instruction.result)
    let paths = view_paths(instruction.result.ty, types)
    for p in 0usize..state.created[result].len() {
        let id = state.created[result][p]
        for e in 0usize..state.effect_ids.len() {
            if state.effect_ids[e].value != result { continue }
            let written = state.effect_ids[e].id
            var separate = false
            for d in 0usize..summary.disjoint_writes.items.len() {
                let pattern = rebased(summary.disjoint_writes.items[d].path, pairs)
                if return_path(pattern, paths[p].path) &&
                    summary.disjoint_writes.items[d].places.contains(state.effect_ids[e].place) { separate = true }
            }
            if separate { continue }
            let present(loan) = state.loans.find(id) else { continue }
            let present(effect) = state.loans.find(written) else { continue }
            var aliases = false
            for t in 0usize..loan.targets.len() {
                for s in 0usize..effect.targets.len() {
                    if loan.targets[t].place.overlaps(effect.targets[s].place) { aliases = true }
                }
            }
            if aliases && { let copied0 = written; state.loans.items[id].parents.insert(copied0) } { state.changed = true }
        }
    }
}

fn transfer_call(mut state: State, read function: BorrowFunction, read types: TypeStore, read program: BorrowProgram,
    read summaries: List<FunctionEffects>, read instruction: BorrowInstruction, block: usize, at: usize): Unit {
    let present(target) = instruction.callee else { return }
    let _ = { let copied0 = target; state.reads.insert(copied0) }
    let callee = read program.functions[target]
    let summary = read summaries[target]
    let pairs = call_types(callee, instruction, types)
    for w in 0usize..summary.wild_writes.items.len() {
        apply_wild_write(mut state, function, types, instruction, callee, summary, pairs,
            summary.wild_writes.items[w].destination, summary.wild_writes.items[w].sources, block, at)
    }
    apply_returns(mut state, types, function, instruction, callee, summary, pairs)
    apply_writes(mut state, function, types, instruction, callee, summary, pairs, block, at)
    link_written(mut state, instruction, summary, pairs, types)
}

fn name_is(read text: List<u8>, read name: [u8]): bool { text.as_slice() == name }

fn starts(read text: List<u8>, read prefix: [u8]): bool {
    text.len() >= prefix.len() && text.as_slice()[0usize..prefix.len()] == prefix
}

fn exchanges(read text: List<u8>): bool {
    (starts(text, b"cell.") && !name_is(text, b"cell.into_inner") && !name_is(text, b"cell.as_ptr")) ||
        name_is(text, b"mem.replace") || name_is(text, b"mem.swap")
}

fn unwraps(read text: List<u8>): bool {
    name_is(text, b"storage.assume_init") || name_is(text, b"storage.into_inner") || name_is(text, b"cell.into_inner") ||
        name_is(text, b"pin.into_inner") || name_is(text, b"pin.into_inner_unchecked")
}

// A slice borrow of the whole length borrows the place itself, not an element.
fn whole_slice(read state: State, read function: BorrowFunction, read instruction: BorrowInstruction, block: usize,
    at: usize): bool {
    if instruction.operands.len() != 2usize || at == 0usize { return false }
    let length = read function.blocks[block].instructions[at - 1usize]
    let present(start) = instruction.operands[0usize].id else { return false }
    if start >= state.definitions.len() { return false }
    let present(definition) = state.definitions[start] else { return false }
    let first = read function.blocks[definition.block].instructions[definition.index]
    let zero = (if let BorrowOp.Constant = first.op { true } else { false }) && first.zero_constant
    if !zero { return false }
    if let BorrowOp.SliceLength = length.op {} else { return false }
    let present(end) = instruction.operands[1usize].id else { return false }
    let present(measured) = length.result.id else { return false }
    if measured != end { return false }
    let present(left) = length.place.as_view() else { return false }
    let present(right) = instruction.place.as_view() else { return false }
    left.same(right)
}

fn transfer(mut state: State, read function: BorrowFunction, read types: TypeStore, read program: BorrowProgram,
    read summaries: List<FunctionEffects>, block: usize, at: usize): Unit throws AnalysisLimit {
    let instruction = read function.blocks[block].instructions[at]
    let result = value_id(instruction.result)
    state.points[block][at].targets = List<Target>()
    state.points[block][at].overwrites = PlaceSet.empty()
    var value = ViewOrigins.empty()
    var uses = Origins.empty()
    for o in 0usize..instruction.operands.len() {
        let carried = flat(state, instruction.operands[o])
        let _ = uses.join(carried)
    }
    if let BorrowOp.IndirectCall = instruction.op, let present(callee) = instruction.target {
        let carried = flat(state, callee)
        let _ = uses.join(carried)
    }
    let calls = match instruction.op { BorrowOp.Call | BorrowOp.IndirectCall | BorrowOp.CatchCall => true, _ => false }
    if calls { reachable_contents(state, mut uses) }
    var targets = List<Target>()
    if let present(place) = instruction.place.as_view(), place.root >= 0i64 {
        targets = resolve(mut state, function, types, place, mut uses)
    }
    var indexed = match instruction.op {
        BorrowOp.SliceBorrowRead | BorrowOp.SliceBorrowMut | BorrowOp.ArrayBorrowRead | BorrowOp.ArrayBorrowMut => true,
        _ => false
    }
    match instruction.op {
        BorrowOp.SliceBorrowRead | BorrowOp.SliceBorrowMut => {
            if whole_slice(state, function, instruction, block, at) { indexed = false }
        },
        _ => {}
    }
    let taking = if let BorrowOp.ArrayTake = instruction.op { true } else { false }
    if taking || indexed {
        var elements = List<Target>()
        let element = if taking || !types.is_view(instruction.result.ty) { instruction.result.ty } else { types.view(instruction.result.ty).payload }
        for t in 0usize..targets.len() {
            var target = targets[t].duplicate()
            target.place.project(if indexed && instruction.number >= 0i64 {
                Projection.element(instruction.number as u32, element)
            } else { Projection.opaque(element) })
            add_target(mut elements, target)
        }
        targets = take elements
    }
    add_targets(mut state.points[block][at].targets, targets)
    match instruction.op {
        BorrowOp.Load | BorrowOp.Move | BorrowOp.ArrayTake =>
            transfer_load(mut state, types, instruction, targets, block, at, mut value, mut uses),
        BorrowOp.DropPlace => {
            if let present(place) = instruction.place.as_view() {
                drop_owner(mut state, function, types, program, summaries, place, result, block, at,
                    instruction.span, mut uses)
                if single_precise(targets) { state.memory.remove_under(targets[0usize].place) }
            }
        },
        BorrowOp.Store | BorrowOp.StorageWrite =>
            transfer_store(mut state, function, types, program, summaries, instruction, targets, block, at, mut uses),
        BorrowOp.Machine => {
            if exchanges(instruction.text) {
                transfer_exchange(mut state, function, types, instruction, block, at, mut value, mut uses)
            } else if name_is(instruction.text, b"storage.from_mut") {
                transfer_from_mut(mut state, types, instruction, block, at, mut value)
            } else if unwraps(instruction.text) {
                transfer_project(state, types, instruction, mut value)
            }
        },
        BorrowOp.ErasedUpcast | BorrowOp.UnsizeView | BorrowOp.SliceBorrowRead | BorrowOp.SliceBorrowMut | BorrowOp.EraseView | BorrowOp.BorrowRead | BorrowOp.BorrowMut | BorrowOp.ReserveMut | BorrowOp.ViewRead | BorrowOp.ViewMut | BorrowOp.ArrayBorrowRead | BorrowOp.ArrayBorrowMut =>
            transfer_borrow(mut state, types, instruction, targets, block, at, mut value),
        BorrowOp.Construct | BorrowOp.ArrayRepeat | BorrowOp.VariantConstruct =>
            transfer_construct(state, types, instruction, mut value),
        BorrowOp.OpaqueRepack => transfer_repack(mut state, types, instruction, block, at, mut value),
        BorrowOp.Project => transfer_project(state, types, instruction, mut value),
        BorrowOp.Phi => {
            for o in 0usize..instruction.operands.len() {
                let source = value_of(state, instruction.operands[o])
                let _ = value.join(source)
            }
        },
        BorrowOp.Cast => {
            let entries = view_paths(instruction.result.ty, types)
            for o in 0usize..instruction.operands.len() {
                let source = value_of(state, instruction.operands[o])
                let _ = value.join(source)
                let carried = flat(state, instruction.operands[o])
                if !carried.is_empty() {
                    if entries.is_empty() {
                        let root = Path.root()
                        let _ = value.add(root, carried)
                    } else {
                        for e in 0usize..entries.len() {
                            let _ = value.add(entries[e].path, carried)
                        }
                    }
                }
            }
        },
        BorrowOp.OwnerUnsize => {
            if !instruction.operands.is_empty() {
                let source = flat(state, instruction.operands[0usize])
                let root = Path.root()
                let _ = value.add(root, source)
                let _ = uses.join(source)
            }
        },
        BorrowOp.Call | BorrowOp.IndirectCall | BorrowOp.CatchCall => {
            if !state.created[result].is_empty() { transfer_result(mut state, types, instruction, block, at, mut value) }
        },
        BorrowOp.ScopeExit =>
            scope_exit(mut state, function, types, program, summaries, instruction, block, at, mut uses),
        _ => {}
    }
    if calls { transfer_call(mut state, function, types, program, summaries, instruction, block, at) }
    // Destructors can use their views on any later unwind edge.
    for e in 0usize..state.memory.entries.len() {
        if state.memory.entries[e].place.root < 0i64 { continue }
        if cleanup_location(function, types, state.memory.entries[e].place) {
            let stored = state.memory.entries[e].sources.duplicate()
            let _ = uses.join(stored)
        }
    }
    let _ = state.points[block][at].uses.join(uses)
    if !value.is_empty() && state.values[result].join(value) { state.changed = true }
    if state.loans.items.len() > ACTIVE_LOAN_LIMIT { throw AnalysisLimit(instruction.span) }
}

fn static_origins(mut state: State, read function: BorrowFunction, read types: TypeStore,
    read constant: BorrowConstant, read destination: Place, mut entry: Memory): Unit {
    if !types.contains_views(constant.ty, true) { return }
    if let ConstantKind.Address = constant.kind, types.is_view(constant.ty) {
        let id = new_id(mut state)
        state.loans.ensure(id)
        state.loans.items[id].exclusive = view_is_mut(types, constant.ty)
        var source = Place.of_local(static_slot(function, constant.symbol))
        for p in 0usize..constant.projections.len() { source.fields.push(Projection.field(constant.projections[p])) }
        let target = Target(take source, Origins.single(id))
        state.loans.items[id].targets.push(take target)
        let sources = Origins.single(id)
        let _ = entry.add(destination, sources)
    }
    if let ConstantKind.Repeat = constant.kind {
        if types.is_product(constant.ty) && !types.product(constant.ty).components.is_empty() && !constant.fields.is_empty() {
            var child = destination.duplicate()
            child.fields.push(Projection.opaque(types.product(constant.ty).components[0usize]))
            static_origins(mut state, function, types, constant.fields[0usize], child, mut entry)
        }
        return
    }
    if let ConstantKind.Aggregate = constant.kind {
        for f in 0usize..constant.fields.len() {
            var child = destination.duplicate()
            child.fields.push(if compact_array(types, constant.ty) { Projection.opaque(constant.fields[f].ty) } else { Projection.field(f as u32) })
            static_origins(mut state, function, types, constant.fields[f], child, mut entry)
        }
    }
}

fn prepare(mut state: State, read function: BorrowFunction, read types: TypeStore,
    read summaries: List<FunctionEffects>): Unit {
    for block in 0usize..function.blocks.len() {
        for at in 0usize..function.blocks[block].instructions.len() {
            let instruction = read function.blocks[block].instructions[at]
            let result = value_id(instruction.result)
            state.definitions[result] = present(Definition(block, at))
            var count = 0usize
            var own = false
            match instruction.op {
                BorrowOp.ErasedUpcast | BorrowOp.UnsizeView | BorrowOp.SliceBorrowRead | BorrowOp.SliceBorrowMut | BorrowOp.EraseView | BorrowOp.BorrowRead | BorrowOp.BorrowMut | BorrowOp.ReserveMut | BorrowOp.ViewRead | BorrowOp.ViewMut | BorrowOp.ArrayBorrowRead | BorrowOp.ArrayBorrowMut => { own = true },
                BorrowOp.Machine => {
                    if name_is(instruction.text, b"storage.from_mut") { count = 1usize } else if starts(instruction.text, b"cell.") && (types.is_view(instruction.result.ty) ||
                        name_is(instruction.text, b"cell.get_ref") || name_is(instruction.text, b"cell.get_mut") ||
                        name_is(instruction.text, b"cell.try_borrow_unguarded")) { own = true }
                },
                BorrowOp.OpaqueRepack => {
                    if let ValueAccess.Owned = instruction.result.access {
                        let paths = view_paths(instruction.result.ty, types)
                        count = paths.len()
                    } else { count = 1usize }
                },
                BorrowOp.Call | BorrowOp.IndirectCall | BorrowOp.CatchCall => {
                    let paths = view_paths(instruction.result.ty, types)
                    count = paths.len()
                },
                _ => {}
            }
            if own { state.created[result].push(result + 0usize) }
            for _ in 0usize..count {
                let id = new_id(mut state)
                { let copied0 = id; state.created[result].push(copied0) }
            }
            match instruction.op {
                BorrowOp.Call | BorrowOp.IndirectCall | BorrowOp.CatchCall => {
                    if let present(callee) = instruction.callee {
                        let _ = { let copied0 = callee; state.reads.insert(copied0) }
                        let writes = read summaries[callee].writes
                        for w in 0usize..writes.items.len() {
                            let _ = keyed_id(mut state.effect_ids, result, writes.items[w].destination, mut state.synthetic)
                        }
                    }
                },
                _ => {}
            }
        }
    }
}

fn new_state(read function: BorrowFunction): State {
    var values = List<ViewOrigins>()
    var created = List<List<usize>>()
    var definitions = List<Definition?>()
    for _ in 0usize..function.values {
        values.push(ViewOrigins.empty())
        created.push(List<usize>())
        definitions.push(none)
    }
    var points = List<List<Point>>()
    var returns = List<Origins>()
    var stored_in = List<Origins>()
    for block in 0usize..function.blocks.len() {
        var list = List<Point>()
        for _ in 0usize..function.blocks[block].instructions.len() { list.push(Point.empty()) }
        points.push(take list)
        returns.push(Origins.empty())
        stored_in.push(Origins.empty())
    }
    State(LoanTable.empty(), take points, take values, take returns, take stored_in, List<ExternalSource>(),
        List<ExternalPlace>(), List<ExternalContent>(), List<Escape>(), FunctionEffects.empty(), Memory.empty(),
        List<Place>(), List<IdKey>(), List<IdKey>(), take created, take definitions, function.values, -1i64, false,
        Origins.empty())
}

fn finish_state(read function: BorrowFunction, read types: TypeStore, mut state: State): OriginResult {
    var flattened = List<Origins>()
    for v in 0usize..state.values.len() { flattened.push(state.values[v].flatten()) }
    let facts = OriginFacts(core.mem.replace(mut state.loans, LoanTable.empty()),
        core.mem.replace(mut state.points, List<List<Point>>()), take flattened,
        core.mem.replace(mut state.returns, List<Origins>()), core.mem.replace(mut state.stored_in, List<Origins>()),
        core.mem.replace(mut state.external_sources, List<ExternalSource>()),
        core.mem.replace(mut state.escapes, List<Escape>()))
    OriginResult(take facts, core.mem.replace(mut state.effects, FunctionEffects.empty()), state.reads.duplicate())
}

pub fn origins(read function: BorrowFunction, read types: TypeStore, read program: BorrowProgram,
    read summaries: List<FunctionEffects>): OriginResult throws AnalysisLimit {
    var state = new_state(function)
    let contents_only = contents_only_result_paths(function, types)
    var static_inputs = List<List<Path>>()
    if !contents_only.is_empty() { static_inputs = static_input_contents(function, types) }
    if function.blocks.is_empty() {
        if function.indirect_contract || function.declaration_only || function.external {
            declared_effects(mut state, function, types, contents_only, static_inputs)
        }
        retain_parameters(mut state, function, types)
        return finish_state(function, types, mut state)
    }
    // A view stored through a raw pointer is untracked: the destination is
    // unknown, so every exclusive parameter may now retain the views contained
    // in the inputs.
    if stores_views_through_pointer(function, types) {
        var contained = PlaceSet.empty()
        for p in 0usize..function.parameters {
            let entries = view_paths(function.locals[p].ty, types)
            for e in 0usize..entries.len() {
                var source = with_fields(p as i64, entries[e].path)
                source.fields.push(Projection.dereference())
                let _ = { let copied0 = source; contained.insert(copied0) }
            }
        }
        for p in 0usize..function.parameters {
            if let ParameterMode.Mut = function.locals[p].mode {
                let destination = Place.of_local(p)
                let index = state.effects.wild_writes.at(destination)
                state.effects.wild_writes.items[index].sources = contained.duplicate()
            }
        }
    }
    let cyclic = cyclic_blocks(function)
    var entry = Memory.empty()
    for p in 0usize..function.locals.len() {
        let local_id = read function.locals[p]
        let reference = p < function.parameters && reference_mode(local_id.mode)
        var base = Place.of_local(p)
        if reference {
            base = Place.at(state.next_external)
            state.next_external -= 1i64
            state.external_sources.push(ExternalSource(base.root, p + 0usize))
            state.external_places.push(ExternalPlace(base.root, Place.of_local(p)))
        }
        state.bases.push(base.duplicate())
        if p >= function.parameters { continue }
        let entries = view_paths(local_id.ty, types)
        for e in 0usize..entries.len() {
            var key = with_fields(base.root, entries[e].path)
            let id = external_loan(mut state, types, key, entries[e].ty, present(p + 0usize))
            if guard_authority(types, local_id.ty, entries[e].path) { state.loans.items[id].interior_root = true }
            let sources = Origins.single(id)
            let _ = entry.add(key, sources)
        }
    }
    for p in 0usize..function.locals.len() {
        if !function.locals[p].static_storage { continue }
        let storage = read program.statics[function.locals[p].static_index]
        if let present(initializer) = storage.initializer.as_view() {
            let root = Place.of_local(p)
            static_origins(mut state, function, types, initializer, root, mut entry)
        }
    }
    prepare(mut state, function, types, summaries)

    var predecessors = List<List<usize>>()
    for _ in 0usize..function.blocks.len() { predecessors.push(List<usize>()) }
    for block in 0usize..function.blocks.len() {
        let next = function.blocks[block].exit.successors()
        for n in 0usize..next.len() { predecessors[next[n]].push(block + 0usize) }
    }
    var outputs = List<Memory>()
    var variant_places = List<Place?>()
    for _ in 0usize..function.blocks.len() {
        outputs.push(Memory.empty())
        variant_places.push(none)
    }
    let order = reverse_postorder(function)
    // Result paths some return leaves without any tracked loan (raw storage).
    var untracked = List<Path>()
    var changed = true
    while changed {
        state.changed = false
        var moved = false
        untracked = List<Path>()
        for position in 0usize..order.len() {
            let block = order[position]
            join_inputs(mut state, function, types, block, predecessors[block], outputs, variant_places, entry)
            var stored = Origins.empty()
            for e in 0usize..state.memory.entries.len() { let _ = stored.join(state.memory.entries[e].sources) }
            state.stored_in[block] = take stored
            for at in 0usize..function.blocks[block].instructions.len() {
                try transfer(mut state, function, types, program, summaries, block, at)
            }
            if let BorrowExit.Return = function.blocks[block].exit.kind,
                let present(value) = function.blocks[block].exit.value {
                returned(mut state, function, types, program, summaries, block, value, mut untracked)
            }
            let variant = variant_place(mut state, function, types, block)
            let same = if let present(left) = variant.as_view() {
                if let present(right) = variant_places[block].as_view() { left.same(right) } else { false }
            } else { variant_places[block].is_none() }
            if !same {
                variant_places[block] = take variant
                moved = true
            }
            if !outputs[block].same(state.memory) {
                outputs[block] = core.mem.replace(mut state.memory, Memory.empty())
                moved = true
            }
        }
        changed = moved || state.changed
    }
    disjoint_outputs(mut state, function, types, program, summaries, cyclic, predecessors, outputs)
    summarize_returns(mut state, function, types, program, summaries, outputs, untracked, contents_only, static_inputs)
    finish_effects(mut state, function, types, contents_only)
    finish_state(function, types, mut state)
}

fn retain_parameters(mut state: State, read function: BorrowFunction, read types: TypeStore): Unit {
    var paths = List<List<Place>>()
    for p in 0usize..function.parameters {
        var list = List<Place>()
        let entries = view_paths(function.locals[p].ty, types)
        for e in 0usize..entries.len() { list.push(with_fields(p as i64, entries[e].path)) }
        paths.push(take list)
    }
    retain_within(function, paths, mut state.effects.wild_writes, mut state.effects.retained)
}

fn stores_views_through_pointer(read function: BorrowFunction, read types: TypeStore): bool {
    for block in 0usize..function.blocks.len() {
        for at in 0usize..function.blocks[block].instructions.len() {
            let instruction = read function.blocks[block].instructions[at]
            if let BorrowOp.Machine = instruction.op {} else { continue }
            let writes = (starts(instruction.text, b"ptr.write") || name_is(instruction.text, b"ptr.replace")) &&
                !name_is(instruction.text, b"ptr.write_bytes")
            if writes && instruction.operands.len() == 2usize {
                let paths = view_paths(instruction.operands[1usize].ty, types)
                if !paths.is_empty() { return true }
            }
        }
    }
    false
}

// The memory at a block's entry. After a variant test only the fields of the
// variants that edge allows survive.
fn join_inputs(mut state: State, read function: BorrowFunction, read types: TypeStore, block: usize,
    read predecessors: List<usize>, read outputs: List<Memory>, read variant_places: List<Place?>,
    read entry: Memory): Unit {
    state.memory = if block == 0usize { entry.duplicate() } else { Memory.empty() }
    for n in 0usize..predecessors.len() {
        let prior = predecessors[n]
        let present(place) = variant_places[prior].as_view() else {
            let _ = state.memory.join(outputs[prior])
            continue
        }
        let instructions = read function.blocks[prior].instructions
        let test = read instructions[instructions.len() - 1usize]
        let present(tested) = test.place.as_view() else { continue }
        let present(ty) = projected_type(types, function.locals[tested.root as usize].ty, tested.fields.as_slice()) else { continue }
        if !types.is_product(ty) {
            let _ = state.memory.join(outputs[prior])
            continue
        }
        var fields = Origins.empty()
        let taken = block == function.blocks[prior].exit.first
        for v in 0usize..types.product(ty).variants.len() {
            if (v as i64 == test.number) != taken { continue }
            for f in 0usize..types.product(ty).variants[v].fields.len() {
                let _ = fields.insert(types.product(ty).variants[v].fields[f] as usize)
            }
        }
        for e in 0usize..outputs[prior].entries.len() {
            let location = read outputs[prior].entries[e].place
            if place.contains(location) && location.fields.len() > place.fields.len() {
                let field = location.fields[place.fields.len()]
                if field.is_field() && !fields.contains(field.index as usize) { continue }
            }
            let _ = state.memory.add(location, outputs[prior].entries[e].sources)
        }
    }
}

fn variant_place(mut state: State, read function: BorrowFunction, read types: TypeStore, block: usize): Place? {
    let exit = read function.blocks[block].exit
    if let BorrowExit.Branch = exit.kind {} else { return none }
    let count = function.blocks[block].instructions.len()
    if exit.first == exit.second || count == 0usize { return none }
    let test = read function.blocks[block].instructions[count - 1usize]
    if let BorrowOp.VariantTest = test.op {} else { return none }
    let present(condition) = exit.value else { return none }
    let present(left) = test.result.id else { return none }
    let present(right) = condition.id else { return none }
    if left != right { return none }
    let present(place) = test.place.as_view() else { return none }
    var uses = Origins.empty()
    let targets = resolve(mut state, function, types, place, mut uses)
    if single_precise(targets) { return present(targets[0usize].place.duplicate()) }
    none
}

// The instruction that produced a returned value, through local copies.
fn return_definition(read state: State, read function: BorrowFunction, read types: TypeStore,
    value: BorrowValue): Definition? {
    var current = value.id
    var visited = Origins.empty()
    while let present(id) = current {
        if id >= state.definitions.len() || !{ let copied0 = id; visited.insert(copied0) } { break }
        let present(found) = state.definitions[id] else { return none }
        let definition = read function.blocks[found.block].instructions[found.index]
        match definition.op {
            BorrowOp.VariantConstruct | BorrowOp.Call | BorrowOp.IndirectCall => { return present(found) },
            BorrowOp.Load | BorrowOp.Move => {},
            _ => { return none }
        }
        let present(place) = definition.place.as_view() else { return none }
        if !place.fields.is_empty() || place.root < 0i64 { return none }
        current = stored_value(function, types, place.root as usize)
    }
    none
}

// The single value a sum-typed local of the result type is ever given.
fn stored_value(read function: BorrowFunction, read types: TypeStore, local_id: usize): usize? {
    if !is_sum(types, function.result) || local_id < function.parameters || local_id >= function.locals.len() { return none }
    if function.locals[local_id].static_storage || function.locals[local_id].ty.index != function.result.index { return none }
    var stored: usize? = none
    for block in 0usize..function.blocks.len() {
        for at in 0usize..function.blocks[block].instructions.len() {
            let instruction = read function.blocks[block].instructions[at]
            let present(place) = instruction.place.as_view() else { continue }
            if place.root != local_id as i64 { continue }
            if place.fields.is_empty() && (if let BorrowOp.Store = instruction.op { true } else { false }) && stored.is_none() {
                stored = instruction.operands[0usize].id
                continue
            }
            let harmless = place.fields.is_empty() && match instruction.op {
                BorrowOp.Declare | BorrowOp.Load | BorrowOp.Move => true,
                _ => false
            }
            if !harmless { return none }
        }
    }
    stored
}

fn absent_return(mut state: State, read function: BorrowFunction, read types: TypeStore, read program: BorrowProgram,
    read summaries: List<FunctionEffects>, definition: Definition?, read path: Path): bool {
    let present(found) = definition else { return false }
    let instruction = read function.blocks[found.block].instructions[found.index]
    if let BorrowOp.VariantConstruct = instruction.op, !path.is_empty(), path.steps[0usize].is_field() {
        if !types.is_product(instruction.result.ty) || instruction.number < 0i64 || instruction.number as usize >= types.product(instruction.result.ty).variants.len() { return false }
        let variant = read types.product(instruction.result.ty).variants[instruction.number as usize]
        for f in 0usize..variant.fields.len() {
            if variant.fields[f] == path.steps[0usize].index { return false }
        }
        return true
    }
    match instruction.op { BorrowOp.Call | BorrowOp.IndirectCall => {}, _ => { return false } }
    let present(target) = instruction.callee else { return false }
    let pairs = call_types(program.functions[target], instruction, types)
    let summary = read summaries[target]
    for a in 0usize..summary.absent_returns.len() {
        let pattern = rebased(summary.absent_returns[a], pairs)
        if return_path(pattern, path) { return true }
    }
    false
}

fn returned(mut state: State, read function: BorrowFunction, read types: TypeStore, read program: BorrowProgram,
    read summaries: List<FunctionEffects>, block: usize, value: BorrowValue, mut untracked: List<Path>): Unit {
    // A result type that cannot hold a view returns no loans, whatever its value was built from.
    // A result whose only views are static (such as a diagnostic's message) cannot return a
    // local's loan either, and links no input to the result: the frontend checked its regions.
    if view_free(function.result, types) || only_static_views(function.result, types) { return }
    let source = value_of(state, value)
    let all = source.flatten()
    let _ = state.returns[block].join(all)
    let definition = return_definition(state, function, types, value)
    let entries = view_paths(function.result, types)
    for e in 0usize..entries.len() {
        if absent_return(mut state, function, types, program, summaries, definition, entries[e].path) { continue }
        let carried = source.get(entries[e].path)
        if carried.is_empty() && !contains_path(untracked, entries[e].path) { untracked.push(entries[e].path.duplicate()) }
    }
    for e in 0usize..source.entries.len() {
        let path = source.entries[e].path.duplicate()
        let sources = source.entries[e].sources.duplicate()
        for s in 0usize..sources.len() {
            let present(loan) = state.loans.find(sources.items[s]) else { continue }
            let targets = copy_targets(loan.targets)
            for t in 0usize..targets.len() {
                let root = targets[t].place.root
                if root < 0i64 {
                    let spelled = relative_place(state, targets[t].place)
                    let backing = view_backing(function, types, spelled)
                    state.effects.returns.add(path, backing)
                } else if function.locals[root as usize].static_storage {
                    var storage = targets[t].place.duplicate()
                    storage.root = function.locals[root as usize].static_index as i64
                    state.effects.static_returns.add(path, storage)
                }
            }
        }
    }
}

// One static output identity can represent different loop epochs. Sibling
// outputs are disjoint only if no output or derived view can reach the call
// again through storage or a loop phi.
fn disjoint_outputs(mut state: State, read function: BorrowFunction, read types: TypeStore, read program: BorrowProgram,
    read summaries: List<FunctionEffects>, read cyclic: List<bool>, read predecessors: List<List<usize>>,
    read outputs: List<Memory>): Unit {
    var loop_phis = Origins.empty()
    for block in 0usize..function.blocks.len() {
        if !cyclic[block] { continue }
        for at in 0usize..function.blocks[block].instructions.len() {
            let instruction = read function.blocks[block].instructions[at]
            if let BorrowOp.Phi = instruction.op {
                let carried = flat(state, instruction.result)
                let _ = loop_phis.join(carried)
            }
        }
    }
    loop_phis = ancestors(state, loop_phis)
    for block in 0usize..function.blocks.len() {
        var carried = Origins.empty()
        if cyclic[block] {
            carried = loop_phis.duplicate()
            for n in 0usize..predecessors[block].len() {
                let prior = predecessors[block][n]
                for e in 0usize..outputs[prior].entries.len() { let _ = carried.join(outputs[prior].entries[e].sources) }
            }
            carried = ancestors(state, carried)
        }
        for at in 0usize..function.blocks[block].instructions.len() {
            let instruction = read function.blocks[block].instructions[at]
            match instruction.op { BorrowOp.Call | BorrowOp.IndirectCall => {}, _ => { continue } }
            let result = value_id(instruction.result)
            let ids = copy_sizes(state.created[result].as_slice())
            if ids.is_empty() { continue }
            var reused = false
            for i in 0usize..ids.len() {
                if carried.contains(ids[i]) { reused = true }
            }
            if reused { continue }
            let paths = view_paths(instruction.result.ty, types)
            for p in 0usize..paths.len() {
                for other in 0usize..paths.len() {
                    if other == p { continue }
                    let exclusive = (types.is_view(paths[p].ty) && view_is_mut(types, paths[p].ty)) ||
                        (types.is_view(paths[other].ty) && view_is_mut(types, paths[other].ty))
                    if exclusive {
                        state.loans.ensure(ids[p])
                        let _ = { let copied0 = ids[other]; state.loans.items[ids[p]].disjoint_outputs.insert(copied0) }
                    }
                }
            }
            if let BorrowOp.Call = instruction.op {} else { continue }
            let present(target) = instruction.callee else { continue }
            let writes = read summaries[target].disjoint_writes
            for d in 0usize..writes.items.len() {
                for p in 0usize..paths.len() {
                    if !return_path(writes.items[d].path, paths[p].path) { continue }
                    for n in 0usize..writes.items[d].places.items.len() {
                        let present(written) = find_id(state.effect_ids, result, writes.items[d].places.items[n]) else { continue }
                        let returned = ids[p]
                        state.loans.ensure(returned)
                        state.loans.ensure(written)
                        let _ = { let copied0 = written; state.loans.items[returned].disjoint_outputs.insert(copied0) }
                        let _ = { let copied0 = returned; state.loans.items[written].disjoint_outputs.insert(copied0) }
                        if state.points[block][at].replaced_views.contains(written) {
                            let _ = { let copied0 = written; state.loans.items[returned].disjoint_replacements.insert(copied0) }
                            let _ = { let copied0 = returned; state.loans.items[written].disjoint_replacements.insert(copied0) }
                        }
                    }
                }
            }
        }
    }
}

type Separate { path: Path; place: Place; count: usize }
copy type Returning { index: usize; count: usize }

fn summarize_returns(mut state: State, read function: BorrowFunction, read types: TypeStore, read program: BorrowProgram,
    read summaries: List<FunctionEffects>, read outputs: List<Memory>, read untracked: List<Path>,
    read contents_only: List<Path>, read static_inputs: List<List<Path>>): Unit {
    let entries = view_paths(function.result, types)
    var returning = List<usize>()
    for _ in 0usize..entries.len() { returning.push(0usize) }
    var has_return = false
    var separate = List<Separate>()
    for block in 0usize..function.blocks.len() {
        if let BorrowExit.Return = function.blocks[block].exit.kind {} else { continue }
        has_return = true
        let present(value) = function.blocks[block].exit.value else { continue }
        let definition = return_definition(state, function, types, value)
        let source = value_of(state, value)
        for e in 0usize..entries.len() {
            if absent_return(mut state, function, types, program, summaries, definition, entries[e].path) { continue }
            returning[e] += 1usize
            let carried = source.get(entries[e].path)
            if carried.is_empty() { continue }
            var places = List<Separate>()
            for o in 0usize..outputs[block].entries.len() {
                let place = read outputs[block].entries[o].place
                let written = read outputs[block].entries[o].sources
                if place.root >= 0i64 || written.is_empty() { continue }
                let destination = relative_place(state, place)
                if state.effects.writes.find(destination).is_none() { continue }
                var disjoint = true
                for s in 0usize..carried.len() {
                    let authority = ancestors(state, Origins.single(carried.items[s]))
                    for w in 0usize..written.len() {
                        if !state.loans.disjoint(authority, written.items[w]) { disjoint = false }
                    }
                }
                var found = false
                for k in 0usize..places.len() {
                    if places[k].place.same(destination) {
                        found = true
                        if !disjoint { places[k].count = 0usize }
                    }
                }
                if !found { places.push(Separate(entries[e].path.duplicate(), take destination, if disjoint { 1usize } else { 0usize })) }
            }
            for k in 0usize..places.len() {
                if places[k].count == 0usize { continue }
                var found = false
                for s in 0usize..separate.len() {
                    if separate[s].path.same(places[k].path) && separate[s].place.same(places[k].place) {
                        separate[s].count += 1usize
                        found = true
                    }
                }
                if !found { separate.push(Separate(places[k].path.duplicate(), places[k].place.duplicate(), 1usize)) }
            }
        }
    }
    for s in 0usize..separate.len() {
        for e in 0usize..entries.len() {
            if entries[e].path.same(separate[s].path) && separate[s].count == returning[e] {
                state.effects.disjoint_writes.add(separate[s].path, separate[s].place)
            }
        }
    }
    // A result built from raw-pointer storage carries no tracked targets, yet
    // its declared regions promise it stays within the declared inputs: back it
    // with every place those inputs borrow.
    for e in 0usize..entries.len() {
        let path = entries[e].path.duplicate()
        if has_return && returning[e] == 0usize {
            state.effects.absent_returns.push(take path)
            continue
        }
        let index = state.effects.returns.at(path)
        let contents_path = contains_path(contents_only, path)
        if (!contains_path(untracked, path) && (contents_path || !state.effects.returns.items[index].places.items.is_empty())) ||
            state.effects.static_returns.find(path).is_present() { continue }
        for r in 0usize..function.result_sources.len() {
            let source = function.result_sources[r]
            let parameter = read function.locals[source]
            var backing = PlaceSet.empty()
            let contents = contents_path || contains_size(function.result_contents, source)
            if !contents && reference_mode(parameter.mode) {
                let own = Place.of_local(source)
                let _ = { let copied0 = own; backing.insert(copied0) }
            }
            let inner = view_paths(parameter.ty, types)
            for i in 0usize..inner.len() {
                if contents_path && source < static_inputs.len() {
                    let logical = inner[i].path.logical()
                    if !contains_path(static_inputs[source], logical) { continue }
                }
                var place = with_fields(source as i64, inner[i].path)
                place.fields.push(Projection.dereference())
                let _ = { let copied0 = place; backing.insert(copied0) }
            }
            for b in 0usize..backing.items.len() {
                var place = backing.items[b].duplicate()
                place.fields.push(Projection.opaque(view_payload(types, entries[e].ty)))
                state.effects.returns.add(path, place)
            }
        }
    }
}

fn finish_effects(mut state: State, read function: BorrowFunction, read types: TypeStore,
    read contents_only: List<Path>): Unit {
    // `returns.at` creates entries while looking; only non-empty ones are facts.
    var kept = PathEffects.empty()
    for r in 0usize..state.effects.returns.items.len() {
        let path = state.effects.returns.items[r].path.duplicate()
        let static_only = contains_path(contents_only, path)
        for p in 0usize..state.effects.returns.items[r].places.items.len() {
            let place = read state.effects.returns.items[r].places.items[p]
            // A static payload never borrows an input's own storage.
            if static_only {
                var dereferenced = false
                for f in 0usize..place.fields.len() {
                    if place.fields[f].is_dereference() { dereferenced = true }
                }
                if !dereferenced { continue }
            }
            kept.add(path, place)
        }
    }
    state.effects.returns = take kept
    var written = List<PlaceSet>()
    for block in 0usize..function.blocks.len() {
        var set = PlaceSet.empty()
        for at in 0usize..state.points[block].len() { let _ = set.join(state.points[block][at].overwrites) }
        written.push(take set)
    }
    let definite = overwrites(function, written)
    for o in 0usize..definite.items.len() {
        if definite.items[o].root >= 0i64 { continue }
        let spelled = relative_place(state, definite.items[o])
        let _ = { let copied0 = spelled; state.effects.overwrites.insert(copied0) }
    }
    retain_parameters(mut state, function, types)
}

type CallLocal { views: PlaceSet; inputs: PlaceSet }

// Views a declared parameter keeps that a callee could store elsewhere.
fn retained_contents(read types: TypeStore, read parameter_name: List<u8>, root: usize, ty: TypeId, read path: Path,
    mut inputs: PlaceSet, mut active: List<TypeId>): Unit {
    for a in 0usize..active.len() {
        if active[a].index == ty.index { return }
    }
    { let copied0 = ty; active.push(copied0) }
    if types.is_view(ty) {
        let through = path.then(Projection.dereference())
        if !view_region_is(types, ty, parameter_name.as_slice()) {
            let place = with_fields(root as i64, through)
            let _ = { let copied0 = place; inputs.insert(copied0) }
        } else {
            retained_contents(types, parameter_name, root, types.view(ty).payload, through, mut inputs, mut active)
        }
    } else if types.is_erased(ty) || types.is_parameter(ty) {
        let through = path.then(Projection.opaque(TypeId.unknown())).then(Projection.dereference())
        let place = with_fields(root as i64, through)
        let _ = { let copied0 = place; inputs.insert(copied0) }
    } else {
        let nested = view_paths(ty, types)
        for n in 0usize..nested.len() {
            let contents = path.joined(nested[n].path)
            retained_contents(types, parameter_name, root, nested[n].ty, contents, mut inputs, mut active)
        }
    }
    let _ = active.pop()
}

fn writable_views(mut state: State, read types: TypeStore, read inputs: PlaceSet, root: usize, ty: TypeId,
    read path: Path, write: bool, external: bool, mut visiting: List<TypeId>): Unit {
    for v in 0usize..visiting.len() {
        if visiting[v].index == ty.index { return }
    }
    { let copied0 = ty; visiting.push(copied0) }
    if types.is_view(ty) {
        if write && external {
            let destination = with_fields(root as i64, path)
            // A view of an object that holds the destination cannot be stored
            // in that destination, and a view reached through the destination
            // can only be its current referent again.
            var others = PlaceSet.empty()
            for i in 0usize..inputs.items.len() {
                if !inputs.items[i].contains(destination) && !destination.contains(inputs.items[i]) {
                    let _ = others.insert(inputs.items[i])
                }
            }
            for o in 0usize..others.items.len() {
                var backing = others.items[o].duplicate()
                backing.fields.push(Projection.opaque(types.view(ty).payload))
                let _ = state.effects.writes.add(destination, backing)
            }
            let index = state.effects.write_dependencies.at(destination)
            state.effects.write_dependencies.items[index].sources = take others
        }
        let through = path.then(Projection.dereference())
        writable_views(mut state, types, inputs, root, types.view(ty).payload, through,
            write && view_is_mut(types, ty), true, mut visiting)
    } else if types.is_product(ty) {
        for field in 0usize..types.product(ty).fields.len() {
            let child = path.then(Projection.field(field as u32))
            writable_views(mut state, types, inputs, root, types.product(ty).fields[field].ty, child, write, external,
                mut visiting)
        }
    }
    let _ = visiting.pop()
}

// The effects a body-less function may have, from its declaration alone.
fn declared_effects(mut state: State, read function: BorrowFunction, read types: TypeStore,
    read contents_only: List<Path>, read static_inputs: List<List<Path>>): Unit {
    var inputs = PlaceSet.empty()
    var parameter_inputs = List<PlaceSet>()
    let declared_signature = types.is_callable(function.region_signature)
    for p in 0usize..function.parameters {
        let parameter = read function.locals[p]
        var sources = PlaceSet.empty()
        var declared_views = view_paths(parameter.ty, types)
        if declared_signature && p < types.callable(function.region_signature).parameters.len() {
            declared_views = view_paths(types.callable(function.region_signature).parameters[p].ty, types)
        }
        var call_local = PlaceSet.empty()
        let own = reference_mode(parameter.mode)
        if own {
            let root = Place.of_local(p)
            let _ = { let copied0 = root; sources.insert(copied0) }
        }
        let entries = view_paths(parameter.ty, types)
        for e in 0usize..entries.len() {
            var source = with_fields(p as i64, entries[e].path)
            source.fields.push(Projection.dereference())
            let _ = sources.insert(source)
            var declared = entries[e].ty
            for d in 0usize..declared_views.len() {
                if return_path(declared_views[d].path, entries[e].path) {
                    declared = declared_views[d].ty
                    break
                }
            }
            if types.is_view(declared) && view_region_is(types, declared, parameter.name.as_slice()) {
                let _ = call_local.insert(source)
                var active = List<TypeId>()
                let base = path_of(source, 0usize)
                retained_contents(types, parameter.name, p + 0usize, types.view(declared).payload, base, mut inputs,
                    mut active)
            }
        }
        // An access view with no declared lifetime is call-local, so an erased
        // receiver cannot retain it.
        var transient = own && contains_size(function.call_local_parameters, p + 0usize)
        if !transient && own && declared_signature &&
            p < types.callable(function.region_signature).parameter_regions.len() {
            let lifetime = types.callable(function.region_signature).parameter_regions[p]
            transient = types.regions.contains(lifetime) && types.regions.get(lifetime).name.as_slice() == parameter.name.as_slice()
        }
        // Through a call-local view the erased value's own payload is as
        // transient as the view.
        let minimum = if types.is_erased(parameter.ty) { 1usize } else { 0usize }
        for s in 0usize..sources.items.len() {
            if !call_local.contains(sources.items[s]) && (!transient || sources.items[s].fields.len() > minimum) {
                let _ = inputs.insert(sources.items[s])
            }
        }
        parameter_inputs.push(take sources)
    }
    for p in 0usize..function.parameters {
        let parameter = read function.locals[p]
        if let ParameterMode.Mut = parameter.mode, types.is_erased(parameter.ty) || types.is_parameter(parameter.ty) {
            let destination = Place.of_local(p)
            let index = state.effects.wild_writes.at(destination)
            state.effects.wild_writes.items[index].sources = inputs.duplicate()
        }
    }
    let entries = view_paths(function.result, types)
    for e in 0usize..entries.len() {
        for r in 0usize..function.result_sources.len() {
            let source = function.result_sources[r]
            for b in 0usize..parameter_inputs[source].items.len() {
                var backing = parameter_inputs[source].items[b].duplicate()
                if contains_path(contents_only, entries[e].path) {
                    if backing.fields.is_empty() { continue }
                    var input_path = path_of(backing, 0usize)
                    let _ = input_path.steps.pop()
                    let logical = input_path.logical()
                    if source < static_inputs.len() && !contains_path(static_inputs[source], logical) { continue }
                }
                backing.fields.push(Projection.opaque(view_payload(types, entries[e].ty)))
                state.effects.returns.add(entries[e].path, backing)
            }
        }
    }
    for p in 0usize..function.parameters {
        let parameter = read function.locals[p]
        var visiting = List<TypeId>()
        let write = if let ParameterMode.Read = parameter.mode { false } else { true }
        let external = if let ParameterMode.Mut = parameter.mode { true } else { false }
        let root = Path.root()
        writable_views(mut state, types, inputs, p + 0usize, parameter.ty, root, write, external, mut visiting)
    }
}
