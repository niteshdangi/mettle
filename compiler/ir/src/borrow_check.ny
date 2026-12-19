// Loan conflict checking for one function, ported from `check` in
// bootstrap/analysis/loans.cpp. It runs over the facts `origins` computes.
import alloc.vec.List
import alloc.string.String
import nylon_foundation.Span
import nylon_types.TypeStore
import nylon_types.store.records.{ AggregateKind, ParameterMode, TypeId }
import super.borrow_ir.{ BorrowExit, BorrowFunction, BorrowInstruction, BorrowOp, BorrowValue, Place, projected_type }
import super.borrow_flow.{ Loan, LoanTable, Origins, PlaceSet, Target, reverse_postorder }

pub const ACTIVE_LOAN_LIMIT: usize = 4194304usize

// What the origins analysis records at one instruction.
pub type Point {
    pub uses: Origins
    pub defines: Origins
    pub targets: List<Target>
    pub dead: List<Place>
    pub moved_views: Origins
    pub drops: Origins
    pub overwrites: PlaceSet
    pub replaced_views: Origins
}

extend Point {
    pub static fn empty(): Point {
        Point(Origins.empty(), Origins.empty(), List<Target>(), List<Place>(), Origins.empty(), Origins.empty(),
            PlaceSet.empty(), Origins.empty())
    }
}

pub copy type ExternalSource { pub root: i64; pub parameter: usize }
pub type Escape { pub sources: Origins; pub span: Span }

pub type OriginFacts {
    pub loans: LoanTable
    // Per block, then per instruction.
    pub points: List<List<Point>>
    // The loans each value may carry, over all of its view paths.
    pub values: List<Origins>
    pub returns: List<Origins>
    pub stored_in: List<Origins>
    pub external_sources: List<ExternalSource>
    pub escapes: List<Escape>
}

extend OriginFacts {
    pub static fn empty(): OriginFacts {
        OriginFacts(LoanTable.empty(), List<List<Point>>(), List<Origins>(), List<Origins>(), List<Origins>(),
            List<ExternalSource>(), List<Escape>())
    }
}

pub copy enum LoanViolation {
    EscapingStore, EscapingResult, ReservationNotActivated, InvalidActivation, ExclusiveConflict, ReadConflict, Limit
}
pub copy type LoanError { pub violation: LoanViolation; pub span: Span; pub origin: Span? }

extend LoanError {
    pub fn message(): read [u8] from static {
        match self.violation {
            LoanViolation.EscapingStore => b"cannot store a view of local storage into caller-owned storage",
            LoanViolation.EscapingResult => b"returned view escapes local storage or its declared input sources",
            LoanViolation.ReservationNotActivated => b"receiver reservation was not activated on every incoming path",
            LoanViolation.InvalidActivation => b"invalid receiver reservation activation",
            LoanViolation.ExclusiveConflict => b"access or storage conflicts with a live exclusive loan",
            LoanViolation.ReadConflict => b"access or storage conflicts with a live read loan",
            LoanViolation.Limit => b"active loan limit exceeded"
        }
    }
}

fn copy_definitions(read items: [Definition]): List<Definition> {
    var result = List<Definition>()
    for index in 0usize..items.len() {
        let copied0 = items[index]
        result.push(copied0)
    }
    result
}

copy type Activation { instruction: usize; snapshot: usize }
type Snapshot { active: Origins; pending: Origins }

fn value_loans(read facts: OriginFacts, value: BorrowValue): Origins {
    if let present(id) = value.id, id < facts.values.len() { return facts.values[id].duplicate() }
    Origins.empty()
}

fn intersect(read left: Origins, read right: Origins): Origins {
    var result = Origins.empty()
    for index in 0usize..left.len() {
        if right.contains(left.items[index]) { { let copied0 = left.items[index]; result.items.push(copied0) } }
    }
    result
}

fn without(read left: Origins, read removed: Origins): Origins {
    var result = Origins.empty()
    for index in 0usize..left.len() {
        if !removed.contains(left.items[index]) { { let copied0 = left.items[index]; result.items.push(copied0) } }
    }
    result
}

fn equal(read left: Origins, read right: Origins): bool {
    if left.len() != right.len() { return false }
    for index in 0usize..left.len() {
        if left.items[index] != right.items[index] { return false }
    }
    true
}

fn copy_origins(read values: List<Origins>): List<Origins> {
    var result = List<Origins>()
    for index in 0usize..values.len() { result.push(values[index].duplicate()) }
    result
}

fn empty_origins(count: usize): List<Origins> {
    var result = List<Origins>()
    for _ in 0usize..count { result.push(Origins.empty()) }
    result
}

fn overlapping(read function: BorrowFunction, read types: TypeStore, read first: Place, read second: Place): bool {
    let root = if first.root >= 0i64 { first.root } else { 0i64 - first.root - 1i64 }
    if root < 0i64 || root as usize >= function.locals.len() { return first.overlaps(second) }
    first.overlaps_in(types, function.locals[root as usize].ty, second)
}

fn roots_meet(read left: List<Target>, read right: List<Target>): bool {
    for a in 0usize..left.len() {
        for b in 0usize..right.len() {
            if left[a].place.root == right[b].place.root { return true }
        }
    }
    false
}

fn loans_overlap(read first: Loan, read second: Loan): bool {
    if (first.targets.is_empty() && first.frozen.is_empty()) || (second.targets.is_empty() && second.frozen.is_empty()) {
        return true
    }
    roots_meet(first.targets, second.targets) || roots_meet(first.targets, second.frozen) ||
        roots_meet(first.frozen, second.targets) || roots_meet(first.frozen, second.frozen)
}

fn static_root(read function: BorrowFunction, root: i64): bool {
    root >= 0i64 && (root as usize) < function.locals.len() && function.locals[root as usize].static_storage
}

fn dynamic_payload(read facts: OriginFacts, read sources: Origins): bool {
    let all = facts.loans.ancestors(sources)
    for index in 0usize..all.len() {
        if let present(loan) = facts.loans.find(all.items[index]), loan.interior_payload { return true }
    }
    false
}

// A loan that only keeps its container borrow unavailable does not borrow the
// container's storage, so ending that storage is harmless unless some other
// live loan depends on the borrow itself.
fn shadowed(read facts: OriginFacts, read current: Origins, id: usize): bool {
    for position in 0usize..current.len() {
        let other = current.items[position]
        if other == id { continue }
        let present(loan) = facts.loans.find(other) else { continue }
        let start = without(loan.parents, loan.borrowed)
        let reached = facts.loans.strong_ancestors(start)
        if reached.contains(id) { return false }
    }
    for position in 0usize..current.len() {
        if let present(loan) = facts.loans.find(current.items[position]), loan.borrowed.contains(id) { return true }
    }
    false
}

fn reads_and_writes(read types: TypeStore, read instruction: BorrowInstruction): (bool, bool) {
    let op = instruction.op
    let view_mode: ParameterMode? = if types.is_view(instruction.result.ty) {
        present(types.view(instruction.result.ty).mode)
    } else { none }
    var reads = false
    var writes = false
    match op {
        BorrowOp.Load | BorrowOp.VariantTest | BorrowOp.BorrowRead | BorrowOp.ViewRead | BorrowOp.ReserveMut | BorrowOp.ArrayBorrowRead | BorrowOp.SliceBorrowRead => { reads = true },
        BorrowOp.Move | BorrowOp.DropPlace | BorrowOp.Store | BorrowOp.StorageWrite | BorrowOp.BorrowMut | BorrowOp.ViewMut | BorrowOp.Activate | BorrowOp.ArrayBorrowMut | BorrowOp.SliceBorrowMut | BorrowOp.ArrayTake => { writes = true },
        BorrowOp.EraseView | BorrowOp.UnsizeView | BorrowOp.ErasedUpcast => {
            if let present(mode) = view_mode {
                if let ParameterMode.Read = mode { reads = true }
                if let ParameterMode.Mut = mode { writes = true }
            }
        },
        _ => {}
    }
    (reads, writes)
}

fn is_cell(read types: TypeStore, ty: TypeId): bool {
    if !types.is_product(ty) { return false }
    match types.product(ty).kind {
        AggregateKind.Cell | AggregateKind.RefCell => true,
        _ => false
    }
}

fn last_uses(mut live: Origins, read available: Origins, read point: Point): Origins {
    var result = intersect(live, available)
    for id in point.defines.items.as_slice() { let _ = result.remove(id) }
    let _ = result.join(point.uses)
    result
}

// One definition count entry per loan defined in a block.
copy type Definition { id: usize; remaining: usize }

fn remaining_of(read counts: List<Definition>, id: usize): usize {
    for index in 0usize..counts.len() {
        if counts[index].id == id { return counts[index].remaining }
    }
    0usize
}

fn rewind(mut available: Origins, mut counts: List<Definition>, read entry: Origins, read point: Point): Unit {
    for position in 0usize..point.defines.len() {
        let id = point.defines.items[position]
        for index in 0usize..counts.len() {
            if counts[index].id != id { continue }
            counts[index].remaining -= 1usize
            if counts[index].remaining == 0usize && !entry.contains(id) {
                let _ = available.remove(id)
            }
        }
    }
}

fn print_op(op: BorrowOp): Unit {
    match op {
        BorrowOp.Constant => std.io.eprint(f"Constant"),
        BorrowOp.Declare => std.io.eprint(f"Declare"),
        BorrowOp.Load => std.io.eprint(f"Load"),
        BorrowOp.Store => std.io.eprint(f"Store"),
        BorrowOp.Unary => std.io.eprint(f"Unary"),
        BorrowOp.Binary => std.io.eprint(f"Binary"),
        BorrowOp.Call => std.io.eprint(f"Call"),
        BorrowOp.Phi => std.io.eprint(f"Phi"),
        BorrowOp.Construct => std.io.eprint(f"Construct"),
        BorrowOp.Project => std.io.eprint(f"Project"),
        BorrowOp.Move => std.io.eprint(f"Move"),
        BorrowOp.BorrowRead => std.io.eprint(f"BorrowRead"),
        BorrowOp.BorrowMut => std.io.eprint(f"BorrowMut"),
        BorrowOp.ReserveMut => std.io.eprint(f"ReserveMut"),
        BorrowOp.Activate => std.io.eprint(f"Activate"),
        BorrowOp.ViewRead => std.io.eprint(f"ViewRead"),
        BorrowOp.ViewMut => std.io.eprint(f"ViewMut"),
        BorrowOp.ScopeExit => std.io.eprint(f"ScopeExit"),
        BorrowOp.CatchCall => std.io.eprint(f"CatchCall"),
        BorrowOp.VariantConstruct => std.io.eprint(f"VariantConstruct"),
        BorrowOp.VariantTest => std.io.eprint(f"VariantTest"),
        BorrowOp.Panic => std.io.eprint(f"Panic"),
        BorrowOp.FunctionAddress => std.io.eprint(f"FunctionAddress"),
        BorrowOp.IndirectCall => std.io.eprint(f"IndirectCall"),
        BorrowOp.ArrayBorrowRead => std.io.eprint(f"ArrayBorrowRead"),
        BorrowOp.ArrayBorrowMut => std.io.eprint(f"ArrayBorrowMut"),
        BorrowOp.ArrayRepeat => std.io.eprint(f"ArrayRepeat"),
        BorrowOp.ArrayTake => std.io.eprint(f"ArrayTake"),
        BorrowOp.CallableCoerce => std.io.eprint(f"CallableCoerce"),
        BorrowOp.EraseView => std.io.eprint(f"EraseView"),
        BorrowOp.OwnerUnsize => std.io.eprint(f"OwnerUnsize"),
        BorrowOp.ErasedUpcast => std.io.eprint(f"ErasedUpcast"),
        BorrowOp.WitnessMethod => std.io.eprint(f"WitnessMethod"),
        BorrowOp.OpaqueRepack => std.io.eprint(f"OpaqueRepack"),
        BorrowOp.UnsizeView => std.io.eprint(f"UnsizeView"),
        BorrowOp.SliceLength => std.io.eprint(f"SliceLength"),
        BorrowOp.SliceBorrowRead => std.io.eprint(f"SliceBorrowRead"),
        BorrowOp.SliceBorrowMut => std.io.eprint(f"SliceBorrowMut"),
        BorrowOp.Cast => std.io.eprint(f"Cast"),
        BorrowOp.Machine => std.io.eprint(f"Machine"),
        BorrowOp.StorageWrite => std.io.eprint(f"StorageWrite"),
        BorrowOp.DropPlace => std.io.eprint(f"DropPlace"),
        BorrowOp.Assembly => std.io.eprint(f"Assembly"),
        BorrowOp.FeatureTest => std.io.eprint(f"FeatureTest"),
        BorrowOp.TextLiteral => std.io.eprint(f"TextLiteral"),
        BorrowOp.RawAddress => std.io.eprint(f"RawAddress")
    }
}

fn type_text(read types: TypeStore, ty: TypeId): String {
    if types.contains(ty) { String.from_utf8_lossy(types.name(ty).as_slice()) } else { String.from_utf8_lossy(b"?".as_slice()) }
}

fn print_place(read function: BorrowFunction, read place: Place): Unit {
    let head = if place.root >= 0i64 && (place.root as usize) < function.locals.len() {
        String.from_utf8_lossy(function.locals[place.root as usize].name.as_slice())
    } else { String.from_utf8_lossy(b"ext".as_slice()) }
    let h = head.as_text()
    let r = place.root
    std.io.eprint(f"{h}#{r}")
    for index in 0usize..place.fields.len() {
        let step = place.fields[index]
        if step.is_dereference() { std.io.eprint(f".*") }
        else if step.is_opaque() { std.io.eprint(f".[]") }
        else { let i = step.index; std.io.eprint(f".{i}") }
    }
}

// NYLON_BORROW_DUMP=<function name> prints that function's borrow IR before checking it.
fn dump_function(read function: BorrowFunction, read types: TypeStore): Unit {
    let present(wanted) = std.env.var_os(std.ffi.os_str_from_text("NYLON_BORROW_DUMP")) else { return }
    // A comma-separated list of names dumps each of them.
    let names = wanted.as_bytes()
    let name_bytes = function.name.as_slice()
    var matched = false
    var start = 0usize
    for at in 0usize..names.len() + 1usize {
        if at == names.len() || names[at] == b',' {
            if at - start == name_bytes.len() {
                var same = true
                for k in 0usize..name_bytes.len() { if names[start + k] != name_bytes[k] { same = false; break } }
                if same { matched = true }
            }
            start = at + 1usize
        }
    }
    if !matched { return }
    let name = String.from_utf8_lossy(function.name.as_slice())
    let n = name.as_text()
    std.io.eprint(f"nylon: dump: function {n}\n")
    for index in 0usize..function.locals.len() {
        let local_name = String.from_utf8_lossy(function.locals[index].name.as_slice())
        let l = local_name.as_text()
        let t = type_text(types, function.locals[index].ty)
        let tt = t.as_text()
        std.io.eprint(f"nylon: dump:   local {index} {l}: {tt}\n")
    }
    for block in 0usize..function.blocks.len() {
        std.io.eprint(f"nylon: dump: block {block}\n")
        for at in 0usize..function.blocks[block].instructions.len() {
            let instruction = read function.blocks[block].instructions[at]
            let id = if let present(v) = instruction.result.id { v as i64 } else { -1i64 }
            let rt = type_text(types, instruction.result.ty)
            let rtt = rt.as_text()
            let callee = if let present(c) = instruction.callee { c as i64 } else { -1i64 }
            let num = instruction.number
            let span = instruction.span.begin
            std.io.eprint(f"nylon: dump:   v{id} = ")
            print_op(instruction.op)
            std.io.eprint(f" [")
            if let present(place) = instruction.place.as_view() { print_place(function, place) }
            std.io.eprint(f"]")
            for k in 0usize..instruction.operands.len() {
                let v = if let present(x) = instruction.operands[k].id { x as i64 } else { -1i64 }
                std.io.eprint(f" v{v}")
            }
            std.io.eprint(f" : {rtt} callee {callee} n {num} @{span}\n")
        }
        let kind = function.blocks[block].exit.kind
        let first = function.blocks[block].exit.first
        let second = function.blocks[block].exit.second
        let exit_value = if let present(v) = function.blocks[block].exit.value, let present(x) = v.id { x as i64 } else { -1i64 }
        let jumps = kind.continues()
        std.io.eprint(f"nylon: dump:   exit jumps {jumps} -> {first} / {second} value v{exit_value}\n")
    }
}

pub fn check_loans(read function: BorrowFunction, read types: TypeStore, read facts: OriginFacts,
    mut errors: List<LoanError>): Unit {
    let count = function.blocks.len()
    if count == 0usize { return }
    dump_function(function, types)

    // One report per escaping store, however many local loans back it.
    var reported = List<Span>()
    for index in 0usize..facts.escapes.len() {
        let sources = facts.loans.ancestors(facts.escapes[index].sources)
        var escapes = false
        for position in 0usize..sources.len() {
            let present(loan) = facts.loans.find(sources.items[position]) else { continue }
            for target in 0usize..loan.targets.len() {
                let root = loan.targets[target].place.root
                if root >= 0i64 && !static_root(function, root) { escapes = true }
            }
        }
        if !escapes { continue }
        let span = facts.escapes[index].span
        var seen = false
        for position in 0usize..reported.len() {
            if reported[position].begin == span.begin && reported[position].end == span.end &&
                reported[position].source == span.source { seen = true }
        }
        if !seen {
            { let copied0 = span; reported.push(copied0) }
            errors.push(LoanError(LoanViolation.EscapingStore, span, none))
        }
    }

    var successors = List<List<usize>>()
    var predecessors = List<List<usize>>()
    for _ in 0usize..count {
        successors.push(List<usize>())
        predecessors.push(List<usize>())
    }
    var reachable = List<bool>()
    reachable.resize(count, false)
    var work = List<usize>()
    work.push(0usize)
    while let present(block) = work.pop() {
        if reachable[block] { continue }
        reachable[block] = true
        let next = function.blocks[block].exit.successors()
        for index in 0usize..next.len() {
            { let copied0 = next[index]; successors[block].push(copied0) }
            { let copied0 = block; predecessors[next[index]].push(copied0) }
            { let copied0 = next[index]; work.push(copied0) }
        }
    }

    var external_flags = List<bool>()
    external_flags.extend_from_slice(facts.loans.used.as_slice())
    for block in 0usize..facts.points.len() {
        for index in 0usize..facts.points[block].len() {
            for id in facts.points[block][index].defines.items.as_slice() {
                if id < external_flags.len() { external_flags[id] = false }
            }
        }
    }
    var external = Origins.empty()
    for id in 0usize..external_flags.len() {
        if external_flags[id] { external.items.push(id + 0usize) }
    }

    let order = reverse_postorder(function)
    // Values that carry loans and are still needed at each block entry.
    var live_values = empty_origins(count)
    var changed = true
    while changed {
        changed = false
        var position = order.len()
        while position > 0usize {
            position -= 1usize
            let block = order[position]
            if !reachable[block] { continue }
            var live = Origins.empty()
            for index in 0usize..successors[block].len() {
                let next = successors[block][index]
                let _ = live.join(live_values[next])
                for at in 0usize..function.blocks[next].instructions.len() {
                    let instruction = read function.blocks[next].instructions[at]
                    if let BorrowOp.Phi = instruction.op {} else { continue }
                    for operand in 0usize..instruction.operands.len() {
                        if instruction.predecessors[operand] == block {
                            use_value(facts, mut live, instruction.operands[operand])
                        }
                    }
                }
            }
            if let present(value) = function.blocks[block].exit.value { use_value(facts, mut live, value) }
            var at = function.blocks[block].instructions.len()
            while at > 0usize {
                at -= 1usize
                let instruction = read function.blocks[block].instructions[at]
                if let present(id) = instruction.result.id {
                    let _ = live.remove(id)
                }
                if let BorrowOp.Phi = instruction.op {} else {
                    for operand in 0usize..instruction.operands.len() {
                        use_value(facts, mut live, instruction.operands[operand])
                    }
                }
                if let BorrowOp.IndirectCall = instruction.op, let present(callee) = instruction.target {
                    use_value(facts, mut live, callee)
                }
            }
            if !equal(live_values[block], live) {
                live_values[block] = take live
                changed = true
            }
        }
    }

    var held_in = empty_origins(count)
    for block in 0usize..count {
        var held = external.duplicate()
        let _ = held.join(facts.stored_in[block])
        for index in 0usize..live_values[block].len() {
            let value = live_values[block].items[index]
            let _ = held.join(facts.values[value])
        }
        for at in 0usize..function.blocks[block].instructions.len() {
            let instruction = read function.blocks[block].instructions[at]
            if let BorrowOp.Phi = instruction.op {} else { continue }
            for operand in 0usize..instruction.operands.len() {
                let carried = value_loans(facts, instruction.operands[operand])
                let _ = held.join(carried)
            }
        }
        held_in[block] = facts.loans.ancestors(held)
    }

    var available_in = empty_origins(count)
    var available_out = empty_origins(count)
    var active_in = empty_origins(count)
    var active_out = empty_origins(count)
    var pending_in = empty_origins(count)
    var pending_out = empty_origins(count)
    changed = true
    while changed {
        changed = false
        for position in 0usize..order.len() {
            let block = order[position]
            if !reachable[block] { continue }
            var available = if block == 0usize { external.duplicate() } else { Origins.empty() }
            var active = Origins.empty()
            var pending = Origins.empty()
            for index in 0usize..predecessors[block].len() {
                let prior = predecessors[block][index]
                let _ = available.join(available_out[prior])
                let _ = active.join(active_out[prior])
                let _ = pending.join(pending_out[prior])
            }
            available_in[block] = available.duplicate()
            active_in[block] = active.duplicate()
            pending_in[block] = pending.duplicate()
            for at in 0usize..function.blocks[block].instructions.len() {
                let _ = available.join(facts.points[block][at].defines)
                let instruction = read function.blocks[block].instructions[at]
                reserve_or_activate(facts, instruction, facts.points[block][at], mut active, mut pending)
            }
            if !equal(available_out[block], available) || !equal(active_out[block], active) ||
                !equal(pending_out[block], pending) { changed = true }
            available_out[block] = take available
            active_out[block] = take active
            pending_out[block] = take pending
        }
    }
    for block in 0usize..count {
        available_in[block] = intersect(available_in[block], held_in[block])
        var out = available_in[block].duplicate()
        for at in 0usize..facts.points[block].len() { let _ = out.join(facts.points[block][at].defines) }
        available_out[block] = take out
    }

    var activations = List<List<Activation>>()
    var snapshots = List<Snapshot>()
    for block in 0usize..count {
        var list = List<Activation>()
        var active = active_in[block].duplicate()
        var pending = pending_in[block].duplicate()
        let length = function.blocks[block].instructions.len()
        for at in 0usize..length {
            let instruction = read function.blocks[block].instructions[at]
            match instruction.op {
                BorrowOp.ReserveMut | BorrowOp.Activate => {},
                _ => { continue }
            }
            reserve_or_activate(facts, instruction, facts.points[block][at], mut active, mut pending)
            if at + 1usize < length {
                list.push(Activation(at + 1usize, snapshots.len()))
                snapshots.push(Snapshot(active.duplicate(), pending.duplicate()))
            }
        }
        activations.push(take list)
    }

    var definitions = List<List<Definition>>()
    for block in 0usize..count {
        var counts = List<Definition>()
        for at in 0usize..facts.points[block].len() {
            let defines = read facts.points[block][at].defines
            for position in 0usize..defines.len() {
                let id = defines.items[position]
                var found = false
                for index in 0usize..counts.len() {
                    if counts[index].id == id {
                        counts[index].remaining += 1usize
                        found = true
                    }
                }
                if !found { counts.push(Definition(id, 1usize)) }
            }
        }
        definitions.push(take counts)
    }

    // Liveness of loans, backward. `direct` excludes parents.
    var inputs = empty_origins(count)
    var outputs = empty_origins(count)
    var direct_inputs = empty_origins(count)
    var direct_outputs = empty_origins(count)
    changed = true
    while changed {
        changed = false
        var position = order.len()
        while position > 0usize {
            position -= 1usize
            let block = order[position]
            if !reachable[block] { continue }
            var live = facts.returns[block].duplicate()
            var direct = facts.returns[block].duplicate()
            for index in 0usize..successors[block].len() {
                let next = successors[block][index]
                let _ = live.join(inputs[next])
                let _ = direct.join(direct_inputs[next])
            }
            outputs[block] = facts.loans.ancestors(live)
            direct_outputs[block] = direct.duplicate()
            var available = available_out[block].duplicate()
            var remaining = copy_definitions(definitions[block].as_slice())
            var at = function.blocks[block].instructions.len()
            while at > 0usize {
                at -= 1usize
                let point = read facts.points[block][at]
                let used = last_uses(take live, available, point)
                live = facts.loans.ancestors(used)
                direct = last_uses(take direct, available, point)
                rewind(mut available, mut remaining, available_in[block], point)
                if live.len() > ACTIVE_LOAN_LIMIT {
                    errors.push(LoanError(LoanViolation.Limit, function.blocks[block].instructions[at].span, none))
                    return
                }
            }
            if !equal(inputs[block], live) {
                inputs[block] = take live
                changed = true
            }
            if !equal(direct_inputs[block], direct) {
                direct_inputs[block] = take direct
                changed = true
            }
        }
    }

    for block in 0usize..count {
        if !reachable[block] { continue }
        check_returned(function, types, facts, block, mut errors)
        var live = outputs[block].duplicate()
        var direct = direct_outputs[block].duplicate()
        var available = available_out[block].duplicate()
        var remaining = copy_definitions(definitions[block].as_slice())
        var state = activations[block].len()
        var at = function.blocks[block].instructions.len()
        while at > 0usize {
            at -= 1usize
            while state > 0usize && activations[block][state - 1usize].instruction > at { state -= 1usize }
            let active = if state > 0usize { snapshots[activations[block][state - 1usize].snapshot].active.duplicate() } else { active_in[block].duplicate() }
            let pending = if state > 0usize { snapshots[activations[block][state - 1usize].snapshot].pending.duplicate() } else { pending_in[block].duplicate() }
            let instruction = read function.blocks[block].instructions[at]
            let point = read facts.points[block][at]
            check_instruction(function, types, facts, instruction, point, live, direct, available,
                available_in[block], remaining, active, pending, mut errors)
            let used = last_uses(take live, available, point)
            live = facts.loans.ancestors(used)
            direct = last_uses(take direct, available, point)
            rewind(mut available, mut remaining, available_in[block], point)
        }
    }
}

fn use_value(read facts: OriginFacts, mut live: Origins, value: BorrowValue): Unit {
    if let present(id) = value.id, id < facts.values.len(), !facts.values[id].is_empty() { let _ = { let copied0 = id; live.insert(copied0) } }
}

fn reserve_or_activate(read facts: OriginFacts, read instruction: BorrowInstruction, read point: Point,
    mut active: Origins, mut pending: Origins): Unit {
    if let BorrowOp.ReserveMut = instruction.op {
        active = without(active, point.defines)
        let _ = pending.join(point.defines)
    }
    if let BorrowOp.Activate = instruction.op {
        for operand in 0usize..instruction.operands.len() {
            let sources = value_loans(facts, instruction.operands[operand])
            let _ = active.join(sources)
            pending = without(pending, sources)
        }
    }
}

// With NYLON_LOWERING_NOTES set, names the function and the storage a returned view reaches.
// With NYLON_LOWERING_NOTES set, names the function, the accessed place and the live loan's referents of a conflict.
fn note_conflict(read function: BorrowFunction, read instruction: BorrowInstruction, read targets: List<Target>, accessed_here: bool,
    reason: u8, writes: bool): Unit {
    if std.env.var_os(std.ffi.os_str_from_text("NYLON_LOWERING_NOTES")).is_none() { return }
    let name = String.from_utf8_lossy(function.name.as_slice())
    let a = name.as_text()
    let w = accessed_here
    let accessed = if let present(place) = instruction.place.as_view(), place.root >= 0i64, (place.root as usize) < function.locals.len() {
        String.from_utf8_lossy(function.locals[place.root as usize].name.as_slice())
    } else { String.from_utf8_lossy(b"<none>".as_slice()) }
    let b = accessed.as_text()
    std.io.eprint(f"nylon: note: conflict ({w}) in {a} at {instruction.span.begin} on {b} (check {reason}, writes {writes})\n")
    for index in 0usize..targets.len() {
        let root = targets[index].place.root
        let held = if root >= 0i64 && (root as usize) < function.locals.len() {
            String.from_utf8_lossy(function.locals[root as usize].name.as_slice())
        } else { String.from_utf8_lossy(b"<external>".as_slice()) }
        let c = held.as_text()
        let depth = targets[index].place.fields.len()
        std.io.eprint(f"nylon: note:   live loan of {c} (root {root}, {depth} projections)\n")
    }
}

fn note_escape(read function: BorrowFunction, read types: TypeStore, root: i64): Unit {
    if std.env.var_os(std.ffi.os_str_from_text("NYLON_LOWERING_NOTES")).is_none() { return }
    let name = String.from_utf8_lossy(function.name.as_slice())
    let slot_name = if root >= 0i64 && (root as usize) < function.locals.len() {
        String.from_utf8_lossy(function.locals[root as usize].name.as_slice())
    } else { String.from_utf8_lossy(b"<external>".as_slice()) }
    let result = if types.contains(function.result) { String.from_utf8_lossy(types.name(function.result).as_slice()) }
        else { String.from_utf8_lossy(b"<unknown>".as_slice()) }
    let a = name.as_text()
    let b = slot_name.as_text()
    let c = result.as_text()
    std.io.eprint(f"nylon: note: {a} returns {c} holding a view of {b} (root {root})\n")
    let entries = super.borrow_views.view_paths(function.result, types)
    for index in 0usize..entries.len() {
        let spelled = if types.contains(entries[index].ty) { String.from_utf8_lossy(types.name(entries[index].ty).as_slice()) }
            else { String.from_utf8_lossy(b"<unknown>".as_slice()) }
        let d = spelled.as_text()
        let fixed = super.borrow_views.static_view(types, entries[index].ty)
        let lifetime = if types.is_view(entries[index].ty) { types.view(entries[index].ty).lifetime.index as i64 } else { -1i64 }
        std.io.eprint(f"nylon: note:   view path {index}: {d} static {fixed} region {lifetime}\n")
    }
}

fn check_returned(read function: BorrowFunction, read types: TypeStore, read facts: OriginFacts, block: usize,
    mut errors: List<LoanError>): Unit {
    let returned = facts.loans.strong_ancestors(facts.returns[block])
    for position in 0usize..returned.len() {
        let present(loan) = facts.loans.find(returned.items[position]) else { continue }
        for index in 0usize..loan.targets.len() {
            let root = loan.targets[index].place.root
            if static_root(function, root) { continue }
            var declared = false
            for source in 0usize..facts.external_sources.len() {
                if facts.external_sources[source].root != root { continue }
                let parameter = facts.external_sources[source].parameter
                for result in 0usize..function.result_sources.len() {
                    if function.result_sources[result] == parameter { declared = true }
                }
            }
            if !declared {
                note_escape(function, types, root)
                errors.push(LoanError(LoanViolation.EscapingResult, function.blocks[block].exit.span, none))
                return
            }
        }
    }
}

fn check_instruction(read function: BorrowFunction, read types: TypeStore, read facts: OriginFacts,
    read instruction: BorrowInstruction, read point: Point, read live: Origins, read direct: Origins,
    read available: Origins, read entry: Origins, read remaining: List<Definition>, read active: Origins,
    read pending: Origins, mut errors: List<LoanError>): Unit {
    match instruction.op {
        BorrowOp.Call | BorrowOp.IndirectCall | BorrowOp.CatchCall => {
            for operand in 0usize..instruction.operands.len() {
                let sources = value_loans(facts, instruction.operands[operand])
                for position in 0usize..sources.len() {
                    let id = sources.items[position]
                    if let present(loan) = facts.loans.find(id), loan.reserved,
                        pending.contains(id) || !active.contains(id) {
                        errors.push(LoanError(LoanViolation.ReservationNotActivated, instruction.span, none))
                    }
                }
            }
        },
        _ => {}
    }
    var current = intersect(live, available)
    var introduced_here = Origins.empty()
    for position in 0usize..point.defines.len() {
        let id = point.defines.items[position]
        if direct.contains(id) && !entry.contains(id) && remaining_of(remaining, id) == 1usize {
            let _ = { let copied0 = id; introduced_here.insert(copied0) }
        }
    }
    if !introduced_here.is_empty() {
        let prior = without(direct, introduced_here)
        let created = facts.loans.ancestors(introduced_here)
        let retained = facts.loans.ancestors(prior)
        let fresh = without(created, retained)
        current = without(current, fresh)
    }
    let activation = if let BorrowOp.Activate = instruction.op { true } else { false }
    let reservation = if let BorrowOp.ReserveMut = instruction.op { true } else { false }
    let (reads, writes) = reads_and_writes(types, instruction)

    var targets = List<Target>()
    for index in 0usize..point.targets.len() { targets.push(point.targets[index].duplicate()) }
    var activating = Origins.empty()
    if activation {
        for operand in 0usize..instruction.operands.len() {
            let sources = value_loans(facts, instruction.operands[operand])
            let _ = activating.join(sources)
        }
        for position in 0usize..activating.len() {
            let id = activating.items[position]
            let present(loan) = facts.loans.find(id) else { continue }
            if !loan.reserved || active.contains(id) {
                errors.push(LoanError(LoanViolation.InvalidActivation, instruction.span, none))
                continue
            }
            for index in 0usize..loan.targets.len() { targets.push(loan.targets[index].duplicate()) }
            for index in 0usize..loan.frozen.len() {
                var target = loan.frozen[index].duplicate()
                let _ = { let copied0 = id; target.authority.insert(copied0) }
                targets.push(take target)
            }
        }
    }

    var interior_read = false
    if reads && !writes, let present(place) = instruction.place.as_view(), place.root >= 0i64 {
        if let present(ty) = projected_type(types, function.locals[place.root as usize].ty, place.fields.as_slice()) {
            interior_read = is_cell(types, ty)
        }
    }
    var authorities = List<Origins>()
    if !current.is_empty() && (reads || writes) {
        for index in 0usize..targets.len() { authorities.push(facts.loans.ancestors(targets[index].authority)) }
    }

    var conflict = false
    var exclusive_conflict = false
    var origin: Span? = none
    var reason = 0u8
    for position in 0usize..current.len() {
        let id = current.items[position]
        let prior_conflict = conflict
        let present(loan) = facts.loans.find(id) else { continue }
        let introduced = point.defines.contains(id) || activating.contains(id)
        let exclusive = loan.exclusive && (!loan.reserved || active.contains(id))
        if (reads || writes) && !introduced {
            for access in 0usize..targets.len() {
                let authority = read authorities[access]
                if authority.contains(id) || facts.loans.disjoint(authority, id) { continue }
                let relevant = writes || exclusive || (reservation && loan.exclusive)
                if !relevant { continue }
                let through_payload = dynamic_payload(facts, targets[access].authority)
                let through_id = interior_read && dynamic_payload(facts, Origins.single(id))
                if conflicts_with(function, types, targets[access].place, loan.targets, loan.interior_root,
                    through_payload, through_id) || conflicts_with(function, types, targets[access].place,
                    loan.frozen, loan.interior_root, through_payload, through_id) { conflict = true; reason = 1u8 }
            }
        }
        for dead in 0usize..point.dead.len() {
            for referent in 0usize..loan.targets.len() {
                if overlapping(function, types, point.dead[dead], loan.targets[referent].place) &&
                    !shadowed(facts, current, id) { conflict = true; reason = 2u8 }
            }
        }
        for index in 0usize..point.drops.len() {
            let dropped = point.drops.items[index]
            let authority = facts.loans.ancestors(Origins.single(dropped))
            if authority.contains(id) || facts.loans.disjoint(authority, id) { continue }
            let present(destructor) = facts.loans.find(dropped) else { continue }
            for access in 0usize..destructor.targets.len() {
                for referent in 0usize..loan.targets.len() {
                    if overlapping(function, types, destructor.targets[access].place, loan.targets[referent].place) &&
                        (destructor.exclusive || exclusive) &&
                        !(destructor.interior_root && dynamic_payload(facts, Origins.single(id)) &&
                            destructor.targets[access].place.contains(loan.targets[referent].place)) { conflict = true; reason = 3u8 }
                }
            }
        }
        // Intermediate ancestors can outlive a view solely through its contents.
        for index in 0usize..point.moved_views.len() {
            let moved = point.moved_views.items[index]
            if direct.contains(id) && id != moved {
                let parents = facts.loans.ancestors(Origins.single(id))
                if parents.contains(moved), let present(source) = facts.loans.find(moved),
                    loans_overlap(loan, source) { conflict = true; reason = 4u8 }
            }
        }
        if conflict && !prior_conflict {
            exclusive_conflict = loan.exclusive
            origin = loan_origin(function, facts, id)
            note_conflict(function, instruction, loan.targets, (reads || writes) && !introduced, reason, writes)
        }
    }
    // A loan a destructor effect creates here outlives the storage that dies at
    // this same point.
    for position in 0usize..introduced_here.len() {
        let present(loan) = facts.loans.find(introduced_here.items[position]) else { continue }
        for dead in 0usize..point.dead.len() {
            for referent in 0usize..loan.targets.len() {
                if overlapping(function, types, point.dead[dead], loan.targets[referent].place) { conflict = true }
            }
        }
    }
    if conflict {
        errors.push(LoanError(
            if exclusive_conflict { LoanViolation.ExclusiveConflict } else { LoanViolation.ReadConflict },
            instruction.span, origin))
    }
}

// Find the defining instruction only on a rejected access. Parameter loans
// and synthetic origins need not have a source instruction.
fn loan_origin(read function: BorrowFunction, read facts: OriginFacts, id: usize): Span? {
    for block in 0usize..facts.points.len() {
        for index in 0usize..facts.points[block].len() {
            if facts.points[block][index].defines.contains(id) && index < function.blocks[block].instructions.len() {
                return present(function.blocks[block].instructions[index].span)
            }
        }
    }
    none
}

// A shared cell handle freezes its lifetime, not its payload. Only a checked
// guard can authorize the interior write.
fn conflicts_with(read function: BorrowFunction, read types: TypeStore, read access: Place,
    read referents: List<Target>, interior_root: bool, through_payload: bool, through_loan: bool): bool {
    for index in 0usize..referents.len() {
        let referent = read referents[index].place
        if !overlapping(function, types, access, referent) { continue }
        var interior = interior_root && through_payload && referent.contains(access)
        interior = interior || (through_loan && access.contains(referent))
        if !interior { return true }
    }
    false
}
