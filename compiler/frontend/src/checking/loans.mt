import alloc.hash_map.Map
import alloc.vec.List
import mettle_foundation.Span
import super.super.{ CheckError, CheckPhase }

internal copy type PlaceRoot { internal parameter: bool; internal index: usize }
internal type PlacePath { internal root: PlaceRoot; internal fields: List<usize> }

internal copy enum LoanMode { Shared, Reserved, Exclusive }
copy type LoanCounts { readers: usize; reserved: usize; exclusive: usize }
copy type LoanNode { parent: usize?; tree: LoanCounts; leaf: LoanCounts }
copy type HeldLoan { index: usize; mode: LoanMode; active: bool }
internal type LoanIndex {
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
    internal static fn new(): LoanIndex {
        LoanIndex(Map<(bool, usize), usize>(), Map<(usize, usize), usize>(), List<LoanNode>(), List<HeldLoan>())
    }

    internal fn mark(): usize { self.held.len() }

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
