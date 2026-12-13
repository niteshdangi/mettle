// Per-function effect summaries (`FunctionEffects` in analysis/origins.h).
import alloc.vec.List
import mettle_types.TypeStore
import super.borrow_ir.{ Place, Projection }
import super.borrow_flow.{ PlaceSet, ViewEffect, ViewEffects }
import super.borrow_views.Path

pub type PathPlaces { pub path: Path; pub places: PlaceSet }

pub type PathEffects { pub items: List<PathPlaces> }

extend PathEffects {
    pub static fn empty(): PathEffects { PathEffects(List<PathPlaces>()) }

    pub fn find(read path: Path): usize? {
        for index in 0usize..self.items.len() {
            if self.items[index].path.same(path) { return present(index + 0usize) }
        }
        none
    }

    pub mut fn at(read path: Path): usize {
        if let present(index) = self.find(path) { return index }
        self.items.push(PathPlaces(path.duplicate(), PlaceSet.empty()))
        self.items.len() - 1usize
    }

    pub mut fn add(read path: Path, read place: Place): Unit {
        let index = self.at(path)
        let _ = self.items[index].places.insert(place)
    }

    pub fn same(read other: PathEffects): bool {
        if self.items.len() != other.items.len() { return false }
        for index in 0usize..self.items.len() {
            let present(found) = other.find(self.items[index].path) else { return false }
            if !same_places(self.items[index].places, other.items[found].places) { return false }
        }
        true
    }

    pub fn duplicate(): PathEffects {
        var out = List<PathPlaces>()
        for index in 0usize..self.items.len() {
            out.push(PathPlaces(self.items[index].path.duplicate(), self.items[index].places.duplicate()))
        }
        PathEffects(take out)
    }
}

pub fn same_places(read left: PlaceSet, read right: PlaceSet): bool {
    if left.items.len() != right.items.len() { return false }
    for index in 0usize..left.items.len() {
        if !right.contains(left.items[index]) { return false }
    }
    true
}

pub fn same_view_effects(read left: ViewEffects, read right: ViewEffects): bool {
    if left.items.len() != right.items.len() { return false }
    for index in 0usize..left.items.len() {
        let present(found) = right.find(left.items[index].destination) else { return false }
        if !same_places(left.items[index].sources, right.items[found].sources) { return false }
    }
    true
}

pub type FunctionEffects {
    pub writes: ViewEffects
    pub wild_writes: ViewEffects
    // Wild writes whose source loans stay live with the destination.
    pub retained: ViewEffects
    pub write_dependencies: ViewEffects
    pub overwrites: PlaceSet
    pub returns: PathEffects
    // View paths absent from every returned value.
    pub absent_returns: List<Path>
    pub disjoint_writes: PathEffects
    // Roots here are static identities, not callee-local slots.
    pub static_returns: PathEffects
}

extend FunctionEffects {
    pub static fn empty(): FunctionEffects {
        FunctionEffects(ViewEffects.empty(), ViewEffects.empty(), ViewEffects.empty(), ViewEffects.empty(),
            PlaceSet.empty(), PathEffects.empty(), List<Path>(), PathEffects.empty(), PathEffects.empty())
    }

    pub fn same(read other: FunctionEffects): bool {
        if self.absent_returns.len() != other.absent_returns.len() { return false }
        for index in 0usize..self.absent_returns.len() {
            var found = false
            for at in 0usize..other.absent_returns.len() {
                if other.absent_returns[at].same(self.absent_returns[index]) { found = true }
            }
            if !found { return false }
        }
        same_view_effects(self.writes, other.writes) && same_view_effects(self.wild_writes, other.wild_writes) &&
            same_view_effects(self.retained, other.retained) &&
            same_view_effects(self.write_dependencies, other.write_dependencies) &&
            same_places(self.overwrites, other.overwrites) && self.returns.same(other.returns) &&
            self.disjoint_writes.same(other.disjoint_writes) && self.static_returns.same(other.static_returns)
    }

    pub fn duplicate(): FunctionEffects {
        var absent = List<Path>()
        for index in 0usize..self.absent_returns.len() {
            absent.push(self.absent_returns[index].duplicate())
        }
        FunctionEffects(self.writes.duplicate(), self.wild_writes.duplicate(), self.retained.duplicate(),
            self.write_dependencies.duplicate(), self.overwrites.duplicate(), self.returns.duplicate(),
            take absent, self.disjoint_writes.duplicate(), self.static_returns.duplicate())
    }

    pub fn can_canonicalize_types(read types: TypeStore): bool {
        for index in 0usize..self.absent_returns.len() {
            if !can_canonicalize_path(types, self.absent_returns[index]) { return false }
        }
        can_canonicalize_view_effects(types, self.writes) &&
            can_canonicalize_view_effects(types, self.wild_writes) &&
            can_canonicalize_view_effects(types, self.retained) &&
            can_canonicalize_view_effects(types, self.write_dependencies) &&
            can_canonicalize_place_set(types, self.overwrites) &&
            can_canonicalize_path_effects(types, self.returns) &&
            can_canonicalize_path_effects(types, self.disjoint_writes) &&
            can_canonicalize_path_effects(types, self.static_returns)
    }

    pub fn remap_types(read old_types: TypeStore, mut new_types: TypeStore): FunctionEffects? {
        let present(writes) = remap_view_effects(old_types, mut new_types, self.writes) else { return none }
        let present(wild_writes) = remap_view_effects(old_types, mut new_types, self.wild_writes) else { return none }
        let present(retained) = remap_view_effects(old_types, mut new_types, self.retained) else { return none }
        let present(write_dependencies) = remap_view_effects(old_types, mut new_types, self.write_dependencies) else { return none }
        let present(overwrites) = remap_place_set(old_types, mut new_types, self.overwrites) else { return none }
        let present(returns) = remap_path_effects(old_types, mut new_types, self.returns) else { return none }
        var absent = List<Path>()
        for index in 0usize..self.absent_returns.len() {
            let present(p) = remap_path(old_types, mut new_types, self.absent_returns[index]) else { return none }
            absent.push(take p)
        }
        let present(disjoint_writes) = remap_path_effects(old_types, mut new_types, self.disjoint_writes) else { return none }
        let present(static_returns) = remap_path_effects(old_types, mut new_types, self.static_returns) else { return none }
        present(FunctionEffects(take writes, take wild_writes, take retained, take write_dependencies,
            take overwrites, take returns, take absent, take disjoint_writes, take static_returns))
    }
}

fn can_canonicalize_projections(read types: TypeStore, read items: [Projection]): bool {
    for p in items {
        if !p.ty.is_unknown() && !types.can_canonicalize_type(p.ty) { return false }
    }
    true
}

fn can_canonicalize_place(read types: TypeStore, read place: Place): bool {
    can_canonicalize_projections(types, place.fields.as_slice())
}

fn can_canonicalize_path(read types: TypeStore, read path: Path): bool {
    can_canonicalize_projections(types, path.steps.as_slice())
}

fn can_canonicalize_place_set(read types: TypeStore, read set: PlaceSet): bool {
    for index in 0usize..set.items.len() {
        if !can_canonicalize_place(types, set.items[index]) { return false }
    }
    true
}

fn can_canonicalize_view_effects(read types: TypeStore, read effects: ViewEffects): bool {
    for index in 0usize..effects.items.len() {
        if !can_canonicalize_place(types, effects.items[index].destination) { return false }
        if !can_canonicalize_place_set(types, effects.items[index].sources) { return false }
    }
    true
}

fn can_canonicalize_path_effects(read types: TypeStore, read effects: PathEffects): bool {
    for index in 0usize..effects.items.len() {
        if !can_canonicalize_path(types, effects.items[index].path) { return false }
        if !can_canonicalize_place_set(types, effects.items[index].places) { return false }
    }
    true
}

fn remap_projections(read old_types: TypeStore, mut new_types: TypeStore, read items: [Projection]): List<Projection>? {
    var out = List<Projection>()
    for p in items {
        let new_ty = if p.ty.is_unknown() { p.ty } else {
            let present(rt) = new_types.remap_type_from(old_types, p.ty) else { return none }
            rt
        }
        out.push(Projection(p.kind, p.index, p.count, new_ty))
    }
    present(take out)
}

fn remap_place(read old_types: TypeStore, mut new_types: TypeStore, read place: Place): Place? {
    let present(fields) = remap_projections(old_types, mut new_types, place.fields.as_slice()) else { return none }
    present(Place(place.root, take fields))
}

fn remap_path(read old_types: TypeStore, mut new_types: TypeStore, read path: Path): Path? {
    let present(steps) = remap_projections(old_types, mut new_types, path.steps.as_slice()) else { return none }
    present(Path(take steps))
}

fn remap_place_set(read old_types: TypeStore, mut new_types: TypeStore, read set: PlaceSet): PlaceSet? {
    var items = List<Place>()
    for index in 0usize..set.items.len() {
        let present(p) = remap_place(old_types, mut new_types, set.items[index]) else { return none }
        items.push(take p)
    }
    present(PlaceSet(take items))
}

fn remap_view_effects(read old_types: TypeStore, mut new_types: TypeStore, read effects: ViewEffects): ViewEffects? {
    var items = List<ViewEffect>()
    for index in 0usize..effects.items.len() {
        let present(dest) = remap_place(old_types, mut new_types, effects.items[index].destination) else { return none }
        let present(srcs) = remap_place_set(old_types, mut new_types, effects.items[index].sources) else { return none }
        items.push(ViewEffect(take dest, take srcs))
    }
    present(ViewEffects(take items))
}

fn remap_path_effects(read old_types: TypeStore, mut new_types: TypeStore, read effects: PathEffects): PathEffects? {
    var items = List<PathPlaces>()
    for index in 0usize..effects.items.len() {
        let present(path) = remap_path(old_types, mut new_types, effects.items[index].path) else { return none }
        let present(places) = remap_place_set(old_types, mut new_types, effects.items[index].places) else { return none }
        items.push(PathPlaces(take path, take places))
    }
    present(PathEffects(take items))
}
