// The interprocedural driver: `loans` in bootstrap/analysis/loans.cpp. Function
// summaries reach a fixpoint over the call graph, callees first, and each
// analyzed body is then checked. The seed's reuse of summaries across
// compilations has no counterpart here yet.
import alloc.vec.List
import alloc.string.String
import nylon_types.TypeStore
import super.borrow_ir.{ BorrowConstant, BorrowFunction, BorrowLocal, BorrowOp, BorrowProgram, BorrowStatic,
    ConstantKind }
import super.borrow_flow.Origins
import super.borrow_check.{ ACTIVE_LOAN_LIMIT, LoanError, LoanViolation, OriginFacts, check_loans }
import super.borrow_origins.origins
import super.borrow_effects.FunctionEffects

pub const LOCAL_LIMIT: usize = 65536usize

fn calls(op: BorrowOp): bool {
    match op { BorrowOp.Call | BorrowOp.IndirectCall | BorrowOp.CatchCall => true, _ => false }
}

copy type Frame { function: usize; block: usize; instruction: usize }

// Post-order position of every function in the call graph, callees first.
fn callee_first_rank(read program: BorrowProgram): List<usize> {
    let count = program.functions.len()
    var rank = List<usize>()
    var seen = List<bool>()
    for _ in 0usize..count {
        rank.push(0usize)
        { let copied0 = false; seen.push(copied0) }
    }
    var next = 0usize
    for root in 0usize..count {
        if seen[root] { continue }
        var stack = List<Frame>()
        seen[root] = true
        stack.push(Frame(root, 0usize, 0usize))
        while let present(popped) = stack.pop() {
            var frame = popped
            let blocks = read program.functions[frame.function].blocks
            var callee: usize? = none
            while frame.block < blocks.len() && callee.is_none() {
                if frame.instruction >= blocks[frame.block].instructions.len() {
                    frame.block += 1usize
                    frame.instruction = 0usize
                    continue
                }
                let current = read blocks[frame.block].instructions[frame.instruction]
                frame.instruction += 1usize
                if calls(current.op), let present(target) = current.callee, target < count, !seen[target] {
                    callee = present(target + 0usize)
                }
            }
            if let present(target) = callee {
                seen[target] = true
                { let copied0 = frame; stack.push(copied0) }
                stack.push(Frame(target, 0usize, 0usize))
            } else {
                rank[frame.function] = next
                next += 1usize
            }
        }
    }
    rank
}

type StaticRoots { roots: Origins; pending: List<usize> }

fn include_static(mut function: BorrowFunction, read statics: List<BorrowStatic>, mut found: StaticRoots,
    identity: usize): bool {
    if !{ let copied0 = identity; found.roots.insert(copied0) } { return true }
    if identity >= statics.len() { return false }
    if function.locals.len() >= LOCAL_LIMIT { return false }
    let storage = read statics[identity]
    function.locals.push(BorrowLocal(storage.name.as_slice().to_vec(), storage.ty, storage.mutable_binding, storage.span,
        nylon_types.store.records.ParameterMode.Value, 0usize, 0u32, true, identity + 0usize))
    found.pending.push(identity + 0usize)
    true
}

fn constant_statics(read constant: BorrowConstant, read types: TypeStore, mut found: List<usize>): Unit {
    if !types.contains_views(constant.ty, true) { return }
    if let ConstantKind.Address = constant.kind, types.is_view(constant.ty) { found.push(constant.symbol + 0usize) }
    let nested = match constant.kind { ConstantKind.Aggregate | ConstantKind.Repeat => true, _ => false }
    if nested {
        for f in 0usize..constant.fields.len() { constant_statics(constant.fields[f], types, mut found) }
    }
}

// Gives a function a local for every static its callees' results or its
// initializers can reach.
fn with_static_origins(mut program: BorrowProgram, index: usize, read types: TypeStore,
    read summaries: List<FunctionEffects>): bool {
    var found = StaticRoots(Origins.empty(), List<usize>())
    var reached = List<usize>()
    for l in 0usize..program.functions[index].locals.len() {
        if !program.functions[index].locals[l].static_storage { continue }
        let identity = program.functions[index].locals[l].static_index
        if { let copied0 = identity; found.roots.insert(copied0) } { found.pending.push(identity + 0usize) }
    }
    for b in 0usize..program.functions[index].blocks.len() {
        for i in 0usize..program.functions[index].blocks[b].instructions.len() {
            let instruction = read program.functions[index].blocks[b].instructions[i]
            if !calls(instruction.op) { continue }
            let present(callee) = instruction.callee else { continue }
            let returns = read summaries[callee].static_returns
            for r in 0usize..returns.items.len() {
                for p in 0usize..returns.items[r].places.items.len() {
                    reached.push(returns.items[r].places.items[p].root as usize)
                }
            }
        }
    }
    var position = 0usize
    var next = 0usize
    while next < reached.len() || position < found.pending.len() {
        if next >= reached.len() {
            let storage = read program.statics[found.pending[position]]
            if let present(initializer) = storage.initializer.as_view() {
                constant_statics(initializer, types, mut reached)
            }
            position += 1usize
            continue
        }
        let identity = reached[next]
        next += 1usize
        if !include_static(mut program.functions[index], program.statics, mut found, identity) { return false }
    }
    true
}

fn trace_function(read program: BorrowProgram, index: usize, rank: usize, steps: usize, millis: u128): Unit {
    let name = String.from_utf8_lossy(program.functions[index].name.as_slice())
    let text = name.as_text()
    std.io.eprint(f"nylon: borrow trace function {index} rank {rank} steps {steps} ms {millis} {text}\n")
}

fn limit_error(read program: BorrowProgram, index: usize, mut errors: List<LoanError>): Unit {
    errors.push(LoanError(LoanViolation.Limit, program.functions[index].span, none))
}

pub fn check_program(mut program: BorrowProgram, read types: TypeStore): List<LoanError> {
    let empty_cached = List<FunctionEffects?>()
    var unused_out = List<FunctionEffects>()
    check_program_with_summaries(mut program, types, empty_cached, mut unused_out)
}

pub fn check_program_with_summaries(mut program: BorrowProgram, read types: TypeStore,
    read cached_summaries: List<FunctionEffects?>, mut out_summaries: List<FunctionEffects>): List<LoanError> {
    let count = program.functions.len()
    var errors = List<LoanError>()
    var summaries = List<FunctionEffects>()
    var dependents = List<Origins>()
    var facts = List<OriginFacts?>()
    let rank = callee_first_rank(program)
    var by_rank = List<usize>()
    var queued = List<bool>()
    for f in 0usize..count {
        dependents.push(Origins.empty())
        facts.push(none)
        by_rank.push(f + 0usize)
        { let copied0 = true; queued.push(copied0) }
        if f < cached_summaries.len(), let present(eff) = cached_summaries[f].as_view() {
            summaries.push(eff.duplicate())
        } else {
            summaries.push(FunctionEffects.empty())
        }
    }
    for f in 0usize..count {
        by_rank[rank[f]] = f
        if f < cached_summaries.len() && cached_summaries[f].is_present() {
            queued[rank[f]] = false
        }
    }
    var lowest = 0usize
    var steps = 0usize
    // With NYLON_BORROW_TRACE set, each analyzed body is reported with its cost.
    let trace = std.env.var_os(std.ffi.os_str_from_text("NYLON_BORROW_TRACE")).is_present()
    while lowest < count {
        if !queued[lowest] {
            lowest += 1usize
            continue
        }
        queued[lowest] = false
        let f = by_rank[lowest]
        if !with_static_origins(mut program, f, types, summaries) {
            limit_error(program, f, mut errors)
            return errors
        }
        let started = std.time.now()
        var info = match take capture origins(program.functions[f], types, program, summaries) {
            success(found) => found,
            failure(limit) => {
                errors.push(LoanError(LoanViolation.Limit, limit.span, none))
                return errors
            }
        }
        if trace { trace_function(program, f, lowest, steps, started.elapsed().as_millis()) }
        for r in 0usize..info.reads.len() {
            let callee = info.reads.items[r]
            let _ = { let copied0 = f; dependents[callee].insert(copied0) }
        }
        if !info.effects.same(summaries[f]) {
            steps += 1usize
            if steps > ACTIVE_LOAN_LIMIT {
                limit_error(program, f, mut errors)
                return errors
            }
            summaries[f] = core.mem.replace(mut info.effects, FunctionEffects.empty())
            for d in 0usize..dependents[f].len() {
                let dependent = dependents[f].items[d]
                queued[rank[dependent]] = true
                if rank[dependent] < lowest { lowest = rank[dependent] }
            }
        }
        facts[f] = present(core.mem.replace(mut info.facts, OriginFacts.empty()))
    }
    for f in 0usize..count {
        if let present(info) = facts[f].as_view() { check_loans(program.functions[f], types, info, mut errors) }
    }
    if errors.is_empty() {
        out_summaries = take summaries
    }
    errors
}
