import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import nylon_foundation.Span
import nylon_ir.Terminator
import super.{ LocalEvent, LoweringError, PendingBlock }

copy enum Initialization { RequiresEntry, Initialized, Moved(Span), Declared }

pub parent fn successors(read terminator: Terminator): (usize?, usize?) {
    match terminator {
        Terminator.Jump(edge) => (present(edge.block), none),
        Terminator.Branch(_, yes, no) | Terminator.SwitchOutcome(_, _, yes, no) | Terminator.SwitchOwnedOutcome(_, _, _, _, yes, no) | Terminator.SwitchOptional(_, _, yes, no) | Terminator.SwitchOwnedOptional(_, _, _, yes, no) | Terminator.BranchVariant(_, _, _, yes, no) | Terminator.BranchOwnedVariant(_, _, _, _, yes, no) | Terminator.BranchReadVariant(_, _, _, yes, no) | Terminator.BranchOptionalCell(_, _, yes, no) =>
            (present(yes.block), present(no.block)),
        Terminator.Invoke(_, _, normal, error, _) => (
            if let present(edge) = normal { present(edge.block) } else { none }, present(error.block)),
        Terminator.Return(_) | Terminator.Raise(_) | Terminator.Abort | Terminator.Panic(_) | Terminator.CallNever(_, _, _, _) => (none, none)
    }
}

pub parent fn verify_initialization(read blocks: List<PendingBlock>): Unit throws LoweringError {
    var predecessors = with_capacity<List<usize>>(blocks.len())
    for _ in 0usize..blocks.len() { predecessors.push(List<usize>()) }
    var reachable = with_capacity<bool>(blocks.len())
    reachable.resize(blocks.len(), false)
    reachable[0usize] = true
    var visit = List<usize>()
    visit.push(0usize)
    var transfers = Map<(usize, usize), Initialization>()
    var immutable = Set<usize>()
    var first_writes = List<(usize, usize, Span)>()
    var required_reads = List<(usize, usize, Span)>()
    while let present(block) = visit.pop() {
        let current = read blocks[block]
        let present(terminator) = current.terminator.as_view() else { throw LoweringError.Inconsistent(current.span) }
        let (first, second) = successors(terminator)
        for successor in [second, first] {
            let present(next) = successor else { continue }
            if next >= blocks.len() { throw LoweringError.Inconsistent(current.span) }
            let predecessor = block
            predecessors[next].push(predecessor)
            if !reachable[next] {
                reachable[next] = true
                visit.push(next)
            }
        }
        for event in current.locals.as_slice() {
            let slot = match event {
                LocalEvent.Read(slot, _) => slot,
                LocalEvent.Move(slot, _) => slot,
                LocalEvent.Initialize(slot) => slot,
                LocalEvent.Declare(slot, _) => slot,
                LocalEvent.Assign(slot, _) => slot
            }
            let state = match event {
                LocalEvent.Read(_, span) => {
                    if let present(previous) = transfers.get((block, slot)) {
                        if let Initialization.Declared = *previous { throw LoweringError.DelayedBinding(span, false, none) }
                        if let Initialization.Moved(at) = *previous { throw LoweringError.Uninitialized(span, at) }
                        continue
                    }
                    required_reads.push((block, slot, span))
                    Initialization.RequiresEntry
                },
                LocalEvent.Declare(id, single) => {
                    if single { let _ = immutable.insert(id) }
                    Initialization.Declared
                },
                LocalEvent.Assign(id, span) => {
                    if immutable.contains(id) {
                        if let present(previous) = transfers.get((block, id)) {
                            match *previous {
                                Initialization.Initialized | Initialization.Moved(_) => {
                                    throw LoweringError.DelayedBinding(span, true, none)
                                },
                                Initialization.Declared => {},
                                _ => { first_writes.push((block, id, span)) }
                            }
                        } else {
                            first_writes.push((block, id, span))
                        }
                    }
                    Initialization.Initialized
                },
                LocalEvent.Move(_, at) => Initialization.Moved(at),
                LocalEvent.Initialize(_) => Initialization.Initialized
            }
            let _ = transfers.insert((block, slot), state)
        }
    }
    var checked = Set<(usize, usize)>()
    var paths = List<(usize, Span?)>()
    for (block, slot, span) in required_reads.as_slice() {
        if !checked.insert((block, slot)) { continue }
        paths.push((block, none))
        while let present((current, path)) = paths.pop() {
            // Only name a join where another incoming edge initializes this
            // exact local. Carry the missing edge back to its declaration.
            var split = false
            if predecessors[current].len() > 1usize {
                for incoming in predecessors[current].as_slice() {
                    if let present(state) = transfers.get((incoming, slot)), let Initialization.Initialized = *state {
                        split = true
                        break
                    }
                }
            }
            for previous in predecessors[current].as_slice() {
                let witness = if split { present(blocks[previous].span) } else { path }
                if let present(state) = transfers.get((previous, slot)) {
                    if let Initialization.Declared = *state { throw LoweringError.DelayedBinding(span, false, witness) }
                    if let Initialization.Moved(at) = *state { throw LoweringError.Uninitialized(span, at) }
                    if let Initialization.Initialized = *state { continue }
                }
                if checked.insert((previous, slot)) { paths.push((previous, witness)) }
            }
        }
    }
    // A back edge can reach the same assignment twice. A declaration
    // encountered first on that path instead starts a fresh lifetime.
    for (block, slot, span) in first_writes.as_slice() {
        var seen = Set<usize>()
        visit.push(block)
        while let present(current) = visit.pop() {
            let block_index = current
            if !seen.insert(block_index) { continue }
            for previous in predecessors[current].as_slice() {
                if let present(state) = transfers.get((previous, slot)) {
                    if let Initialization.Initialized | Initialization.Moved(_) = *state { throw LoweringError.DelayedBinding(span, true, none) }
                    if let Initialization.Declared = *state { continue }
                }
                visit.push(previous)
            }
        }
    }
}
