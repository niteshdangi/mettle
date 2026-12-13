import alloc.hash_map.{ Map, Set }
import alloc.vec.List
import mettle_foundation.Span
import super.super.{ CheckError, CheckPhase, FunctionId }

internal copy type PlaceRoot { internal parameter: bool; internal index: usize }
internal type PlacePath { internal root: PlaceRoot; internal fields: List<usize> }

// A borrow retained by another place. It lives outside the loan stack, so
// statement and block releases cannot end it before its owner dies.
internal copy type Pin { internal owner: PlaceRoot; node: usize; mode: LoanMode; span: Span }

internal type ViewWrite {
    internal target: PlaceRoot
    internal field: usize
    internal source: PlacePath
    internal mode: LoanMode
    internal definite: bool
    internal span: Span
}

internal copy enum LoanMode { Shared, Reserved, Exclusive }
copy type LoanCounts { readers: usize; reserved: usize; exclusive: usize }
copy type LoanNode { root: PlaceRoot; parent: usize?; tree: LoanCounts; leaf: LoanCounts }
internal copy type HeldLoan { index: usize; internal mode: LoanMode; active: bool; serial: usize; internal holder: usize?; internal field: usize? }
type LoopAccess { path: PlacePath; mode: LoanMode; span: Span; killed: Set<(usize, usize)> }
internal type LoanIndex {
    internal call_targets: Map<usize, FunctionId>
    internal call_sources: Map<u32, List<mettle_syntax.NodeId>>
    internal loop_results: Map<u32, List<HeldLoan>>
    internal arms: Map<u32, (List<ViewWrite>, List<HeldLoan>)>
    internal transfers: Map<(u32, usize, usize), (usize, usize)>
    internal erased_sources: Map<usize, mettle_syntax.NodeId>
    accesses: Map<u32, List<LoopAccess>>
    projections: List<usize>
    roots: Map<(bool, usize), usize>
    edges: Map<(usize, usize), usize>
    nodes: List<LoanNode>
    held: List<HeldLoan>
    next_serial: usize
    internal writes: List<ViewWrite>
    parts: List<(usize, usize)>
    paths: Map<(usize, usize), usize>
    internal exits: Map<(u32, bool), List<List<ViewWrite>>>
    carried: Map<usize, List<HeldLoan>>
    holders: Map<usize, (usize, usize, u32)>
    internal block_start: usize
    internal block_end: u32
    pins: List<Pin>
    internal arm_pins: Map<u32, List<Pin>>
    loop_pins: Map<u32, (usize, usize)>
    internal closure_params: Map<usize, usize>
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
    internal static fn new(): LoanIndex {
        LoanIndex(Map<usize, FunctionId>(), Map<u32, List<mettle_syntax.NodeId>>(),
            Map<u32, List<HeldLoan>>(), Map<u32, (List<ViewWrite>, List<HeldLoan>)>(),
            Map<(u32, usize, usize), (usize, usize)>(), Map<usize, mettle_syntax.NodeId>(),
            Map<u32, List<LoopAccess>>(), List<usize>(), Map<(bool, usize), usize>(),
            Map<(usize, usize), usize>(), List<LoanNode>(), List<HeldLoan>(), 0usize, List<ViewWrite>(),
            List<(usize, usize)>(), Map<(usize, usize), usize>(), Map<(u32, bool), List<List<ViewWrite>>>(),
            Map<usize, List<HeldLoan>>(), Map<usize, (usize, usize, u32)>(), 0usize, 0u32,
            List<Pin>(), Map<u32, List<Pin>>(), Map<u32, (usize, usize)>(), Map<usize, usize>())
    }

    internal fn mark(): usize { self.held.len() }

    internal fn pin_mark(): usize { self.pins.len() }

    internal mut fn pin(owner: PlaceRoot, read path: PlacePath, mode: LoanMode, span: Span): Unit {
        self.acquire(path, mode)
        let loan = self.held.pop().or_panic()
        self.pins.push(Pin(owner, loan.index, mode, span))
    }

    internal mut fn detach_pins(mark: usize): List<Pin> {
        var detached = List<Pin>()
        while self.pins.len() > mark {
            let pin = self.pins.pop().or_panic()
            self.count_pin(pin, false)
            detached.push(pin)
        }
        detached.reverse()
        take detached
    }

    internal mut fn attach_pins(read saved: List<Pin>): Unit {
        for pin in saved.as_slice() {
            let copied = pin
            self.count_pin(copied, true)
            self.pins.push(copied)
        }
    }

    // Ends the borrows held by locals that leave scope here.
    internal mut fn expire_pins(boundary: usize): Unit {
        if self.pins.is_empty() { return }
        let all = self.detach_pins(0usize)
        for pin in all.as_slice() {
            if !pin.owner.parameter && pin.owner.index >= boundary { continue }
            let copied = pin
            self.count_pin(copied, true)
            self.pins.push(copied)
        }
    }

    mut fn count_pin(pin: Pin, adding: bool): Unit {
        self.nodes[pin.node].leaf.change(pin.mode, adding)
        var ancestor = present(pin.node)
        while let present(index) = ancestor {
            self.nodes[index].tree.change(pin.mode, adding)
            ancestor = self.nodes[index].parent
        }
    }

    internal mut fn start_loop(id: u32, locals: usize): Unit {
        let _ = self.loop_pins.insert(id, (self.pins.len(), locals))
    }

    // A borrow retained during one iteration is still live in the next, unless
    // its source is a new local each time round.
    internal fn pin_edge(id: u32): List<ViewWrite> {
        var effects = List<ViewWrite>()
        let present(start) = self.loop_pins.get(id) else { return take effects }
        for pos in start.0..self.pins.len() {
            let pin = self.pins[pos]
            let path = self.source_path(HeldLoan(pin.node, pin.mode, true, 0usize, none, none))
            if !path.root.parameter && path.root.index >= start.1 { continue }
            effects.push(ViewWrite(pin.owner, 18446744073709551615usize, take path, pin.mode, false, pin.span))
        }
        take effects
    }

    internal fn conflict(root: PlaceRoot, fields: read [usize], access: LoanMode): LoanMode? {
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

    internal mut fn acquire(read path: PlacePath, mode: LoanMode): Unit {
        let key = (path.root.parameter, path.root.index)
        let empty = LoanCounts(0usize, 0usize, 0usize)
        var index = if let present(root) = self.roots.get(key) { *root } else {
            let added = self.nodes.len()
            self.projections.push(0usize)
            self.nodes.push(LoanNode(path.root, none, empty, empty))
            let slot = added
            let _ = self.roots.insert(key, slot)
            added
        }
        self.nodes[index].tree.change(mode, true)
        for field in path.fields.as_slice() {
            let edge = (index, field)
            index = if let present(next) = self.edges.get(edge) { *next } else {
                let added = self.nodes.len()
                self.projections.push(field + 0usize)
                self.nodes.push(LoanNode(path.root, present(index), empty, empty))
                let slot = added
                let _ = self.edges.insert(edge, slot)
                added
            }
            self.nodes[index].tree.change(mode, true)
        }
        self.nodes[index].leaf.change(mode, true)
        self.next_serial += 1usize
        self.held.push(HeldLoan(index, mode, true, self.next_serial, none, none))
    }

    // The path trie is append-only. Keep node identities, never indices
    // into the temporary loan stack, when a binding carries a borrow.
    internal fn snapshot(mark: usize): List<HeldLoan> {
        var saved = List<HeldLoan>()
        for slot in mark..self.held.len() {
            let loan = self.held[slot]
            if loan.active && loan.holder.is_none() { saved.push(loan) }
        }
        take saved
    }

    internal mut fn remember(binding: usize, mark: usize): Unit {
        let saved = self.snapshot(mark)
        if !saved.is_empty() { let _ = self.carried.insert(binding, take saved) }
    }

    internal fn snapshot_range(begin: usize, end: usize): List<HeldLoan> {
        var saved = List<HeldLoan>()
        for slot in begin..end {
            let loan = self.held[slot]
            if loan.active && loan.holder.is_none() { saved.push(loan) }
        }
        take saved
    }

    internal fn has_carried(): bool { !self.carried.is_empty() }

    internal mut fn track_holder(binding: usize, start: usize, end: u32): Unit {
        self.attach_holder(binding, start)
        let limit = self.held.len()
        let _ = self.holders.insert(binding, (start, limit, end))
    }

    internal fn holder_end(binding: usize): u32? {
        if let present(info) = self.holders.get(binding) { present(info.2) } else { none }
    }

    // Intern paths from leaf to root so wrapping a product preserves
    // each inner field and costs one lookup per carried loan.
    internal mut fn prepend_field(field: usize, suffix: usize): usize {
        if let present(key) = self.paths.get((field, suffix)) { return *key }
        let key = self.paths.len() + 1usize
        self.parts.push((field, suffix))
        let _ = self.paths.insert((field, suffix), key + 0usize)
        key
    }

    internal mut fn field_path(read fields: [usize]): usize {
        self.prefix_path(fields, 0usize)
    }

    // The outer holder is unchanged until its branch joins. Within that
    // branch, reads must see the pending replacements in execution order.
    internal fn projected(binding: usize, read prefix: [usize]): List<HeldLoan> {
        var result = List<HeldLoan>()
        var candidates = List<HeldLoan>()
        var replaced = Set<usize>()
        var pos = self.writes.len()
        while pos > 0usize {
            pos -= 1usize
            let effect = read self.writes[pos]
            if effect.target.index != binding || replaced.contains(effect.field) { continue }
            let root = effect.source.root
            let present(start) = self.roots.get((root.parameter, root.index)) else { continue }
            var index = *start
            for component in effect.source.fields.as_slice() {
                let present(next) = self.edges.get((index, component)) else { break }
                index = *next
            }
            candidates.push(HeldLoan(index, effect.mode, true, 0usize, none, present(effect.field)))
            if effect.definite { let _ = replaced.insert(effect.field + 0usize) }
        }
        if let present(saved) = self.carried.get(binding) {
            for loan in saved.as_slice() {
                if let present(key) = loan.field, replaced.contains(key) { continue }
                let copied = loan
                candidates.push(copied)
            }
        }
        for loan in candidates.as_slice() {
            let field = loan.field
            var suffix = field.or(0usize)
            var matches = true
            for component in prefix {
                if suffix == 0usize || self.parts[suffix - 1usize].0 != component {
                    matches = false
                    break
                }
                suffix = self.parts[suffix - 1usize].1
            }
            if matches {
                result.push(HeldLoan(loan.index, loan.mode, true, loan.serial, none, present(suffix)))
            }
        }
        take result
    }

    internal mut fn prefix_path(read prefix: [usize], suffix: usize): usize {
        var key = suffix
        var pos = prefix.len()
        while pos > 0usize {
            pos -= 1usize
            key = self.prepend_field(prefix[pos], key)
        }
        key
    }

    internal mut fn mark_field(start: usize, field: usize): Unit {
        for slot in start..self.held.len() {
            let previous = self.held[slot].field
            let suffix = previous.or(0usize)
            let key = self.prepend_field(field, suffix)
            self.held[slot].field = present(key)
        }
    }

    internal mut fn set_path(slot: usize, path: usize): Unit {
        self.held[slot].field = present(path)
    }

    internal fn source_path(loan: HeldLoan): PlacePath {
        var index = loan.index
        var fields = List<usize>()
        while let present(parent) = self.nodes[index].parent {
            fields.push(self.projections[index] + 0usize)
            index = parent
        }
        fields.reverse()
        PlacePath(self.nodes[index].root, take fields)
    }

    internal mut fn note_access(id: u32, mark: usize, root: PlaceRoot, fields: read [usize],
        mode: LoanMode, span: Span): Unit {
        var killed = Set<(usize, usize)>()
        for pos in mark..self.writes.len() {
            let effect = read self.writes[pos]
            if effect.definite { let _ = killed.insert((effect.target.index, effect.field)) }
        }
        var entries = self.accesses.remove(id).or(List<LoopAccess>())
        entries.push(LoopAccess(PlacePath(root, fields.to_vec()), mode, span, take killed))
        let _ = self.accesses.insert(id, take entries)
    }

    // Backedge sources can reach an earlier access on a later iteration.
    // A definite overwrite on the way to that access kills the incoming loan.
    internal mut fn check_backedges(id: u32, read edges: List<List<ViewWrite>>): Unit throws CheckError {
        let present(entries) = self.accesses.remove(id) else { return }
        for edge in edges.as_slice() {
            for effect in edge.as_slice() {
                for access in entries.as_slice() {
                    if access.path.root.parameter != effect.source.root.parameter ||
                        access.path.root.index != effect.source.root.index ||
                        access.killed.contains((effect.target.index, effect.field)) { continue }
                    if let LoanMode.Shared = effect.mode, let LoanMode.Shared | LoanMode.Reserved = access.mode { continue }
                    let a = access.path.fields.as_slice()
                    let b = effect.source.fields.as_slice()
                    let n = if a.len() < b.len() { a.len() } else { b.len() }
                    if read a[0usize..n] != read b[0usize..n] { continue }
                    throw CheckError(CheckPhase.Ownership, access.span, match effect.mode {
                        LoanMode.Shared => "access or storage conflicts with a live read loan",
                        _ => "access or storage conflicts with a live exclusive loan"
                    })
                }
            }
        }
    }

    internal mut fn record_exit(id: u32, mark: usize, backedge: bool): Unit {
        var effects = List<ViewWrite>()
        for pos in mark..self.writes.len() {
            let effect = read self.writes[pos]
            let source = PlacePath(effect.source.root, effect.source.fields.as_slice().to_vec())
            effects.push(ViewWrite(effect.target, effect.field, take source, effect.mode, effect.definite, effect.span))
        }
        var paths = self.exits.remove((id, backedge)).or(List<List<ViewWrite>>())
        paths.push(take effects)
        let _ = self.exits.insert((id, backedge), take paths)
    }

    internal mut fn attach_holder(binding: usize, start: usize): Unit {
        for slot in start..self.held.len() {
            if self.held[slot].holder.is_none() { self.held[slot].holder = present(binding) }
        }
    }

    internal mut fn replace_field(binding: usize, field: usize): Unit {
        for slot in 0usize..self.held.len() {
            let loan = self.held[slot]
            if loan.holder == present(binding) && loan.field == present(field) { self.release(slot) }
        }
    }

    internal mut fn refresh_holder(binding: usize): Unit {
        var saved = List<HeldLoan>()
        for slot in 0usize..self.held.len() {
            let loan = self.held[slot]
            if loan.active && loan.holder == present(binding) { saved.push(loan) }
        }
        let _ = self.carried.insert(binding, take saved)
    }

    internal mut fn inherit_loans(binding: usize): Unit {
        if !self.carried.contains_key(binding) { return }
        let empty = List<usize>()
        let saved = self.projected(binding, empty.as_slice())
        self.resume(saved)
    }

    internal mut fn record_result(id: u32, mark: usize): Unit {
        let incoming = self.snapshot(mark)
        if incoming.is_empty() { return }
        var saved = self.loop_results.remove(id).or(List<HeldLoan>())
        for loan in incoming.as_slice() {
            let copied = loan
            saved.push(copied)
        }
        let _ = self.loop_results.insert(id, take saved)
    }

    internal mut fn resume(read saved: List<HeldLoan>): Unit {
        restore_loans(mut self.nodes, mut self.held, mut self.next_serial, saved)
    }

    internal fn check_escape(mark: usize, boundary: usize, span: Span): Unit throws CheckError {
        for slot in mark..self.held.len() {
            let loan = self.held[slot]
            if !loan.active || loan.holder.is_present() { continue }
            let root = self.nodes[loan.index].root
            if !root.parameter && root.index >= boundary {
                throw CheckError(CheckPhase.Ownership, span, "returned view escapes its local source")
            }
        }
    }

    internal fn serial(slot: usize): usize { self.held[slot].serial }

    internal mut fn release_if_current(slot: usize, serial: usize): Unit {
        if slot < self.held.len() && self.held[slot].serial == serial { self.release(slot) }
    }

    internal mut fn release_temporary(slot: usize): Unit {
        if self.held[slot].holder.is_none() { self.release(slot) }
    }

    internal mut fn release(slot: usize): Unit {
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

    internal mut fn release_to(mark: usize): Unit {
        while self.held.len() > mark {
            self.release(self.held.len() - 1usize)
            let _ = self.held.pop()
        }
    }

    internal fn check_activation(mark: usize, span: Span): Unit throws CheckError {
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

fn restore_loans(mut nodes: List<LoanNode>, mut held: List<HeldLoan>, mut serial: usize, read saved: List<HeldLoan>): Unit {
    for loan in saved.as_slice() {
        nodes[loan.index].leaf.change(loan.mode, true)
        var ancestor = present(loan.index)
        while let present(index) = ancestor {
            nodes[index].tree.change(loan.mode, true)
            ancestor = nodes[index].parent
        }
        serial += 1usize
        held.push(HeldLoan(loan.index, loan.mode, true, serial, loan.holder, loan.field))
    }
}
