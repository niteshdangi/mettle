// Per-function effect summaries (`FunctionEffects` in analysis/origins.h).
import alloc.vec.List
import super.borrow_ir.Place
import super.borrow_flow.{ PlaceSet, ViewEffects }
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
}
