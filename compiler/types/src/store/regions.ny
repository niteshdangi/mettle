// Port of bootstrap/types/regions.h and regions.cpp: region identities of one compilation.
// Identities, including spelling-independent bound regions, belong to one compilation's
// TypeStore. They are not persistent or cross-store identities.
import alloc.hash_map.Map
import alloc.vec.List

pub copy type RegionId { pub index: u32 }

extend RegionId {
    pub static fn unspecified(): RegionId { RegionId(0u32) }
    pub static fn static_region(): RegionId { RegionId(1u32) }
    pub fn same(other: RegionId): bool { self.index == other.index }
    pub fn is_unspecified(): bool { self.index == 0u32 }
    pub fn is_static(): bool { self.index == 1u32 }
}

pub copy enum RegionKind { Unspecified, Static, Bound, Inference, Rigid, Local, Intersection }

pub type Region {
    pub kind: RegionKind
    pub binder: u32
    pub universe: u32
    pub name: List<u8>
    pub sources: List<RegionId>
}

pub copy type RegionScope { pub binder: u32; pub universe: u32 }
pub copy type RegionBinding { pub parameter: RegionId; pub argument: RegionId }
pub copy type RegionRequirement { pub longer: RegionId; pub shorter: RegionId }

extend RegionRequirement {
    pub fn same(other: RegionRequirement): bool { self.longer.same(other.longer) && self.shorter.same(other.shorter) }
}

pub type RegionStore {
    regions: List<Region>
    intersections: Map<List<u32>, u32>
    parents: List<u32>
    next_binder: u32
}

fn sorted_unique(take values: List<RegionId>): List<RegionId> {
    var sorted = List<RegionId>()
    for value in values.as_slice() {
        var position = 0usize
        var duplicate = false
        while position < sorted.len() {
            if sorted[position].index == value.index { duplicate = true; break }
            if sorted[position].index > value.index { break }
            position += 1usize
        }
        if !duplicate { { let copied0 = position; let copied1 = value; sorted.insert(copied0, copied1) } }
    }
    sorted
}

extend RegionStore {
    pub static fn new(): RegionStore {
        var regions = List<Region>()
        regions.push(Region(RegionKind.Unspecified, 0u32, 0u32, List<u8>(), List<RegionId>()))
        regions.push(Region(RegionKind.Static, 0u32, 0u32, b"static".to_vec(), List<RegionId>()))
        var parents = List<u32>()
        parents.push(0u32)
        RegionStore(take regions, Map<List<u32>, u32>(), take parents, 1u32)
    }

    pub mut fn binder(parent: u32 = 0u32, higher_ranked: bool = false): RegionScope {
        if parent as usize >= self.parents.len() { panic("invalid parent region universe") }
        if self.next_binder == 4294967295u32 || self.parents.len() >= 4294967295usize {
            panic("region binder identity limit exceeded")
        }
        var universe = parent
        if higher_ranked {
            universe = self.parents.len() as u32
            { let copied0 = parent; self.parents.push(copied0) }
        }
        let binder = self.next_binder
        self.next_binder += 1u32
        RegionScope(binder, universe)
    }

    mut fn add(kind: RegionKind, scope: RegionScope, take name: List<u8>): RegionId {
        if self.regions.len() >= 4294967295usize { panic("region identity limit exceeded") }
        let result = RegionId(self.regions.len() as u32)
        self.regions.push(Region(kind, scope.binder, scope.universe, take name, List<RegionId>()))
        result
    }

    pub mut fn bound(scope: RegionScope, take name: List<u8>): RegionId { self.add(RegionKind.Bound, scope, take name) }
    pub mut fn rigid(scope: RegionScope, take name: List<u8>): RegionId { self.add(RegionKind.Rigid, scope, take name) }
    pub mut fn inference(scope: RegionScope): RegionId { self.add(RegionKind.Inference, scope, List<u8>()) }
    pub mut fn local_region(scope: RegionScope): RegionId { self.add(RegionKind.Local, scope, List<u8>()) }

    pub mut fn intersection(read sources: [RegionId]): RegionId {
        var flattened = List<RegionId>()
        // An unspecified source records no constraint; it must not poison the intersection
        // with a region no relation can ever prove.
        var unspecified = false
        var specified = false
        for source in sources {
            if source.is_unspecified() {
                unspecified = true
                continue
            }
            specified = true
            let record = read self.regions[source.index as usize]
            if let RegionKind.Intersection = record.kind {
                for inner in record.sources.as_slice() { { let copied0 = inner; flattened.push(copied0) } }
            } else if !source.is_static() {
                { let copied0 = source; flattened.push(copied0) }
            }
        }
        let unique = sorted_unique(take flattened)
        if unique.is_empty() {
            return if unspecified && !specified { RegionId.unspecified() } else { RegionId.static_region() }
        }
        if unique.len() == 1usize { return unique[0usize] }
        var key = List<u32>()
        for lifetime in unique.as_slice() { { let copied0 = lifetime.index; key.push(copied0) } }
        if let present(existing) = self.intersections.get(key) { return RegionId(*existing) }
        let result = self.add(RegionKind.Intersection, RegionScope(0u32, 0u32), List<u8>())
        { let copied1 = result.index; let _ = self.intersections.insert(take key, copied1) }
        self.regions[result.index as usize].sources = take unique
        result
    }

    pub fn get(lifetime: RegionId): read Region from self { read self.regions[lifetime.index as usize] }
    pub fn len(): usize { self.regions.len() }
    pub fn contains(lifetime: RegionId): bool { (lifetime.index as usize) < self.regions.len() }

    pub fn ancestor(outer: u32, inner: u32): bool {
        if outer as usize >= self.parents.len() || inner as usize >= self.parents.len() { return false }
        var current = inner
        while current != outer && current != 0u32 { current = self.parents[current as usize] }
        outer == current
    }

    pub fn universe_parent(universe: u32): u32 { self.parents[universe as usize] }
    pub fn universe_count(): usize { self.parents.len() }

    pub fn visible(lifetime: RegionId, universe: u32): bool {
        let record = read self.regions[lifetime.index as usize]
        if let RegionKind.Intersection = record.kind {
            for source in record.sources.as_slice() {
                if !self.visible(source, universe) { return false }
            }
            return true
        }
        self.ancestor(record.universe, universe)
    }

    pub mut fn substitute(lifetime: RegionId, read bindings: [RegionBinding]): RegionId {
        for binding in bindings {
            if binding.parameter.same(lifetime) { return binding.argument }
        }
        if (if let RegionKind.Intersection = self.regions[lifetime.index as usize].kind { false } else { true }) { return lifetime }
        var sources = List<RegionId>()
        for source in self.regions[lifetime.index as usize].sources.as_slice() { { let copied0 = source; sources.push(copied0) } }
        var substituted = List<RegionId>()
        for source in sources.as_slice() { substituted.push(self.substitute(source, bindings)) }
        self.intersection(substituted.as_slice())
    }
}
