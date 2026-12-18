import alloc.hash_map.{ Set }
import alloc.vec.{ List }
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode }
import nylon_types.{ DataType, Pointee, PointerAccess, ProductId, Scalar }
import nylon_types.TypeIdentity
import super.super.super.interface_solving.interfaces
import super.super.super.{ BinaryProductDemand, Binding, Body, CheckError, CheckPhase, CheckReason, ClosureCapture, ClosureCaptureSpec, ClosureDemand, Context, Fact, FunctionDeclaration, NominalType, ProductDemand, Specialization, SpecializationArguments, SpecializedEffect, ValueType, child, name, node, owned_product_value, primitive_scalar, source_file, take_owned_place, unsupported_reason }
import super.super.super.types.nominal_types.{ annotation_nominal, signature_type }
import super.super.super.declaration.declaration_syntax.{ parameter_annotation }
import super.super.super.resolution.name_lookup.{ function_target, same_type_identity }
import super.super.super.resolution.intrinsics.macro_reference_scope
import super.super.super.resolution.intrinsics.operator_span
import super.super.applications.binary_product_key
import super.super.obligations.{ nominal_bound }
import super.super.super.checking.places.{ checked_fact, ungroup }
import super.super.super.checking.body_checking.expression
import super.super.super.checking.store_support.{ copy_payload_to_store_id }
import super.closure_captures.{ alias_capture, alias_capture_source, capture_data_type, closure_env_from_value }

fn consuming_type_params(read bytes: [u8], read parsed: Parsed, binder_id: NodeId): List<(List<u8>, SyntaxNode?)> throws CheckError {
    var result = List<(List<u8>, SyntaxNode?)>()
    let binder = node(parsed, binder_id)
    if binder.kind.is(NodeKind.GenericParameters) {
        for pos in binder.children.begin..binder.children.end {
            let param = node(parsed, parsed.children[pos as usize])
            if param.kind.is(NodeKind.GenericParameter) && param.children.end > param.children.begin {
                let pname = try name(bytes, parsed, node(parsed, child(parsed, param, 0u32)))
                let bnd = if param.children.end - param.children.begin >= 2u32 {
                    let second = node(parsed, child(parsed, param, 1u32))
                    if second.kind.is(NodeKind.Bounds) { present(second) } else { none }
                } else { none }
                result.push((take pname, bnd))
            }
        }
    } else if binder.kind.is(NodeKind.GenericParameter) && binder.children.end > binder.children.begin {
        let pname = try name(bytes, parsed, node(parsed, child(parsed, binder, 0u32)))
        let bnd = if binder.children.end - binder.children.begin >= 2u32 {
            let second = node(parsed, child(parsed, binder, 1u32))
            if second.kind.is(NodeKind.Bounds) { present(second) } else { none }
        } else { none }
        result.push((take pname, bnd))
    }
    result
}

fn consuming_find_callable_bound(read parsed: Parsed, bounds_opt: SyntaxNode?): SyntaxNode? {
    let present(bounds) = bounds_opt else { return none }
    for pos in bounds.children.begin..bounds.children.end {
        let item = node(parsed, parsed.children[pos as usize])
        if item.kind.is(NodeKind.TypeCallable) { return present(item) }
    }
    none
}

fn consuming_item_data_type<region r>(read context: Context<region r>, definition: interfaces.InterfaceId,
    instance_index: usize): DataType? {
    let table = read context.declarations[definition.module_index].interfaces
    let assoc_count = table.associated_count(definition.index)
    for ai in 0usize..assoc_count {
        if table.associated_name(definition.index, ai).as_slice() == b"Item" {
            if table.deferred_associated_type(instance_index, ai).is_none() &&
                table.deferred_associated_default(instance_index, ai).is_none() {
                let pt = table.associated_type(instance_index, ai)
                return match pt {
                    Pointee.Scalar(sc) => present(DataType.from_scalar(sc)),
                    Pointee.Product(p) => present(context.types.store.product_data(p)),
                    Pointee.Enumeration(e) => present(context.types.store.enumeration_data(e)),
                    Pointee.Store(tid) => present(DataType.Store(tid)),
                    _ => if let present(ti) = context.types.store.find_identity_named(pt) { present(DataType.Store(ti.id())) } else { none }
                }
            }
        }
    }
    none
}

internal fn consuming_scan_captures(read bytes: [u8], read parsed: Parsed, root: NodeId,
    mut closure_locals: Set<List<u8>>): (List<(List<u8>, NodeId)>, Set<List<u8>>) {
    var seen_captures = Set<List<u8>>()
    var written_captures = Set<List<u8>>()
    var capture_nodes = List<(List<u8>, NodeId)>()
    var pending = List<NodeId>()
    pending.push(root)
    while let present(current) = pending.pop() {
        let part = node(parsed, current)
        if part.kind.is(NodeKind.Binding) && part.children.end - part.children.begin >= 2u32 {
            let pat = node(parsed, child(parsed, part, 0u32))
            if pat.kind.is(NodeKind.Name) {
                match take capture name(bytes, parsed, pat) {
                    success(lname) => { let _ = closure_locals.insert(take lname) },
                    failure(_) => {}
                }
            }
            pending.push(child(parsed, part, 1u32))
            continue
        }
        if part.kind.is(NodeKind.For) && part.children.end - part.children.begin >= 3u32 {
            let pat = node(parsed, child(parsed, part, 0u32))
            if pat.kind.is(NodeKind.Name) {
                match take capture name(bytes, parsed, pat) {
                    success(lname) => { let _ = closure_locals.insert(take lname) },
                    failure(_) => {}
                }
            }
            pending.push(child(parsed, part, 2u32))
            pending.push(child(parsed, part, 1u32))
            continue
        }
        if part.kind.is(NodeKind.Assign) && part.children.end - part.children.begin >= 2u32 {
            var lhs = child(parsed, part, 0u32)
            loop {
                let place = node(parsed, lhs)
                if place.children.end == place.children.begin { break }
                if place.kind.is(NodeKind.Field) || place.kind.is(NodeKind.Index) || place.kind.is(NodeKind.Group) {
                    lhs = child(parsed, place, 0u32)
                } else if place.kind.is(NodeKind.Unary), let success(op) = capture operator_span(parsed, place),
                    read bytes[op.begin as usize..op.end as usize] == b"*" {
                    lhs = child(parsed, place, 0u32)
                } else { break }
            }
            if node(parsed, lhs).kind.is(NodeKind.Name),
                let success(wname) = take capture name(bytes, parsed, node(parsed, lhs)) {
                let _ = written_captures.insert(wname.as_slice().to_vec())
            }
        }
        if part.kind.is(NodeKind.Field) && part.children.end > part.children.begin {
            pending.push(child(parsed, part, 0u32))
            continue
        }
        if part.kind.is(NodeKind.Name), let success(cname) = take capture name(bytes, parsed, part) {
            if !closure_locals.contains(cname) && !seen_captures.contains(cname) {
                let _ = seen_captures.insert(cname.as_slice().to_vec())
                capture_nodes.push((cname.as_slice().to_vec(), current))
            }
            continue
        }
        var cpos = part.children.end
        while cpos > part.children.begin {
            cpos -= 1u32
            let child_node = parsed.children[cpos as usize]
            pending.push(child_node)
        }
    }
    (take capture_nodes, take written_captures)
}

internal fn specialize_consuming_method<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    declaration: NodeId, definition: interfaces.InterfaceId, instance_index: usize,
    self_type: ProductId, base: NodeId, temporary: bool, arguments: SyntaxNode,
    reachable: bool): ValueType? throws CheckError {
    match capture super.super.super.interface_solving.interface_defaults.specialize_consuming_method(context, mut body, id,
        declaration, definition, instance_index, self_type, base, temporary, arguments, reachable) {
        success(res) => { return res },
        failure(err) => {
            let is_feature = if let CheckPhase.Feature = err.phase { true } else { false }
            if !is_feature || body.product_demand.is_present() || body.closure_demand.is_present() {
                throw err
            }
        }
    }
    let source = context.source
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let owner = context.owner.module_index
    let def_source = source_file(context.sources, definition.module_index)
    let def_parsed = read def_source.syntax
    let def_bytes = def_source.bytes.as_slice()
    let member = node(def_parsed, declaration)
    let shape = try interfaces.method_shape(def_bytes, def_parsed, member)
    let present(binder_id) = shape.type_binder else { throw unsupported_reason(arguments.span, CheckReason.UnsupportedConsumingMethodShape) }
    let present(method_body) = shape.body else { throw unsupported_reason(arguments.span, CheckReason.UnsupportedConsumingMethodShape) }
    if shape.parameters.len() != 1usize { throw unsupported_reason(arguments.span, CheckReason.UnsupportedConsumingMethodShape) }
    if arguments.children.end - arguments.children.begin != 1u32 {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    let result_node = node(def_parsed, shape.result)
    if !result_node.kind.is(NodeKind.TypeApply) || result_node.children.end - result_node.children.begin != 2u32 {
        throw unsupported_reason(result_node.span, CheckReason.UnsupportedConsumingResult)
    }
    let def_mounts = read context.package_mounts[context.sources[definition.module_index].package_index]
    let present(NominalType.Product(origin)) = try annotation_nominal(context.sources, context.declarations,
        def_mounts, context.libraries, definition.module_index, node(def_parsed, child(def_parsed, result_node, 0u32))) else {
        throw unsupported_reason(result_node.span, CheckReason.UnsupportedConsumingResult)
    }
    let receiver_span = node(parsed, base).span
    if !owned_product_value(context.types.store, context.declarations, context.layouts, self_type) {
        throw unsupported_reason(receiver_span, CheckReason.UnsupportedConsumingReceiver)
    }
    let tparams = try consuming_type_params(def_bytes, def_parsed, binder_id)
    if tparams.is_empty() || tparams.len() > 2usize { throw unsupported_reason(arguments.span, CheckReason.UnsupportedConsumingMethodShape) }
    let argument = child(parsed, arguments, 0u32)
    let span = node(parsed, argument).span
    let last_idx = tparams.len() - 1usize
    let callable_bound = consuming_find_callable_bound(def_parsed, tparams[last_idx].1)

    if callable_bound.is_none() {
        // Non-callable generic consuming method (e.g., chain<U: Iterator>(take other: U): Chained<Self, U>)
        if tparams.len() != 1usize { throw unsupported_reason(span, CheckReason.UnsupportedConsumingBound) }
        let present(bounds) = tparams[0usize].1 else { throw unsupported_reason(span, CheckReason.UnsupportedConsumingBound) }
        if bounds.children.end - bounds.children.begin != 1u32 { throw unsupported_reason(span, CheckReason.UnsupportedConsumingBound) }
        let contract = try nominal_bound(context.sources, context.declarations, def_mounts, context.libraries,
            definition.module_index, node(def_parsed, child(def_parsed, bounds, 0u32)))
        if !temporary && (try take_owned_place(context, mut body, base, base, reachable, true)).is_none() {
            throw CheckError(CheckPhase.Ownership, receiver_span, "cannot move out of a viewed place")
        }
        let actual = try expression(context, mut body, argument, reachable)
        if actual.is_none() { return none }
        let present(ValueType.Product(other_type)) = actual else { throw unsupported_reason(span, CheckReason.UnsupportedConsumingArgument) }
        if !owned_product_value(context.types.store, context.declarations, context.layouts, other_type) { throw unsupported_reason(span, CheckReason.UnsupportedConsumingArgument) }
        let _ = try context.declarations[contract.module_index].interfaces.read_instance(contract.index, other_type, span)
        let key = binary_product_key(origin, Pointee.Product(self_type), Pointee.Product(other_type))
        let present(product) = context.declarations[origin.module_index].binary_product_instances.get(key) else {
            body.product_demand = present(ProductDemand.Binary(BinaryProductDemand(origin, self_type, other_type, span)))
            throw unsupported_reason(span, CheckReason.UnsupportedGenericApplication)
        }
        if !owned_product_value(context.types.store, context.declarations, context.layouts, *product) { throw unsupported_reason(span, CheckReason.UnsupportedConsumingResult) }
        body.specializations.push(Specialization(id, FunctionDeclaration(definition.module_index, declaration.index as usize),
            SpecializationArguments.ConsumingMethod(method_body, self_type, other_type, *product, definition, instance_index,
                take shape.locals), if temporary { SpecializedEffect.ConsumingReceiver } else { SpecializedEffect.Plain }))
        return present(ValueType.Product(*product))
    }

    // Callable generic consuming method (e.g., map<B, F>, filter<F>, take_while<F>, skip_while<F>, inspect<F>, filter_map<B, F>, map_while<B, F>)
    if !temporary && (try take_owned_place(context, mut body, base, base, reachable, true)).is_none() {
        throw CheckError(CheckPhase.Ownership, receiver_span, "cannot move out of a viewed place")
    }
    let argument_node = ungroup(parsed, argument)
    // The literal owns the environment key; the alias constructs it at the call site.
    let alias_closure = if node(parsed, argument_node).kind.is(NodeKind.Name),
        let success(spelling) = capture name(bytes, parsed, node(parsed, argument_node)),
        let present(found) = context.resolve(body, spelling),
        let present(ValueType.Closure(literal)) = found.scalar {
        if let present(fact) = checked_fact(body, literal),
            let present(Binding.Closure(true, _, _)) = fact.binding, !found.writable {
            throw CheckError(CheckPhase.Ownership, node(parsed, argument_node).span, "mut view requires a mutable place")
        }
        present(literal)
    } else { none }
    let operand = if let present(literal) = alias_closure { literal } else { argument_node }
    let item = node(parsed, operand)
    let present(cb_node) = callable_bound else { throw unsupported_reason(span, CheckReason.UnsupportedConsumingBound) }
    var other_type_opt: ProductId? = none
    var cb_result_dt_opt: DataType? = none

    if item.kind.is(NodeKind.Closure) {
        let arity = item.children.end - item.children.begin
        if arity < 2u32 || arity > 5u32 { throw unsupported_reason(item.span, CheckReason.UnsupportedConsumingClosure) }
        let has_mode = node(parsed, child(parsed, item, 0u32)).kind.is(NodeKind.Modifier)
        let offset = has_mode as u32
        var mode_taking = false
        if has_mode {
            let mode = node(parsed, child(parsed, item, 0u32)).span
            if read bytes[mode.begin as usize..mode.end as usize] == b"take" { mode_taking = true }
        }
        let parameters = node(parsed, child(parsed, item, offset))
        if !parameters.kind.is(NodeKind.Parameters) { throw unsupported_reason(item.span, CheckReason.UnsupportedConsumingClosure) }
        let root_pos = arity - 1u32
        let root = child(parsed, item, root_pos)
        if !node(parsed, root).kind.is(NodeKind.Block) { throw unsupported_reason(item.span, CheckReason.UnsupportedConsumingClosure) }
        let pcount = (parameters.children.end - parameters.children.begin) as usize
        var closure_locals = Set<List<u8>>()
        var param_names = List<List<u8>>()
        var param_types = List<DataType>()
        let item_dt_opt = consuming_item_data_type(context, definition, instance_index)
        for pos in 0usize..pcount {
            let pnode = node(parsed, child(parsed, parameters, pos as u32))
            let pname = if pnode.children.end > pnode.children.begin {
                match take capture name(bytes, parsed, node(parsed, child(parsed, pnode, 0u32))) {
                    success(pn) => {
                        let _ = closure_locals.insert(pn.as_slice().to_vec())
                        pn
                    },
                    failure(_) => List<u8>()
                }
            } else { List<u8>() }
            param_names.push(take pname)
            let pty = if pnode.children.end - pnode.children.begin == 2u32 {
                let p_ann = node(parsed, child(parsed, pnode, 1u32))
                let base_data = try signature_type(context.types.store, context.sources, context.declarations,
                    context.layouts, context.mounts, context.libraries, owner, p_ann, true, false, false, true)
                if let present(op) = pnode.operation {
                    let osp = parsed.tokens[op as usize].span
                    let mode_b = read bytes[osp.begin as usize..osp.end as usize]
                    let acc_opt: PointerAccess? = if mode_b == b"mut" { present(PointerAccess.Mut) }
                        else if mode_b == b"read" { present(PointerAccess.Read) } else { none }
                    if let present(acc) = acc_opt {
                        if let present(sc) = base_data.scalar() { context.types.store.place(Pointee.Scalar(sc), acc) }
                        else if let present(p) = context.types.store.product_of(base_data) { context.types.store.place(Pointee.Product(p), acc) }
                        else if let present(e) = context.types.store.enumeration_of(base_data) { context.types.store.place(Pointee.Enumeration(e), acc) }
                        else if let present(a) = context.types.store.array_of(base_data) { context.types.store.place(Pointee.Array(a), acc) }
                        else { base_data }
                    } else { base_data }
                } else { base_data }
            } else if let present(idt) = item_dt_opt {
                if let present(op) = pnode.operation {
                    let osp = parsed.tokens[op as usize].span
                    let mode_b = read bytes[osp.begin as usize..osp.end as usize]
                    let acc_opt: PointerAccess? = if mode_b == b"mut" { present(PointerAccess.Mut) }
                        else if mode_b == b"read" { present(PointerAccess.Read) } else { none }
                    if let present(acc) = acc_opt {
                        if let present(sc) = idt.scalar() { context.types.store.place(Pointee.Scalar(sc), acc) }
                        else if let present(p) = context.types.store.product_of(idt) { context.types.store.place(Pointee.Product(p), acc) }
                        else if let present(e) = context.types.store.enumeration_of(idt) { context.types.store.place(Pointee.Enumeration(e), acc) }
                        else if let present(a) = context.types.store.array_of(idt) { context.types.store.place(Pointee.Array(a), acc) }
                        else { idt }
                    } else { idt }
                } else { idt }
            } else { throw unsupported_reason(pnode.span, CheckReason.UnsupportedConsumingClosure) }
            param_types.push(pty)
        }
        let (scanned, written_captures) = consuming_scan_captures(bytes, parsed, root, take closure_locals)
        var capture_nodes = List<(List<u8>, NodeId)>()
        for ci in 0usize..scanned.len() {
            let spelling = read scanned[ci].0
            let cap_node = scanned[ci].1
            // A local alias's body facts identify its original bindings, not names shadowed at the call.
            if alias_closure.is_none() || alias_capture_source(body, cap_node).is_present() {
                capture_nodes.push((spelling.as_slice().to_vec(), cap_node))
            }
        }
        if let present(env_entry) = context.declarations[owner].closure_envs.get((context.owner.index, operand.index)) {
            let env_id = env_entry.0
            let invoke_fn = env_entry.1
            for ci in 0usize..capture_nodes.len() {
                let cap_name = read capture_nodes[ci].0
                let cap_node = capture_nodes[ci].1
                let (is_param, src_slot, cap_scalar) = if alias_closure.is_present() {
                    let present((parameter, slot, scalar, _)) = alias_capture(context, body, cap_name, cap_node, mode_taking) else {
                        throw unsupported_reason(node(parsed, argument_node).span, CheckReason.UnsupportedGenericClosureCapture)
                    }
                    (parameter, slot, scalar)
                } else {
                    let present(captured) = context.resolve(body, cap_name) else { continue }
                    let (parameter, slot) = match captured.binding {
                        Binding.Local(idx) | Binding.MutableAlias(idx) => (false, idx),
                        Binding.Parameter(idx) => (true, idx),
                        _ => { continue }
                    }
                    (parameter, slot, captured.scalar)
                }
                let is_owned = context.owns_value(cap_scalar)
                let moved = mode_taking && is_owned
                if moved && alias_closure.is_present() {
                    let _ = body.taken_places.insert((is_param, src_slot + 0usize))
                } else if moved {
                    let _ = try take_owned_place(context, mut body, cap_node, cap_node, true, true)
                } else if !mode_taking && (is_owned || written_captures.contains(cap_name)) {
                    if is_param { let _ = body.addressed_parameters.insert(src_slot + 0usize) }
                    else { let _ = body.addressed_locals.insert(src_slot + 0usize) }
                }
                body.captures.push(ClosureCapture(argument_node, is_param, src_slot, ci, moved))
            }
            body.record(argument_node, Fact(present(ValueType.Product(env_id)), present(Binding.ClosureConstruct(env_id)), none))
            if argument.index != argument_node.index {
                body.record(argument, Fact(present(ValueType.Product(env_id)), present(Binding.ClosureConstruct(env_id)), none))
            }
            other_type_opt = present(env_id)
            cb_result_dt_opt = present(context.declarations[invoke_fn.module_index].functions[invoke_fn.index].result)
        } else {
            var capture_specs = List<ClosureCaptureSpec>()
            for ci in 0usize..capture_nodes.len() {
                let cap_name = read capture_nodes[ci].0
                let cap_node = capture_nodes[ci].1
                let (cap_scalar, cap_writable) = if alias_closure.is_present() {
                    let present((_, _, scalar, writable)) = alias_capture(context, body, cap_name, cap_node, mode_taking) else {
                        throw unsupported_reason(node(parsed, argument_node).span, CheckReason.UnsupportedGenericClosureCapture)
                    }
                    (scalar, writable)
                } else {
                    let present(captured) = context.resolve(body, cap_name) else { continue }
                    (captured.scalar, captured.writable)
                }
                let present(val) = cap_scalar else { throw unsupported_reason(node(parsed, cap_node).span, CheckReason.UnsupportedConsumingClosure) }
                let present(base_dt) = capture_data_type(context, mut body, val) else { throw unsupported_reason(node(parsed, cap_node).span, CheckReason.UnsupportedConsumingClosure) }
                let is_owned = context.owns_value(cap_scalar)
                let is_written = written_captures.contains(cap_name)
                let cap_dt = if !mode_taking && (is_owned || is_written) && !context.types.store.is_place(base_dt) {
                    let acc = if is_written || (cap_writable && context.types.store.enumeration_of(base_dt).is_none()) { PointerAccess.Mut } else { PointerAccess.Read }
                    if let present(sc) = base_dt.scalar() { context.types.store.place(Pointee.Scalar(sc), acc) }
                    else if let present(p) = context.types.store.product_of(base_dt) { context.types.store.place(Pointee.Product(p), acc) }
                    else if let present(e) = context.types.store.enumeration_of(base_dt) { context.types.store.place(Pointee.Enumeration(e), acc) }
                    else if let present(a) = context.types.store.array_of(base_dt) { context.types.store.place(Pointee.Array(a), acc) }
                    else { base_dt }
                } else { base_dt }
                capture_specs.push(ClosureCaptureSpec(cap_name.as_slice().to_vec(), cap_dt, cap_writable || mode_taking))
            }
            let res_dt = if root_pos >= offset + 2u32 {
                let ann_id = child(parsed, item, offset + 1u32)
                let ann = node(parsed, ann_id)
                if ann.kind.is(NodeKind.TypeApply) &&
                    context.declarations[owner].product_applications.get(ann.span.begin).is_none() {
                    body.product_demand = present(ProductDemand.GenericApplyProduct(owner, ann_id, ann.span))
                    throw unsupported_reason(ann.span, CheckReason.UnsupportedGenericApplication)
                }
                try signature_type(context.types.store, context.sources, context.declarations, context.layouts, context.mounts,
                    context.libraries, owner, ann, true, true, false, true)
            } else if cb_node.children.end - cb_node.children.begin >= 2u32 {
                let cb_ret = node(def_parsed, child(def_parsed, cb_node, 1u32))
                if cb_ret.kind.is(NodeKind.TypeName),
                    let present(sc) = primitive_scalar(read def_bytes[cb_ret.span.begin as usize..cb_ret.span.end as usize]) {
                    DataType.from_scalar(sc)
                } else { DataType.from_scalar(Scalar.Unit) }
            } else { DataType.from_scalar(Scalar.Unit) }
            body.closure_demand = present(ClosureDemand(operand, root, res_dt, none, take capture_specs,
                take param_names, take param_types, true, mode_taking))
            throw unsupported_reason(item.span, CheckReason.UnsupportedConsumingClosure)
        }
    } else if item.kind.is(NodeKind.Name),
        let success(spelling) = capture name(bytes, parsed, item),
        context.resolve(body, spelling).is_none() {
        if let present(env_entry) = context.declarations[owner].closure_envs.get((context.owner.index, operand.index)) {
            let env_id = env_entry.0
            let invoke_fn = env_entry.1
            body.record(operand, Fact(present(ValueType.Product(env_id)), present(Binding.ClosureConstruct(env_id)), none))
            if argument.index != operand.index {
                body.record(argument, Fact(present(ValueType.Product(env_id)), present(Binding.ClosureConstruct(env_id)), none))
            }
            other_type_opt = present(env_id)
            cb_result_dt_opt = present(context.declarations[invoke_fn.module_index].functions[invoke_fn.index].result)
        } else {
            let scope = if let present(ms) = macro_reference_scope(context.source, item.span.begin) { ms } else { owner }
            let fn_decl = try function_target(context, scope, spelling, item.span)
            if fn_decl.module_index != owner { throw unsupported_reason(item.span, CheckReason.UnsupportedConsumingFunctionReference) }
            let target_hdr = read context.declarations[owner].function_headers[fn_decl.index]
            var param_names = List<List<u8>>()
            var param_types = List<DataType>()
            let res_dt = if let present(fn_idx) = context.declarations[owner].definition_ids[fn_decl.index] {
                let target_fn = read context.declarations[owner].functions[fn_idx]
                for pi in 0usize..target_hdr.parameters.len() {
                    let pnode = node(parsed, target_hdr.parameters[pi])
                    let pname = try name(bytes, parsed, node(parsed, child(parsed, pnode, 0u32)))
                    param_names.push(take pname)
                }
                for pty in target_fn.parameters.as_slice() { param_types.push(pty) }
                target_fn.result
            } else {
                for pi in 0usize..target_hdr.parameters.len() {
                    let pnode = node(parsed, target_hdr.parameters[pi])
                    let pname = try name(bytes, parsed, node(parsed, child(parsed, pnode, 0u32)))
                    param_names.push(take pname)
                    let p_ann = node(parsed, child(parsed, pnode, parameter_annotation(parsed, pnode)))
                    let base_data = try signature_type(context.types.store, context.sources, context.declarations,
                        context.layouts, context.mounts, context.libraries, owner, p_ann, true, false, false, true)
                    let pty = if let present(op) = pnode.operation {
                        let osp = parsed.tokens[op as usize].span
                        let mode_b = read bytes[osp.begin as usize..osp.end as usize]
                        let acc_opt: PointerAccess? = if mode_b == b"mut" { present(PointerAccess.Mut) }
                            else if mode_b == b"read" { present(PointerAccess.Read) } else { none }
                        if let present(acc) = acc_opt {
                            if let present(sc) = base_data.scalar() { context.types.store.place(Pointee.Scalar(sc), acc) }
                            else if let present(p) = context.types.store.product_of(base_data) { context.types.store.place(Pointee.Product(p), acc) }
                            else if let present(e) = context.types.store.enumeration_of(base_data) { context.types.store.place(Pointee.Enumeration(e), acc) }
                            else if let present(a) = context.types.store.array_of(base_data) { context.types.store.place(Pointee.Array(a), acc) }
                            else { base_data }
                        } else { base_data }
                    } else { base_data }
                    param_types.push(pty)
                }
                let res_node = node(parsed, target_hdr.result)
                if !res_node.kind.is(NodeKind.Block) {
                    try signature_type(context.types.store, context.sources, context.declarations, context.layouts,
                        context.mounts, context.libraries, owner, res_node, true, true, false, true)
                } else { DataType.from_scalar(Scalar.Unit) }
            }
            body.closure_demand = present(ClosureDemand(operand, target_hdr.body, res_dt, none,
                List<ClosureCaptureSpec>(), take param_names, take param_types, true, false))
            throw unsupported_reason(item.span, CheckReason.UnsupportedConsumingClosure)
        }
    } else {
        let actual = try expression(context, mut body, argument, reachable)
        if actual.is_none() { return none }
        let present((env_id, invoke_fn)) = closure_env_from_value(context, actual) else { throw unsupported_reason(span, CheckReason.UnsupportedConsumingArgument) }
        other_type_opt = present(env_id)
        cb_result_dt_opt = present(context.declarations[invoke_fn.module_index].functions[invoke_fn.index].result)
    }

    let present(other_type) = other_type_opt else { throw unsupported_reason(span, CheckReason.UnsupportedConsumingArgument) }
    let present(cb_result_dt) = cb_result_dt_opt else { throw unsupported_reason(span, CheckReason.UnsupportedConsumingResult) }
    let self_ti = TypeIdentity.Store(context.types.store.product_data(self_type).id())
    let other_ti = TypeIdentity.Store(context.types.store.product_data(other_type).id())
    let b_ti_opt: TypeIdentity? = if tparams.len() == 2usize {
        let unwrap_opt = if cb_node.children.end - cb_node.children.begin >= 2u32 {
            node(def_parsed, child(def_parsed, cb_node, 1u32)).kind.is(NodeKind.TypeOptional)
        } else { false }
        if unwrap_opt, let present(cp) = context.types.store.optional_payload_of(cb_result_dt) {
            if let present(cp_tid) = copy_payload_to_store_id(context.types.store, cp) {
                present(TypeIdentity.Store(cp_tid))
            } else { none }
        } else {
            present(TypeIdentity.Store(cb_result_dt.id()))
        }
    } else { none }

    let res_args = node(def_parsed, child(def_parsed, result_node, 1u32))
    var wanted = List<TypeIdentity>()
    for ai in res_args.children.begin..res_args.children.end {
        let targ = node(def_parsed, def_parsed.children[ai as usize])
        if targ.kind.is(NodeKind.TypeRegionArgument) { continue }
        let inner = if targ.kind.is(NodeKind.TypeArgument) && targ.children.end - targ.children.begin == 1u32 {
            node(def_parsed, child(def_parsed, targ, 0u32))
        } else { targ }
        let sp = read def_bytes[inner.span.begin as usize..inner.span.end as usize]
        if sp == b"Self" { wanted.push(TypeIdentity.Store(context.types.store.product_data(self_type).id())) }
        else if sp == tparams[last_idx].0.as_slice() { wanted.push(TypeIdentity.Store(context.types.store.product_data(other_type).id())) }
        else if tparams.len() == 2usize && sp == tparams[0usize].0.as_slice(), let present(bti) = b_ti_opt {
            wanted.push(TypeIdentity.Store(bti.id()))
        } else { throw unsupported_reason(inner.span, CheckReason.UnsupportedConsumingResult) }
    }

    var found_prod: ProductId? = none
    let candidates = read context.declarations[origin.module_index].products
    for ci in 0usize..candidates.len() {
        if let present(app) = candidates[ci].application.as_view(),
            app.origin.is(origin) && app.arguments.len() == wanted.len() {
            var eq = true
            for pi in 0usize..wanted.len() {
                if !same_type_identity(app.arguments[pi], wanted[pi]) { eq = false; break }
            }
            if eq { found_prod = present(ProductId(origin.module_index, ci)); break }
        }
    }
    let present(result_prod) = found_prod else {
        body.product_demand = present(ProductDemand.MultiGeneric(owner, origin, take wanted, span))
        throw unsupported_reason(span, CheckReason.UnsupportedGenericApplication)
    }
    if !owned_product_value(context.types.store, context.declarations, context.layouts, result_prod) {
        throw unsupported_reason(span, CheckReason.UnsupportedConsumingResult)
    }
    body.specializations.push(Specialization(id, FunctionDeclaration(definition.module_index, declaration.index as usize),
        SpecializationArguments.ConsumingMethod(method_body, self_type, other_type, result_prod, definition, instance_index,
            take shape.locals), if temporary { SpecializedEffect.ConsumingReceiver } else { SpecializedEffect.Plain }))
    present(ValueType.Product(result_prod))
}
