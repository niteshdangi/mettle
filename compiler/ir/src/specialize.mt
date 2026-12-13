// Port of bootstrap/instances/specialize.h, bootstrap/instances/specialize.cpp,
// and bootstrap/instances/callables.cpp onto TypeStore TypeIds and BorrowProgram:
// demand-driven generic function monomorphization, uninhabited/empty value neutralization,
// callable contract synthesis & adapter generation, destructor specialization, and
// incremental specialization query caching/invalidation.
import alloc.hash_map.{ Map, Set };
import alloc.vec.List;
import mettle_foundation.Span;
import mettle_types.TypeStore;
import mettle_types.store.identity.{ contains_function_pointer, type_identity };
import mettle_types.store.layout.{ coroutine_dependent, object_layout };
import mettle_types.store.records.{ AggregateKind, CallableParameter, CallableType, NumericLiteral, ParameterMode, TypeBinding, TypeId, same_types };
import super.borrow_ir.{ BorrowBlock, BorrowConstant, BorrowExit, BorrowFunction, BorrowInstruction, BorrowLocal, BorrowOp,
    BorrowProgram, BorrowStatic, BorrowTerminator, BorrowValue, ConstantKind, Destructor, Place, Projection, ValueAccess,
    WithinFlow, copy_projections, copy_sizes, projected_type };

pub const MAX_SPECIALIZATION_DEPTH: usize = 64usize

pub type SpecializeError {
    pub span: Span
    pub message: List<u8>
}

extend SpecializeError {
    pub static fn new(span: Span, read text: [u8]): SpecializeError {
        SpecializeError(span, text.to_vec())
    }
}

fn append_bytes(mut target: List<u8>, read bytes: [u8]): Unit {
    for index in 0usize..bytes.len() {
        let byte = bytes[index]
        target.push(byte)
    }
}

fn append_u64_hex(mut target: List<u8>, value: u64): Unit {
    let hex = b"0123456789abcdef"
    var shift = 60u32
    loop {
        let nibble = ((value >> shift) & 15u64) as usize
        let ch = hex[nibble]
        target.push(ch)
        if shift == 0u32 { break }
        shift -= 4u32
    }
}

fn append_usize_dec(mut target: List<u8>, value: usize): Unit {
    if value == 0usize {
        target.push(b'0')
        return
    }
    var digits = List<u8>()
    var n = value
    while n > 0usize {
        digits.push(b'0' + (n % 10usize) as u8)
        n /= 10usize
    }
    var pos = digits.len()
    while pos > 0usize {
        pos -= 1usize
        let ch = digits[pos]
        target.push(ch)
    }
}

fn fnv1a_64(read data: [u8]): u64 {
    var hash = 14695981039346656037u64
    for index in 0usize..data.len() {
        hash = hash ^ (data[index] as u64)
        hash = hash.wrapping_mul(1099511628211u64)
    }
    hash
}

fn copy_type_ids(read values: [TypeId]): List<TypeId> {
    var out = List<TypeId>()
    for index in 0usize..values.len() {
        let copied = values[index]
        out.push(copied)
    }
    out
}

fn copy_optional_sizes(read values: [usize?]): List<usize?> {
    var out = List<usize?>()
    for index in 0usize..values.len() {
        let copied = values[index]
        out.push(copied)
    }
    out
}

fn copy_within_flows(read values: [WithinFlow]): List<WithinFlow> {
    var out = List<WithinFlow>()
    for index in 0usize..values.len() {
        let copied = values[index]
        out.push(copied)
    }
    out
}

fn copy_values(read values: [BorrowValue]): List<BorrowValue> {
    var out = List<BorrowValue>()
    for index in 0usize..values.len() {
        let copied = values[index]
        out.push(copied)
    }
    out
}

fn duplicate_constant(read item: BorrowConstant): BorrowConstant {
    var projections = List<u32>()
    for index in 0usize..item.projections.len() {
        let p = item.projections[index]
        projections.push(p)
    }
    var fields = List<BorrowConstant>()
    for index in 0usize..item.fields.len() {
        fields.push(duplicate_constant(item.fields[index]))
    }
    BorrowConstant(item.kind, item.ty, item.symbol, take projections, take fields)
}

fn duplicate_static(read item: BorrowStatic): BorrowStatic {
    let initializer: BorrowConstant? = if let present(c) = item.initializer { present(duplicate_constant(c)) } else { none }
    BorrowStatic(item.name.as_slice().to_vec(), item.ty, item.mutable_binding, item.span, take initializer)
}

fn duplicate_instruction(read item: BorrowInstruction): BorrowInstruction {
    let place: Place? = if let present(p) = item.place { present(p.duplicate()) } else { none }
    let numeric: NumericLiteral? = if let present(n) = item.numeric { present(n.duplicate()) } else { none }
    BorrowInstruction(item.op, item.result, copy_values(item.operands.as_slice()), take place, item.callee,
        item.span, item.scope, copy_sizes(item.predecessors.as_slice()), item.target, item.text.as_slice().to_vec(),
        item.number, copy_type_ids(item.type_arguments.as_slice()), item.opaque_type, item.zero_constant,
        item.constant_parameter, item.indirect_type, take numeric)
}

fn duplicate_block(read item: BorrowBlock): BorrowBlock {
    var instructions = List<BorrowInstruction>()
    for index in 0usize..item.instructions.len() {
        instructions.push(duplicate_instruction(item.instructions[index]))
    }
    BorrowBlock(take instructions, BorrowTerminator(item.exit.kind, item.exit.value, item.exit.first, item.exit.second, item.exit.span))
}

fn duplicate_local(read item: BorrowLocal): BorrowLocal {
    BorrowLocal(item.name.as_slice().to_vec(), item.ty, item.mutable_binding, item.span, item.mode, item.scope,
        item.order, item.static_storage, item.static_index)
}

pub fn duplicate_function(read item: BorrowFunction): BorrowFunction {
    var locals = List<BorrowLocal>()
    for index in 0usize..item.locals.len() {
        locals.push(duplicate_local(item.locals[index]))
    }
    var blocks = List<BorrowBlock>()
    for index in 0usize..item.blocks.len() {
        blocks.push(duplicate_block(item.blocks[index]))
    }
    BorrowFunction(item.name.as_slice().to_vec(), item.result, item.parameters, take locals, take blocks,
        copy_optional_sizes(item.scope_parents.as_slice()), copy_sizes(item.result_sources.as_slice()),
        copy_sizes(item.result_contents.as_slice()), copy_within_flows(item.within_flows.as_slice()),
        item.two_phase_receiver, item.indirect_contract, item.declaration_only, item.unsafe_function,
        item.span, item.values, item.region_signature, item.constructor_self_slot,
        copy_sizes(item.call_local_parameters.as_slice()), item.external,
        copy_type_ids(item.generic_parameters.as_slice()), copy_sizes(item.generic_result_sources.as_slice()),
        item.exported_definition)
}

fn is_empty_type(read types: TypeStore, ty: TypeId): bool {
    if ty.is_unknown() { return false }
    ty.same(TypeId.never()) || types.uninhabited(ty)
}

fn value_is_dead(read dead: [bool], val: BorrowValue): bool {
    if let present(id) = val.id {
        if id < dead.len() && dead[id] { return true }
    }
    false
}

// Port of bootstrap/instances/specialize.cpp `neutralizeEmptyValues`:
// once a generic parameter is substituted with an uninhabited type (e.g. Never or an
// empty enum), any instruction producing or consuming that empty value terminates its
// block as Unreachable, and dead SSA values are propagated out of phis and terminators.
pub fn neutralize_empty_values(mut function: BorrowFunction, read types: TypeStore): Unit {
    if function.blocks.is_empty() { return }
    var dead = List<bool>()
    for _ in 0usize..function.values { dead.push(false) }

    // Pass 1: truncate any block at the first instruction producing/consuming an empty value.
    for b_idx in 0usize..function.blocks.len() {
        var cut: usize? = none
        let count = function.blocks[b_idx].instructions.len()
        for i_idx in 0usize..count {
            let inst = read function.blocks[b_idx].instructions[i_idx]
            let is_phi = if let BorrowOp.Phi = inst.op { true } else { false }
            var produces_empty = is_empty_type(types, inst.result.ty)
            var consumes_empty = false
            if !is_phi {
                for op_idx in 0usize..inst.operands.len() {
                    if is_empty_type(types, inst.operands[op_idx].ty) { consumes_empty = true; break }
                }
                if let present(tgt) = inst.target, is_empty_type(types, tgt.ty) { consumes_empty = true }
            }
            if produces_empty || consumes_empty {
                // Keep the producing instruction (e.g. a call returning Never) if it didn't consume empty;
                // drop everything strictly after it, or drop the instruction itself if it consumed empty.
                let keep_end = if consumes_empty { i_idx } else { i_idx + 1usize }
                cut = present(keep_end)
                break
            }
        }
        if let present(keep_end) = cut {
            for dead_idx in keep_end..count {
                if let present(id) = function.blocks[b_idx].instructions[dead_idx].result.id {
                    if id < dead.len() { dead[id] = true }
                }
            }
            function.blocks[b_idx].instructions.truncate(keep_end)
            function.blocks[b_idx].exit.kind = BorrowExit.Unreachable
            function.blocks[b_idx].exit.value = none
        }
        if let present(exit_val) = function.blocks[b_idx].exit.value {
            if is_empty_type(types, exit_val.ty) {
                function.blocks[b_idx].exit.kind = BorrowExit.Unreachable
                function.blocks[b_idx].exit.value = none
            }
        }
    }

    // Pass 2: fixed-point reachability + dead value propagation across phis and readers.
    var changed = true
    while changed {
        changed = false
        var reachable = List<bool>()
        for _ in 0usize..function.blocks.len() { reachable.push(false) }
        var queue = List<usize>()
        reachable[0usize] = true
        queue.push(0usize)
        var head = 0usize
        while head < queue.len() {
            let current = queue[head]
            head += 1usize
            let succs = function.blocks[current].exit.successors()
            for s_idx in 0usize..succs.len() {
                let target = succs[s_idx]
                if target < reachable.len() && !reachable[target] {
                    reachable[target] = true
                    queue.push(target + 0usize)
                }
            }
        }

        // Values defined in unreachable blocks are dead.
        for b_idx in 0usize..function.blocks.len() {
            if !reachable[b_idx] {
                for i_idx in 0usize..function.blocks[b_idx].instructions.len() {
                    if let present(id) = function.blocks[b_idx].instructions[i_idx].result.id {
                        if id < dead.len() && !dead[id] {
                            dead[id] = true
                            changed = true
                        }
                    }
                }
            }
        }

        // Filter phi incoming edges and cut blocks at instructions reading dead values.
        for b_idx in 0usize..function.blocks.len() {
            if !reachable[b_idx] { continue }
            var cut: usize? = none
            let count = function.blocks[b_idx].instructions.len()
            for i_idx in 0usize..count {
                let is_phi = if let BorrowOp.Phi = function.blocks[b_idx].instructions[i_idx].op { true } else { false }
                if is_phi {
                    var new_operands = List<BorrowValue>()
                    var new_preds = List<usize>()
                    let op_len = function.blocks[b_idx].instructions[i_idx].operands.len()
                    let pred_len = function.blocks[b_idx].instructions[i_idx].predecessors.len()
                    let pairs = if op_len < pred_len { op_len } else { pred_len }
                    for k in 0usize..pairs {
                        let pred = function.blocks[b_idx].instructions[i_idx].predecessors[k]
                        let val = function.blocks[b_idx].instructions[i_idx].operands[k]
                        if pred < reachable.len() && reachable[pred] && !value_is_dead(dead.as_slice(), val) &&
                            !is_empty_type(types, val.ty) {
                            new_operands.push(val)
                            new_preds.push(pred + 0usize)
                        }
                    }
                    if new_operands.len() != op_len { changed = true }
                    function.blocks[b_idx].instructions[i_idx].operands = take new_operands
                    function.blocks[b_idx].instructions[i_idx].predecessors = take new_preds
                    if function.blocks[b_idx].instructions[i_idx].operands.is_empty() {
                        cut = present(i_idx)
                        break
                    }
                } else {
                    var reads_dead = false
                    for k in 0usize..function.blocks[b_idx].instructions[i_idx].operands.len() {
                        if value_is_dead(dead.as_slice(), function.blocks[b_idx].instructions[i_idx].operands[k]) {
                            reads_dead = true
                            break
                        }
                    }
                    if !reads_dead, let present(tgt) = function.blocks[b_idx].instructions[i_idx].target {
                        if value_is_dead(dead.as_slice(), tgt) { reads_dead = true }
                    }
                    if reads_dead {
                        cut = present(i_idx)
                        break
                    }
                }
            }
            if let present(keep_end) = cut {
                for dead_idx in keep_end..count {
                    if let present(id) = function.blocks[b_idx].instructions[dead_idx].result.id {
                        if id < dead.len() && !dead[id] {
                            dead[id] = true
                            changed = true
                        }
                    }
                }
                function.blocks[b_idx].instructions.truncate(keep_end)
                function.blocks[b_idx].exit.kind = BorrowExit.Unreachable
                function.blocks[b_idx].exit.value = none
                changed = true
            }
            if let present(exit_val) = function.blocks[b_idx].exit.value {
                if value_is_dead(dead.as_slice(), exit_val) {
                    function.blocks[b_idx].exit.kind = BorrowExit.Unreachable
                    function.blocks[b_idx].exit.value = none
                    changed = true
                }
            }
        }
    }
}

// Port of bootstrap/instances/callables.cpp `callableContract`:
// constructs the TypeStore CallableType descriptor matching a concrete BorrowFunction.
pub fn callable_contract(read target: BorrowFunction): CallableType {
    var contract = CallableType.new()
    for index in 0usize..target.parameters {
        let param = read target.locals[index]
        contract.parameters.push(CallableParameter(param.ty, param.mode, param.name.as_slice().to_vec()))
    }
    contract.result = target.result
    contract.abi_result = target.result
    contract.result_sources = copy_sizes(target.result_sources.as_slice())
    contract.unsafe_call = target.unsafe_function
    contract.name = target.name.as_slice().to_vec()
    contract
}

fn access_for_mode(mode: ParameterMode): ValueAccess {
    match mode {
        ParameterMode.Read => ValueAccess.Read,
        ParameterMode.Mut => ValueAccess.Mut,
        _ => ValueAccess.Owned
    }
}

// Port of bootstrap/instances/callables.cpp `callableAdapter`:
// builds a forwarding BorrowFunction matching `expected_type` (a callable / function-pointer
// TypeId) that calls `target_index`, adapting result / mode mismatches (such as Never -> T).
pub fn callable_adapter(mut types: TypeStore, read target: BorrowFunction, target_index: usize,
    expected_type: TypeId): BorrowFunction {
    let expected_sig = types.callable(expected_type).duplicate()
    var adapter_name = target.name.as_slice().to_vec()
    append_bytes(mut adapter_name, b"$adapter$")
    append_u64_hex(mut adapter_name, fnv1a_64(type_identity(types, expected_type).as_slice()))

    var locals = List<BorrowLocal>()
    var call_operands = List<BorrowValue>()
    var instructions = List<BorrowInstruction>()
    var next_id = 0usize

    for index in 0usize..expected_sig.parameters.len() {
        let param = read expected_sig.parameters[index]
        let erased_param_ty = types.erase_regions(param.ty)
        let is_mut = if let ParameterMode.Mut = param.mode { true } else { false }
        var pname = param.name.as_slice().to_vec()
        if pname.is_empty() {
            append_bytes(mut pname, b"p")
            append_usize_dec(mut pname, index)
        }
        locals.push(BorrowLocal(take pname, erased_param_ty, is_mut, target.span, param.mode, 0usize,
            index as u32, false, 0usize))
        let loaded = BorrowValue(present(next_id), erased_param_ty, access_for_mode(param.mode))
        next_id += 1usize
        let load_op = match param.mode {
            ParameterMode.Read => BorrowOp.BorrowRead,
            ParameterMode.Mut => BorrowOp.BorrowMut,
            ParameterMode.Take => BorrowOp.Move,
            ParameterMode.Value => BorrowOp.Load
        }
        instructions.push(BorrowInstruction(load_op, loaded, List<BorrowValue>(), present(Place.of_local(index)),
            none, target.span, 0usize, List<usize>(), none, List<u8>(), 0i64, List<TypeId>(), TypeId.unknown(),
            false, TypeId.unknown(), TypeId.unknown(), none))
        call_operands.push(loaded)
    }

    let call_result = BorrowValue(present(next_id), target.result, ValueAccess.Owned)
    next_id += 1usize
    instructions.push(BorrowInstruction(BorrowOp.Call, call_result, take call_operands, none,
        present(target_index), target.span, 0usize, List<usize>(), none, List<u8>(), 0i64, List<TypeId>(),
        TypeId.unknown(), false, TypeId.unknown(), TypeId.unknown(), none))

    let expected_result = types.erase_regions(expected_sig.result)
    var exit = BorrowTerminator(BorrowExit.Return, present(call_result), 0usize, 0usize, target.span)
    if target.result.same(TypeId.never()) {
        exit = BorrowTerminator(BorrowExit.Unreachable, none, 0usize, 0usize, target.span)
    } else if expected_result.same(TypeId.unit()) && !target.result.same(TypeId.unit()) {
        let unit_val = BorrowValue(present(next_id), TypeId.unit(), ValueAccess.Owned)
        next_id += 1usize
        instructions.push(BorrowInstruction(BorrowOp.Constant, unit_val, List<BorrowValue>(), none, none,
            target.span, 0usize, List<usize>(), none, List<u8>(), 0i64, List<TypeId>(), TypeId.unknown(),
            true, TypeId.unknown(), TypeId.unknown(), none))
        exit = BorrowTerminator(BorrowExit.Return, present(unit_val), 0usize, 0usize, target.span)
    }

    var blocks = List<BorrowBlock>()
    blocks.push(BorrowBlock(take instructions, take exit))
    var scope_parents = List<usize?>()
    scope_parents.push(none)

    var adapter = BorrowFunction(take adapter_name, expected_result, expected_sig.parameters.len(), take locals,
        take blocks, take scope_parents, copy_sizes(expected_sig.result_sources.as_slice()), List<usize>(),
        List<WithinFlow>(), false, false, false, expected_sig.unsafe_call, target.span, next_id,
        expected_type, none, List<usize>(), false, List<TypeId>(), List<usize>(), false)
    neutralize_empty_values(mut adapter, types)
    adapter
}

// Port of bootstrap/instances/specialize.h `TypeRecipe` & `Queries`:
// incremental cache of specialized nominal types and monomorphized functions.
pub type TypeRecipe {
    pub origin: TypeId
    pub arguments: List<TypeId>
    pub result: TypeId
}

pub type CachedCallSite {
    pub block_index: usize
    pub inst_index: usize
    pub callee_template: usize
    pub callee_args: List<TypeId>
    pub coerce_target: TypeId
}

pub type CachedInstance {
    pub template: usize
    pub arguments: List<TypeId>
    pub body: BorrowFunction
    pub referenced_types: List<TypeId>
    pub call_sites: List<CachedCallSite>
}

pub type SpecializationQueries {
    pub type_recipes: List<TypeRecipe>
    pub instances: List<CachedInstance>
    pub cache_hits: usize
    type_index: Map<List<u32>, usize>
    instance_index: Map<List<u32>, usize>
}

fn type_recipe_key(origin: TypeId, read arguments: [TypeId]): List<u32> {
    var key = List<u32>()
    key.push(origin.index)
    for index in 0usize..arguments.len() {
        key.push(arguments[index].index)
    }
    key
}

fn duplicate_call_sites(read sites: [CachedCallSite]): List<CachedCallSite> {
    var out = List<CachedCallSite>()
    for i in 0usize..sites.len() {
        out.push(CachedCallSite(sites[i].block_index, sites[i].inst_index, sites[i].callee_template,
            copy_type_ids(sites[i].callee_args.as_slice()), sites[i].coerce_target))
    }
    out
}

extend SpecializationQueries {
    pub static fn new(): SpecializationQueries {
        SpecializationQueries(List<TypeRecipe>(), List<CachedInstance>(), 0usize, Map<List<u32>, usize>(), Map<List<u32>, usize>())
    }

    pub fn find_type(origin: TypeId, read arguments: [TypeId]): TypeId? {
        let key = type_recipe_key(origin, arguments)
        if let present(index) = self.type_index.get(key) {
            return present(self.type_recipes[*index].result)
        }
        none
    }

    pub mut fn record_type(origin: TypeId, read arguments: [TypeId], result: TypeId): Unit {
        let key = type_recipe_key(origin, arguments)
        if self.type_index.contains_key(key.as_slice().to_vec()) { return }
        let idx = self.type_recipes.len()
        let _ = self.type_index.insert(take key, idx)
        self.type_recipes.push(TypeRecipe(origin, copy_type_ids(arguments), result))
    }

    pub fn find_instance(template: usize, read arguments: [TypeId]): usize? {
        let key = instance_key(template, arguments)
        if let present(index) = self.instance_index.get(key) {
            return present(*index)
        }
        none
    }

    pub mut fn record_instance(template: usize, read arguments: [TypeId], take body: BorrowFunction,
        take referenced_types: List<TypeId>, take call_sites: List<CachedCallSite> = List<CachedCallSite>()): Unit {
        let key = instance_key(template, arguments)
        if let present(existing) = self.instance_index.get(key.as_slice().to_vec()) {
            let slot = *existing
            self.instances[slot] = CachedInstance(template, copy_type_ids(arguments), take body, take referenced_types, take call_sites)
            return
        }
        let idx = self.instances.len()
        let _ = self.instance_index.insert(take key, idx)
        self.instances.push(CachedInstance(template, copy_type_ids(arguments), take body, take referenced_types, take call_sites))
    }

    // Evicts cached type recipes and specialized functions touched by any changed template or type.
    pub mut fn invalidate(read changed_functions: [usize], read changed_types: [TypeId]): Unit {
        var kept_recipes = List<TypeRecipe>()
        var new_type_index = Map<List<u32>, usize>()
        for index in 0usize..self.type_recipes.len() {
            let recipe = read self.type_recipes[index]
            var stale = false
            for c_idx in 0usize..changed_types.len() {
                if recipe.origin.same(changed_types[c_idx]) || recipe.result.same(changed_types[c_idx]) {
                    stale = true
                    break
                }
                for a_idx in 0usize..recipe.arguments.len() {
                    if recipe.arguments[a_idx].same(changed_types[c_idx]) { stale = true; break }
                }
                if stale { break }
            }
            if !stale {
                let idx = kept_recipes.len()
                let _ = new_type_index.insert(type_recipe_key(recipe.origin, recipe.arguments.as_slice()), idx)
                kept_recipes.push(TypeRecipe(recipe.origin, copy_type_ids(recipe.arguments.as_slice()), recipe.result))
            }
        }
        self.type_recipes = take kept_recipes
        self.type_index = take new_type_index

        var kept_instances = List<CachedInstance>()
        var new_instance_index = Map<List<u32>, usize>()
        for index in 0usize..self.instances.len() {
            let entry = read self.instances[index]
            var stale = false
            for f_idx in 0usize..changed_functions.len() {
                if entry.template == changed_functions[f_idx] { stale = true; break }
            }
            if !stale {
                for c_idx in 0usize..changed_types.len() {
                    for a_idx in 0usize..entry.arguments.len() {
                        if entry.arguments[a_idx].same(changed_types[c_idx]) { stale = true; break }
                    }
                    if stale { break }
                    for r_idx in 0usize..entry.referenced_types.len() {
                        if entry.referenced_types[r_idx].same(changed_types[c_idx]) { stale = true; break }
                    }
                    if stale { break }
                }
            }
            if !stale {
                let idx = kept_instances.len()
                let _ = new_instance_index.insert(instance_key(entry.template, entry.arguments.as_slice()), idx)
                kept_instances.push(CachedInstance(entry.template, copy_type_ids(entry.arguments.as_slice()),
                    duplicate_function(entry.body), copy_type_ids(entry.referenced_types.as_slice()),
                    duplicate_call_sites(entry.call_sites.as_slice())))
            }
        }
        self.instances = take kept_instances
        self.instance_index = take new_instance_index
    }
}

fn instance_key(template: usize, read arguments: [TypeId]): List<u32> {
    var key = List<u32>()
    key.push(template as u32)
    for index in 0usize..arguments.len() {
        key.push(arguments[index].index)
    }
    key
}

fn adapter_key(target: usize, expected_type: TypeId): List<u32> {
    var key = List<u32>()
    key.push(target as u32)
    key.push(expected_type.index)
    key
}

// Mangling mirrors bootstrap/instances/specialize.cpp:
// `base<arg0, arg1, ...>` with an FNV-1a 64-bit hash suffix whenever an argument contains
// a function pointer so distinct function-pointer signatures never collide.
pub fn mangle_instance_name(read base: [u8], read arguments: [TypeId], read types: TypeStore): List<u8> {
    if arguments.is_empty() { return base.to_vec() }
    var out = base.to_vec()
    append_bytes(mut out, b"<")
    var has_fn_ptr = false
    for index in 0usize..arguments.len() {
        if index > 0usize { append_bytes(mut out, b", ") }
        let arg = arguments[index]
        if contains_function_pointer(types, arg) { has_fn_ptr = true }
        let id_text = type_identity(types, arg)
        append_bytes(mut out, id_text.as_slice())
    }
    append_bytes(mut out, b">")
    if has_fn_ptr {
        let digest = fnv1a_64(out.as_slice())
        append_bytes(mut out, b"$fn$")
        append_u64_hex(mut out, digest)
    }
    out
}

type RecordedInstance {
    template: usize
    arguments: List<TypeId>
    slot: usize
}

type Planner {
    output: BorrowProgram
    instances: Map<List<u32>, usize>
    recorded: List<RecordedInstance>
    adapters: Map<List<u32>, usize>
    checked_types: Set<u32>
    destructors_done: Set<u32>
    depth: usize
}

fn placeholder_function(span: Span): BorrowFunction {
    var parents = List<usize?>()
    parents.push(none)
    BorrowFunction(List<u8>(), TypeId.unit(), 0usize, List<BorrowLocal>(), List<BorrowBlock>(), take parents,
        List<usize>(), List<usize>(), List<WithinFlow>(), false, false, true, false, span, 0usize,
        TypeId.unknown(), none, List<usize>(), false, List<TypeId>(), List<usize>(), false)
}

fn substitute_cached(mut types: TypeStore, read bindings: [TypeBinding], mut cache: Map<u32, TypeId>,
    ty: TypeId): TypeId {
    if ty.is_unknown() { return ty }
    if let present(found) = cache.get(ty.index) { return *found }
    let substituted = if bindings.is_empty() { ty } else { types.substitute(ty, bindings) }
    let erased = types.erase_regions(substituted)
    let key_idx = ty.index
    let val_copy = erased
    let _ = cache.insert(key_idx, val_copy)
    erased
}

fn find_source_destructor(read source: BorrowProgram, read types: TypeStore, ty: TypeId): (usize, List<TypeId>)? {
    for index in 0usize..source.destructors.len() {
        let entry = source.destructors[index]
        if entry.ty.same(ty) {
            return present((entry.function, List<TypeId>()))
        }
    }
    if types.is_product(ty) {
        let origin = types.product(ty).generic_origin
        if !origin.is_unknown() {
            let args = copy_type_ids(types.product(ty).generic_arguments.as_slice())
            for index in 0usize..source.destructors.len() {
                let entry = source.destructors[index]
                if entry.ty.same(origin) {
                    return present((entry.function, take args))
                }
            }
        }
    }
    none
}

fn validate_concrete(mut planner: Planner, read types: TypeStore, ty: TypeId, span: Span): Unit throws SpecializeError {
    if ty.is_unknown() || planner.checked_types.contains(ty.index) { return }
    let ty_idx = ty.index
    let _ = planner.checked_types.insert(ty_idx)
    if types.is_symbolic(ty) {
        throw SpecializeError.new(span, b"unspecialized symbolic type reached concrete instantiation")
    }
    if types.is_view(ty) {
        let payload = types.view(ty).payload
        try validate_concrete(mut planner, types, payload, span)
        return
    }
    if types.is_pointer(ty) {
        let payload = types.pointer(ty).payload
        try validate_concrete(mut planner, types, payload, span)
        return
    }
    if types.is_slice(ty) {
        let element = types.slice(ty).element
        try validate_concrete(mut planner, types, element, span)
        return
    }
    if types.is_erased(ty) || types.is_opaque(ty) || types.is_callable(ty) { return }
    let _ = coroutine_dependent(types, ty)
    if object_layout(types, ty).is_none() {
        throw SpecializeError.new(span, b"concrete type has no valid object layout")
    }
}

fn ensure_destructor(mut planner: Planner, read source: BorrowProgram, mut types: TypeStore,
    mut queries: SpecializationQueries, ty: TypeId, span: Span): Unit throws SpecializeError {
    if ty.is_unknown() || planner.destructors_done.contains(ty.index) { return }
    let ty_idx = ty.index
    let _ = planner.destructors_done.insert(ty_idx)
    if !types.is_product(ty) { return }

    // Recursively ensure destructors of component / field / variant types first.
    let field_count = types.product(ty).fields.len()
    var field_types = List<TypeId>()
    for index in 0usize..field_count {
        let ft = types.product(ty).fields[index].ty
        field_types.push(ft)
    }
    for index in 0usize..field_types.len() {
        try ensure_destructor(mut planner, source, mut types, mut queries, field_types[index], span)
    }
    let comp_count = types.product(ty).components.len()
    var comp_types = List<TypeId>()
    for index in 0usize..comp_count {
        let ct = types.product(ty).components[index]
        comp_types.push(ct)
    }
    for index in 0usize..comp_types.len() {
        try ensure_destructor(mut planner, source, mut types, mut queries, comp_types[index], span)
    }

    if let present((dtor_fn, dtor_args)) = find_source_destructor(source, types, ty) {
        let specialized = try specialize_instance(mut planner, source, mut types, mut queries, dtor_fn, dtor_args.as_slice(), span)
        planner.output.destructors.push(Destructor(ty, specialized))
        types.set_destructor(ty, specialized as i64)
    }
}

fn ensure_adapter(mut planner: Planner, mut types: TypeStore, target_index: usize,
    expected_type: TypeId): usize {
    let key = adapter_key(target_index, expected_type)
    if let present(existing) = planner.adapters.get(key.as_slice().to_vec()) {
        return *existing
    }
    let slot = planner.output.functions.len()
    let _ = planner.adapters.insert(take key, slot + 0usize)
    let target_copy = duplicate_function(planner.output.functions[target_index])
    let adapter = callable_adapter(mut types, target_copy, target_index, expected_type)
    planner.output.functions.push(take adapter)
    slot
}

fn specialize_instance(mut planner: Planner, read source: BorrowProgram, mut types: TypeStore,
    mut queries: SpecializationQueries, template_index: usize, read raw_arguments: [TypeId], span: Span): usize throws SpecializeError {
    if template_index >= source.functions.len() {
        throw SpecializeError.new(span, b"specialization target function index out of range")
    }
    var arguments = List<TypeId>()
    for index in 0usize..raw_arguments.len() {
        let erased = types.erase_regions(raw_arguments[index])
        arguments.push(erased)
    }
    let key = instance_key(template_index, arguments.as_slice())
    if let present(existing) = planner.instances.get(key.as_slice().to_vec()) {
        return *existing
    }
    if planner.depth >= MAX_SPECIALIZATION_DEPTH {
        throw SpecializeError.new(span, b"generic specialization depth limit exceeded")
    }
    let template = read source.functions[template_index]
    if template.generic_parameters.len() != arguments.len() {
        throw SpecializeError.new(span, b"generic specialization argument count mismatch")
    }

    // Reuse cached specialized body when present in `queries` without re-substituting.
    if let present(cached_idx) = queries.find_instance(template_index, arguments.as_slice()) {
        queries.cache_hits += 1usize
        let slot = planner.output.functions.len()
        let _ = planner.instances.insert(take key, slot + 0usize)
        let ref_types = copy_type_ids(queries.instances[cached_idx].referenced_types.as_slice())
        let sites = duplicate_call_sites(queries.instances[cached_idx].call_sites.as_slice())
        var reused = duplicate_function(queries.instances[cached_idx].body)
        planner.output.functions.push(placeholder_function(template.span))
        planner.depth += 1usize
        for r_idx in 0usize..ref_types.len() {
            try ensure_destructor(mut planner, source, mut types, mut queries, ref_types[r_idx], template.span)
        }
        for s_idx in 0usize..sites.len() {
            let site = read sites[s_idx]
            let specialized_callee = try specialize_instance(mut planner, source, mut types, mut queries,
                site.callee_template, site.callee_args.as_slice(), template.span)
            var resolved = specialized_callee
            if !site.coerce_target.is_unknown() && types.is_callable(site.coerce_target) {
                let target_sig = callable_contract(planner.output.functions[specialized_callee])
                let target_fn_ty = types.callable_type(take target_sig)
                if !types.erase_regions(target_fn_ty).same(types.erase_regions(site.coerce_target)) {
                    resolved = ensure_adapter(mut planner, mut types, specialized_callee, site.coerce_target)
                }
            }
            if site.block_index < reused.blocks.len() && site.inst_index < reused.blocks[site.block_index].instructions.len() {
                reused.blocks[site.block_index].instructions[site.inst_index].callee = present(resolved)
            }
        }
        planner.output.functions[slot] = take reused
        planner.depth -= 1usize
        return slot
    }

    var bindings = List<TypeBinding>()
    for index in 0usize..arguments.len() {
        bindings.push(TypeBinding(template.generic_parameters[index], arguments[index]))
    }

    let slot = planner.output.functions.len()
    let _ = planner.instances.insert(take key, slot + 0usize)
    planner.recorded.push(RecordedInstance(template_index, copy_type_ids(arguments.as_slice()), slot + 0usize))
    planner.output.functions.push(placeholder_function(template.span))
    planner.depth += 1usize

    var subst_cache = Map<u32, TypeId>()
    let concrete_result = substitute_cached(mut types, bindings.as_slice(), mut subst_cache, template.result)
    try validate_concrete(mut planner, types, concrete_result, template.span)
    try ensure_destructor(mut planner, source, mut types, mut queries, concrete_result, template.span)

    var locals = List<BorrowLocal>()
    for index in 0usize..template.locals.len() {
        let entry = read template.locals[index]
        let concrete_ty = substitute_cached(mut types, bindings.as_slice(), mut subst_cache, entry.ty)
        try validate_concrete(mut planner, types, concrete_ty, entry.span)
        try ensure_destructor(mut planner, source, mut types, mut queries, concrete_ty, entry.span)
        locals.push(BorrowLocal(entry.name.as_slice().to_vec(), concrete_ty, entry.mutable_binding, entry.span,
            entry.mode, entry.scope, entry.order, entry.static_storage, entry.static_index))
    }

    var result_sources = copy_sizes(template.result_sources.as_slice())
    for index in 0usize..template.generic_result_sources.len() {
        let param_pos = template.generic_result_sources[index]
        if param_pos < locals.len() {
            let param_ty = locals[param_pos].ty
            if types.is_view(param_ty) || types.contains_views(param_ty, true) {
                var already = false
                for r_idx in 0usize..result_sources.len() {
                    if result_sources[r_idx] == param_pos { already = true; break }
                }
                if !already { result_sources.push(param_pos + 0usize) }
            }
        }
    }

    var call_sites = List<CachedCallSite>()
    var blocks = List<BorrowBlock>()
    for b_idx in 0usize..template.blocks.len() {
        let src_block = read template.blocks[b_idx]
        var instructions = List<BorrowInstruction>()
        for i_idx in 0usize..src_block.instructions.len() {
            let src = read src_block.instructions[i_idx]
            let res_ty = substitute_cached(mut types, bindings.as_slice(), mut subst_cache, src.result.ty)
            if !res_ty.is_unknown() {
                try validate_concrete(mut planner, types, res_ty, src.span)
                try ensure_destructor(mut planner, source, mut types, mut queries, res_ty, src.span)
            }
            let result = BorrowValue(src.result.id, res_ty, src.result.access)

            var operands = List<BorrowValue>()
            for op_idx in 0usize..src.operands.len() {
                let op_val = src.operands[op_idx]
                let op_ty = substitute_cached(mut types, bindings.as_slice(), mut subst_cache, op_val.ty)
                operands.push(BorrowValue(op_val.id, op_ty, op_val.access))
            }

            let target: BorrowValue? = if let present(tgt) = src.target {
                let tgt_ty = substitute_cached(mut types, bindings.as_slice(), mut subst_cache, tgt.ty)
                present(BorrowValue(tgt.id, tgt_ty, tgt.access))
            } else { none }

            let place: Place? = if let present(p) = src.place {
                var projs = List<Projection>()
                for p_idx in 0usize..p.fields.len() {
                    let proj = p.fields[p_idx]
                    let p_ty = substitute_cached(mut types, bindings.as_slice(), mut subst_cache, proj.ty)
                    projs.push(Projection(proj.kind, proj.index, proj.count, p_ty))
                }
                present(Place(p.root, take projs))
            } else { none }

            let opaque_type = substitute_cached(mut types, bindings.as_slice(), mut subst_cache, src.opaque_type)
            let indirect_type = substitute_cached(mut types, bindings.as_slice(), mut subst_cache, src.indirect_type)

            var number = src.number
            var zero_constant = src.zero_constant
            var numeric: NumericLiteral? = if let present(n) = src.numeric { present(n.duplicate()) } else { none }

            // Evaluate const-generic parameters into concrete constant payloads.
            if !src.constant_parameter.is_unknown() {
                let eval_ty = substitute_cached(mut types, bindings.as_slice(), mut subst_cache, src.constant_parameter)
                if let present(lit) = types.scalar_constant_value(eval_ty) {
                    zero_constant = lit.low == 0u64 && lit.high == 0u64 && lit.floating.is_empty()
                    if let present(i64_val) = types.constant_value(eval_ty) { number = i64_val }
                    numeric = present(lit.duplicate())
                } else if let present(i64_val) = types.constant_value(eval_ty) {
                    number = i64_val
                    zero_constant = i64_val == 0i64
                    numeric = present(NumericLiteral.integer(i64_val))
                } else {
                    throw SpecializeError.new(src.span, b"const generic parameter could not be evaluated to a concrete value")
                }
            }

            // Rewrite direct callees & function addresses to specialized instances.
            var callee = src.callee
            if let present(src_callee) = src.callee {
                var call_args = List<TypeId>()
                for a_idx in 0usize..src.type_arguments.len() {
                    let arg_ty = substitute_cached(mut types, bindings.as_slice(), mut subst_cache, src.type_arguments[a_idx])
                    call_args.push(arg_ty)
                }
                let specialized_callee = try specialize_instance(mut planner, source, mut types, mut queries, src_callee,
                    call_args.as_slice(), src.span)
                callee = present(specialized_callee)

                // Adapt callable coercions when the specialized target signature differs from expected.
                var coerce_target = TypeId.unknown()
                if let BorrowOp.CallableCoerce = src.op {
                    let expected_fn_ty = if !indirect_type.is_unknown() { indirect_type } else { res_ty }
                    coerce_target = expected_fn_ty
                    if types.is_callable(expected_fn_ty) {
                        let target_sig = callable_contract(planner.output.functions[specialized_callee])
                        let target_fn_ty = types.callable_type(take target_sig)
                        if !types.erase_regions(target_fn_ty).same(types.erase_regions(expected_fn_ty)) {
                            let adapted = ensure_adapter(mut planner, mut types, specialized_callee, expected_fn_ty)
                            callee = present(adapted)
                        }
                    }
                }
                call_sites.push(CachedCallSite(b_idx + 0usize, i_idx + 0usize, src_callee, take call_args, coerce_target))
            }

            // Ensure destructor specialization for DropPlace targets.
            if let BorrowOp.DropPlace = src.op, let present(drop_place) = place {
                if drop_place.root >= 0i64 && (drop_place.root as usize) < locals.len() {
                    let root_ty = locals[drop_place.root as usize].ty
                    if let present(dropped_ty) = projected_type(types, root_ty, drop_place.fields.as_slice()) {
                        try ensure_destructor(mut planner, source, mut types, mut queries, dropped_ty, src.span)
                    }
                }
            }

            instructions.push(BorrowInstruction(src.op, result, take operands, take place, callee, src.span,
                src.scope, copy_sizes(src.predecessors.as_slice()), target, src.text.as_slice().to_vec(),
                number, List<TypeId>(), opaque_type, zero_constant, TypeId.unknown(), indirect_type, take numeric))
        }

        let exit_val: BorrowValue? = if let present(ev) = src_block.exit.value {
            let ev_ty = substitute_cached(mut types, bindings.as_slice(), mut subst_cache, ev.ty)
            present(BorrowValue(ev.id, ev_ty, ev.access))
        } else { none }
        blocks.push(BorrowBlock(take instructions, BorrowTerminator(src_block.exit.kind, exit_val,
            src_block.exit.first, src_block.exit.second, src_block.exit.span)))
    }

    let concrete_region_sig = substitute_cached(mut types, bindings.as_slice(), mut subst_cache, template.region_signature)
    let mangled = mangle_instance_name(template.name.as_slice(), arguments.as_slice(), types)
    var specialized = BorrowFunction(take mangled, concrete_result, template.parameters, take locals, take blocks,
        copy_optional_sizes(template.scope_parents.as_slice()), take result_sources,
        copy_sizes(template.result_contents.as_slice()), copy_within_flows(template.within_flows.as_slice()),
        template.two_phase_receiver, template.indirect_contract, template.declaration_only,
        template.unsafe_function, template.span, template.values, concrete_region_sig,
        template.constructor_self_slot, copy_sizes(template.call_local_parameters.as_slice()),
        template.external, List<TypeId>(), List<usize>(), template.exported_definition)
    neutralize_empty_values(mut specialized, types)

    // Record this newly specialized instance in incremental queries right away.
    var referenced = List<TypeId>()
    { let copied_r = specialized.result; referenced.push(copied_r) }
    for l_idx in 0usize..specialized.locals.len() {
        let lty = specialized.locals[l_idx].ty
        let lty_copy = lty
        referenced.push(lty_copy)
        if types.is_product(lty) {
            let origin = types.product(lty).generic_origin
            if !origin.is_unknown() {
                queries.record_type(origin, types.product(lty).generic_arguments.as_slice(), lty)
            }
        }
    }
    queries.record_instance(template_index, arguments.as_slice(), duplicate_function(specialized), take referenced, take call_sites)

    planner.output.functions[slot] = take specialized
    planner.depth -= 1usize
    slot
}

// Port of bootstrap/instances/specialize.cpp `specialize`:
// demand-driven monomorphization of `source` onto concrete `TypeStore` TypeIds.
pub fn specialize(read source: BorrowProgram, mut types: TypeStore): BorrowProgram throws SpecializeError {
    var unused = SpecializationQueries.new()
    try specialize_with_queries(source, mut types, mut unused)
}

// Demand-driven monomorphization recording instantiated generic types and function
// instances into `queries` for incremental invalidation and reuse.
pub fn specialize_with_queries(read source: BorrowProgram, mut types: TypeStore,
    mut queries: SpecializationQueries): BorrowProgram throws SpecializeError {
    var planner = Planner(
        BorrowProgram(List<BorrowFunction>(), List<BorrowStatic>(), List<Destructor>(), none),
        Map<List<u32>, usize>(),
        List<RecordedInstance>(),
        Map<List<u32>, usize>(),
        Set<u32>(),
        Set<u32>(),
        0usize
    )

    // Specialize statics first and ensure their types are concrete and destructors registered.
    for index in 0usize..source.statics.len() {
        var item = duplicate_static(source.statics[index])
        item.ty = types.erase_regions(item.ty)
        try validate_concrete(mut planner, types, item.ty, item.span)
        try ensure_destructor(mut planner, source, mut types, mut queries, item.ty, item.span)
        planner.output.statics.push(take item)
    }

    let empty_args = List<TypeId>()
    if let present(entry_idx) = source.entry {
        let specialized_entry = try specialize_instance(mut planner, source, mut types, mut queries, entry_idx,
            empty_args.as_slice(), source.functions[entry_idx].span)
        planner.output.entry = present(specialized_entry)
    }

    // Specialize all concrete root functions (exported, external, or non-generic definitions).
    for index in 0usize..source.functions.len() {
        let func = read source.functions[index]
        if !func.generic_parameters.is_empty() { continue }
        if !func.declaration_only || func.exported_definition || func.external {
            let _ = try specialize_instance(mut planner, source, mut types, mut queries, index, empty_args.as_slice(), func.span)
        }
    }

    planner.output
}
