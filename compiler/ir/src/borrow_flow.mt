// The analysis core ported from bootstrap/analysis/place_tree.cpp and the
// graph, loan and effect helpers of bootstrap/analysis/origins.cpp.
// Sets are sorted lists so iteration order matches the seed's std::set.
import alloc.vec.List
import super.borrow_ir.{ copy_sizes }
import mettle_types.TypeStore
import mettle_types.store.records.TypeId
import super.borrow_ir.{ BorrowExit, BorrowFunction, Place, Projection, WithinFlow, projected_type }

// Origin ids, ascending.
pub type Origins { pub items: List<usize> }

extend Origins {
    pub static fn empty(): Origins { Origins(List<usize>()) }
    pub static fn single(id: usize): Origins {
        var items = List<usize>()
        { let copied0 = id; items.push(copied0) }
        Origins(take items)
    }

    pub fn duplicate(): Origins { Origins(copy_sizes(self.items.as_slice())) }
    pub fn len(): usize { self.items.len() }
    pub fn is_empty(): bool { self.items.is_empty() }

    fn lower_bound(id: usize): usize {
        var first = 0usize
        var end = self.items.len()
        while first < end {
            let mid = first + (end - first) / 2usize
            if self.items[mid] < id { first = mid + 1usize } else { end = mid }
        }
        first
    }

    pub fn contains(id: usize): bool {
        let index = self.lower_bound(id)
        index < self.items.len() && self.items[index] == id
    }

    pub mut fn insert(id: usize): bool {
        let index = self.lower_bound(id)
        if index < self.items.len() && self.items[index] == id { return false }
        { let copied0 = id; self.items.insert(index, copied0) }
        true
    }

    pub mut fn remove(id: usize): bool {
        let index = self.lower_bound(id)
        if index == self.items.len() || self.items[index] != id { return false }
        let _ = self.items.remove(index)
        true
    }

    pub mut fn join(read other: Origins): bool {
        if other.is_empty() { return false }
        if other.len() == 1usize {
            let id = other.items[0usize]
            return self.insert(id)
        }
        // Skip the common prefix without allocating if all incoming ids are present.
        var left = 0usize
        var right = 0usize
        while right < other.len() {
            let id = other.items[right]
            while left < self.len() && self.items[left] < id { left += 1usize }
            if left == self.len() || self.items[left] != id { break }
            left += 1usize
            right += 1usize
        }
        if right == other.len() { return false }

        var merged = alloc.vec.with_capacity<usize>(self.len() + other.len() - right)
        for index in 0usize..left { let id = self.items[index]; merged.push(id) }
        while left < self.len() && right < other.len() {
            let a = self.items[left]
            let b = other.items[right]
            if a <= b { left += 1usize }
            if b <= a { right += 1usize }
            merged.push(if a < b { a } else { b })
        }
        for index in left..self.len() { let id = self.items[index]; merged.push(id) }
        for index in right..other.len() { let id = other.items[index]; merged.push(id) }
        self.items = take merged
        true
    }
}

pub type PlaceSet { pub items: List<Place> }

extend PlaceSet {
    pub static fn empty(): PlaceSet { PlaceSet(List<Place>()) }

    pub fn contains(read place: Place): bool {
        for index in 0usize..self.items.len() {
            if self.items[index].same(place) { return true }
        }
        false
    }

    pub mut fn insert(read place: Place): bool {
        if self.contains(place) { return false }
        self.items.push(place.duplicate())
        true
    }

    pub mut fn join(read other: PlaceSet): bool {
        var changed = false
        for index in 0usize..other.items.len() {
            if self.insert(other.items[index]) { changed = true }
        }
        changed
    }

    pub fn duplicate(): PlaceSet {
        var result = PlaceSet.empty()
        for index in 0usize..self.items.len() { result.items.push(self.items[index].duplicate()) }
        result
    }

    // The members also present in `other`.
    pub fn intersection(read other: PlaceSet): PlaceSet {
        var result = PlaceSet.empty()
        for index in 0usize..self.items.len() {
            if other.contains(self.items[index]) { result.items.push(self.items[index].duplicate()) }
        }
        result
    }
}

// What each place currently holds a view of.
pub type MemoryEntry { pub place: Place; pub sources: Origins }
pub type Memory { pub entries: List<MemoryEntry> }

extend Memory {
    pub static fn empty(): Memory { Memory(List<MemoryEntry>()) }

    fn find(read place: Place): usize? {
        for index in 0usize..self.entries.len() {
            if self.entries[index].place.same(place) { return present(index + 0usize) }
        }
        none
    }

    pub mut fn add(read place: Place, read sources: Origins): bool {
        if let present(index) = self.find(place) { return self.entries[index].sources.join(sources) }
        self.entries.push(MemoryEntry(place.duplicate(), sources.duplicate()))
        true
    }

    pub mut fn join(read other: Memory): bool {
        var changed = false
        for index in 0usize..other.entries.len() {
            if self.add(other.entries[index].place, other.entries[index].sources) { changed = true }
        }
        changed
    }

    pub fn get(read place: Place): Origins {
        if let present(index) = self.find(place) { return self.entries[index].sources.duplicate() }
        Origins.empty()
    }

    // Drops every entry at or below `place`.
    pub mut fn remove_under(read place: Place): Unit {
        var kept = List<MemoryEntry>()
        for index in 0usize..self.entries.len() {
            if !place.contains(self.entries[index].place) {
                kept.push(MemoryEntry(self.entries[index].place.duplicate(), self.entries[index].sources.duplicate()))
            }
        }
        self.entries = take kept
    }

    pub mut fn remove_root(root: i64): Unit {
        var kept = List<MemoryEntry>()
        for index in 0usize..self.entries.len() {
            if self.entries[index].place.root != root {
                kept.push(MemoryEntry(self.entries[index].place.duplicate(), self.entries[index].sources.duplicate()))
            }
        }
        self.entries = take kept
    }

    pub fn duplicate(): Memory {
        var result = Memory.empty()
        for index in 0usize..self.entries.len() {
            result.entries.push(MemoryEntry(self.entries[index].place.duplicate(), self.entries[index].sources.duplicate()))
        }
        result
    }

    pub fn same(read other: Memory): bool {
        if self.entries.len() != other.entries.len() { return false }
        for index in 0usize..self.entries.len() {
            let present(found) = other.find(self.entries[index].place) else { return false }
            let left = read self.entries[index].sources
            let right = read other.entries[found].sources
            if left.len() != right.len() { return false }
            for at in 0usize..left.len() {
                if left.items[at] != right.items[at] { return false }
            }
        }
        true
    }

    pub fn contents(read place: Place): Origins {
        var result = Origins.empty()
        for index in 0usize..self.entries.len() {
            let location = read self.entries[index].place
            if location.root != place.root { continue }
            if location.same(place) || ((place.imprecise() || location.imprecise()) && place.overlaps(location)) {
                let _ = result.join(self.entries[index].sources)
            }
        }
        result
    }
}

// Every borrowed place of a function, as a tree rooted at its locals.
pub type PlaceEntry {
    pub place: Place
    pub children: List<usize>
    pub total_fields: usize
    pub first: usize
    pub last: usize
}

pub type PlaceTree {
    pub entries: List<PlaceEntry>
    order: List<usize>
}

extend PlaceTree {
    pub static fn build(read function: BorrowFunction, read types: TypeStore): PlaceTree {
        var tree = PlaceTree(List<PlaceEntry>(), List<usize>())
        for local_id in 0usize..function.locals.len() {
            let root = Place.of_local(local_id)
            let _ = tree.add(function, types, root)
        }
        for block in 0usize..function.blocks.len() {
            let instructions = read function.blocks[block].instructions
            for index in 0usize..instructions.len() {
                if !instructions[index].op.names_place() { continue }
                if let present(place) = instructions[index].place.as_view() {
                    let _ = tree.add(function, types, place)
                }
            }
        }
        for local_id in 0usize..function.locals.len() {
            let root = Place.of_local(local_id)
            if let present(index) = tree.find(root) { tree.linearize(index) }
        }
        tree
    }

    fn find(read place: Place): usize? {
        for index in 0usize..self.entries.len() {
            if self.entries[index].place.same(place) { return present(index + 0usize) }
        }
        none
    }

    pub fn index(read place: Place): usize? {
        if let present(found) = self.find(place) { return present(found) }
        var canonical = place.canonical()
        let count = canonical.fields.len()
        if count > 0usize && canonical.fields[count - 1usize].is_slice() { let _ = canonical.fields.pop() }
        self.find(canonical)
    }

    // A place that does not type is left out, so its accesses fall back to the
    // enclosing entry.
    mut fn add(read function: BorrowFunction, read types: TypeStore, read place: Place): usize? {
        if let present(found) = self.find(place) { return present(found) }
        var canonical = place.canonical()
        let count = canonical.fields.len()
        if count > 0usize && canonical.fields[count - 1usize].is_slice() { let _ = canonical.fields.pop() }
        if !canonical.same(place) { return self.add(function, types, canonical) }
        var parent: usize? = none
        if place.fields.len() > 0usize {
            let owner = place.prefix(place.fields.len() - 1usize)
            parent = self.add(function, types, owner)
        }
        let present(ty) = projected_type(types, function.locals[place.root as usize].ty, place.fields.as_slice()) else { return none }
        let fields = if types.is_product(ty) { types.product(ty).fields.len() } else { 0usize }
        let id = self.entries.len()
        self.entries.push(PlaceEntry(place.duplicate(), List<usize>(), fields, 0usize, 0usize))
        if let present(above) = parent { { let copied0 = id; self.entries[above].children.push(copied0) } }
        present(id)
    }

    mut fn linearize(index: usize): Unit {
        self.entries[index].first = self.order.len()
        { let copied0 = index; self.order.push(copied0) }
        for child in 0usize..self.entries[index].children.len() {
            let next = self.entries[index].children[child]
            self.linearize(next)
        }
        self.entries[index].last = self.order.len()
    }

    // A write to a union field overwrites the whole union.
    fn write_root(read function: BorrowFunction, read types: TypeStore, index: usize): usize {
        let place = read self.entries[index].place
        for position in 0usize..place.fields.len() {
            let owner = place.prefix(position)
            if let present(ty) = projected_type(types, function.locals[place.root as usize].ty, owner.fields.as_slice()),
                types.is_product(ty), types.product(ty).layout.union_type {
                if let present(found) = self.index(owner) { return found }
            }
        }
        index
    }

    pub fn subtree(index: usize): List<usize> {
        var result = List<usize>()
        for position in self.entries[index].first..self.entries[index].last { { let copied0 = self.order[position]; result.push(copied0) } }
        result
    }

    pub fn written(read function: BorrowFunction, read types: TypeStore, index: usize): List<usize> {
        self.subtree(self.write_root(function, types, index))
    }

    pub fn set(read function: BorrowFunction, read types: TypeStore, mut state: List<bool>, index: usize, value: bool): Unit {
        let written = self.written(function, types, index)
        for position in 0usize..written.len() { state[written[position]] = value }
    }

    pub fn all(read state: List<bool>, index: usize): bool {
        let entry = read self.entries[index]
        if entry.total_fields == 0usize { return state[index] }
        if entry.children.len() < entry.total_fields && !state[index] { return false }
        for child in 0usize..entry.children.len() {
            if !self.all(state, entry.children[child]) { return false }
        }
        true
    }

    pub fn any(read state: List<bool>, index: usize): bool {
        let entry = read self.entries[index]
        if entry.total_fields == 0usize { return state[index] }
        if entry.children.len() < entry.total_fields && state[index] { return true }
        for child in 0usize..entry.children.len() {
            if self.any(state, entry.children[child]) { return true }
        }
        false
    }
}

pub type Target { pub place: Place; pub authority: Origins }

extend Target {
    pub fn duplicate(): Target { Target(self.place.duplicate(), self.authority.duplicate()) }
}

pub type Loan {
    pub exclusive: bool
    pub targets: List<Target>
    // Referents of exclusive views stored in the borrowed places: the borrow
    // freezes them against access that does not go through it.
    pub frozen: List<Target>
    pub parents: Origins
    // Parents that keep this loan's referents unavailable while live but whose
    // own storage the loan does not borrow.
    pub borrowed: Origins
    pub disjoint_outputs: Origins
    pub disjoint_replacements: Origins
    pub parameter: usize?
    pub reserved: bool
    pub interior_root: bool
    pub interior_payload: bool
}

extend Loan {
    pub static fn empty(): Loan {
        Loan(false, List<Target>(), List<Target>(), Origins.empty(), Origins.empty(), Origins.empty(), Origins.empty(),
            none, false, false, false)
    }
}

// Loans indexed by origin id; `used` marks the ids that name a loan.
pub type LoanTable { pub items: List<Loan>; pub used: List<bool> }

extend LoanTable {
    pub static fn empty(): LoanTable { LoanTable(List<Loan>(), List<bool>()) }

    pub fn find(id: usize): (read Loan from self)? {
        if id >= self.items.len() || !self.used[id] { return none }
        present(read self.items[id])
    }

    // Creates the loan if the id names none yet.
    pub mut fn ensure(id: usize): Unit {
        while self.items.len() <= id {
            self.items.push(Loan.empty())
            { let copied0 = false; self.used.push(copied0) }
        }
        self.used[id] = true
    }

    pub fn count(): usize {
        var total = 0usize
        for id in 0usize..self.used.len() {
            if self.used[id] { total += 1usize }
        }
        total
    }

    pub fn ancestors(read origins: Origins): Origins {
        var result = origins.duplicate()
        var work = copy_sizes(origins.items.as_slice())
        while let present(id) = work.pop() {
            let present(loan) = self.find(id) else { continue }
            for index in 0usize..loan.parents.len() {
                let parent = loan.parents.items[index]
                if { let copied0 = parent; result.insert(copied0) } { { let copied0 = parent; work.push(copied0) } }
            }
        }
        result
    }

    // Like `ancestors`, but without the parents a loan only keeps unavailable.
    pub fn strong_ancestors(read origins: Origins): Origins {
        var result = origins.duplicate()
        var work = copy_sizes(origins.items.as_slice())
        while let present(id) = work.pop() {
            let present(loan) = self.find(id) else { continue }
            for index in 0usize..loan.parents.len() {
                let parent = loan.parents.items[index]
                if !loan.borrowed.contains(parent) && { let copied0 = parent; result.insert(copied0) } { { let copied0 = parent; work.push(copied0) } }
            }
        }
        result
    }

    pub fn disjoint(read authority: Origins, other: usize): bool {
        let seed = Origins.single(other)
        let relatives = self.ancestors(seed)
        for position in 0usize..authority.len() {
            let source = authority.items[position]
            let present(loan) = self.find(source) else { continue }
            for index in 0usize..loan.disjoint_replacements.len() {
                if relatives.contains(loan.disjoint_replacements.items[index]) { return true }
            }
            if relatives.contains(source) { continue }
            let own = Origins.single(source)
            let parents = self.ancestors(own)
            for index in 0usize..loan.disjoint_outputs.len() {
                let sibling = loan.disjoint_outputs.items[index]
                if relatives.contains(sibling) && !parents.contains(sibling) { return true }
            }
        }
        false
    }
}

pub fn reverse_postorder(read function: BorrowFunction): List<usize> {
    let count = function.blocks.len()
    var order = List<usize>()
    var seen = List<bool>()
    seen.resize(count, false)
    var stack = List<(usize, usize)>()
    if count > 0usize {
        seen[0usize] = true
        stack.push((0usize, 0usize))
    }
    while let present((block, next)) = stack.pop() {
        let successors = function.blocks[block].exit.successors()
        if next >= successors.len() {
            { let copied0 = block; order.push(copied0) }
            continue
        }
        let target = successors[next]
        stack.push((block, next + 1usize))
        if !seen[target] {
            seen[target] = true
            stack.push((target, 0usize))
        }
    }
    var result = List<usize>()
    var position = order.len()
    while position > 0usize {
        position -= 1usize
        { let copied0 = order[position]; result.push(copied0) }
    }
    for block in 0usize..count {
        if !seen[block] { result.push(block + 0usize) }
    }
    result
}

// Whether each block lies on a cycle, computed in O(V + E) via iterative Tarjan SCC.
pub fn cyclic_blocks(read function: BorrowFunction): List<bool> {
    let count = function.blocks.len()
    var cyclic = List<bool>()
    cyclic.resize(count, false)
    if count == 0usize { return cyclic }

    var adj = List<List<usize>>()
    for block in 0usize..count {
        let successors = function.blocks[block].exit.successors()
        for index in 0usize..successors.len() {
            if successors[index] == block { cyclic[block] = true }
        }
        adj.push(take successors)
    }

    var disc = List<usize>()
    disc.resize(count, 0usize)
    var low = List<usize>()
    low.resize(count, 0usize)
    var on_stack = List<bool>()
    on_stack.resize(count, false)
    var tarjan_stack = List<usize>()
    var call_node = List<usize>()
    var call_edge = List<usize>()
    var next_disc = 1usize

    for start in 0usize..count {
        if disc[start] != 0usize { continue }
        disc[start] = next_disc
        low[start] = next_disc
        next_disc += 1usize
        tarjan_stack.push(start + 0usize)
        on_stack[start] = true
        call_node.push(start + 0usize)
        call_edge.push(0usize)

        while !call_node.is_empty() {
            let depth = call_node.len() - 1usize
            let v = call_node[depth]
            let edge_idx = call_edge[depth]
            if edge_idx < adj[v].len() {
                call_edge[depth] = edge_idx + 1usize
                let w = adj[v][edge_idx]
                if w >= count { continue }
                if disc[w] == 0usize {
                    disc[w] = next_disc
                    low[w] = next_disc
                    next_disc += 1usize
                    tarjan_stack.push(w + 0usize)
                    on_stack[w] = true
                    call_node.push(w + 0usize)
                    call_edge.push(0usize)
                } else if on_stack[w] && disc[w] < low[v] {
                    low[v] = disc[w]
                }
            } else {
                let _ = call_node.pop()
                let _ = call_edge.pop()
                if low[v] == disc[v] {
                    var members = List<usize>()
                    while let present(member) = tarjan_stack.pop() {
                        on_stack[member] = false
                        members.push(member + 0usize)
                        if member == v { break }
                    }
                    if members.len() > 1usize {
                        for m in 0usize..members.len() {
                            cyclic[members[m]] = true
                        }
                    }
                }
                if !call_node.is_empty() {
                    let parent = call_node[call_node.len() - 1usize]
                    if low[v] < low[parent] { low[parent] = low[v] }
                }
            }
        }
    }
    cyclic
}

// The places written on every path that returns. `written` lists what each
// block overwrites.
pub fn overwrites(read function: BorrowFunction, read written: List<PlaceSet>): PlaceSet {
    let count = function.blocks.len()
    var inputs = List<PlaceSet?>()
    var outputs = List<PlaceSet?>()
    for _ in 0usize..count {
        inputs.push(none)
        outputs.push(none)
    }
    var work = List<usize>()
    if count > 0usize {
        inputs[0usize] = present(PlaceSet.empty())
        work.push(0usize)
    }
    var head = 0usize
    while head < work.len() {
        let block = work[head]
        head += 1usize
        var state = inputs[block].as_view().or_panic().duplicate()
        let _ = state.join(written[block])
        if let present(old) = outputs[block].as_view(), old.items.len() == state.items.len() { continue }
        let successors = function.blocks[block].exit.successors()
        for index in 0usize..successors.len() {
            let next = successors[index]
            var merged = state.duplicate()
            if let present(prior) = inputs[next].as_view() {
                merged = prior.intersection(state)
                if merged.items.len() == prior.items.len() { continue }
            }
            inputs[next] = present(take merged)
            { let copied0 = next; work.push(copied0) }
        }
        outputs[block] = present(take state)
    }
    var result: PlaceSet? = none
    for block in 0usize..count {
        if let BorrowExit.Return = function.blocks[block].exit.kind, let present(state) = outputs[block].as_view() {
            let merged = if let present(prior) = result.as_view() { prior.intersection(state) } else { state.duplicate() }
            result = present(take merged)
        }
    }
    if let present(found) = result.as_view() { found.duplicate() } else { PlaceSet.empty() }
}

pub type ViewEffect { pub destination: Place; pub sources: PlaceSet }

pub type ViewEffects { pub items: List<ViewEffect> }

extend ViewEffects {
    pub static fn empty(): ViewEffects { ViewEffects(List<ViewEffect>()) }

    pub fn find(read destination: Place): usize? {
        for index in 0usize..self.items.len() {
            if self.items[index].destination.same(destination) { return present(index + 0usize) }
        }
        none
    }

    // The entry for a destination, created empty if absent.
    pub mut fn at(read destination: Place): usize {
        if let present(index) = self.find(destination) { return index }
        self.items.push(ViewEffect(destination.duplicate(), PlaceSet.empty()))
        self.items.len() - 1usize
    }

    pub mut fn add(read destination: Place, read source: Place): bool {
        for index in 0usize..self.items.len() {
            if self.items[index].destination.same(destination) { return self.items[index].sources.insert(source) }
        }
        var sources = PlaceSet.empty()
        let _ = sources.insert(source)
        self.items.push(ViewEffect(destination.duplicate(), take sources))
        true
    }

    pub fn duplicate(): ViewEffects {
        var out = List<ViewEffect>()
        for index in 0usize..self.items.len() {
            out.push(ViewEffect(self.items[index].destination.duplicate(), self.items[index].sources.duplicate()))
        }
        ViewEffects(take out)
    }
}

// What a `Within` bound permits a callee to retain: views in the source
// argument, stored anywhere reachable from the target argument. `paths` lists
// the view paths of each parameter's type.
pub fn retain_within(read function: BorrowFunction, read paths: List<List<Place>>, mut wild: ViewEffects,
    mut retained: ViewEffects): Unit {
    for position in 0usize..function.within_flows.len() {
        let flow: WithinFlow = function.within_flows[position]
        if flow.source >= function.parameters || flow.target >= function.parameters { continue }
        let destination = Place.of_local(flow.target)
        let sources = read paths[flow.source]
        for index in 0usize..sources.len() {
            var place = sources[index].duplicate()
            place.project(Projection.dereference())
            let _ = wild.add(destination, place)
            let _ = retained.add(destination, place)
        }
    }
}
