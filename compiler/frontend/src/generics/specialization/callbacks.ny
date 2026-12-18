import alloc.hash_map.{ Set }
import alloc.vec.{ List }
import nylon_syntax.{ NodeId, NodeKind }
import nylon_types.{ DataType, Pointee, PointerAccess, ProductId, Scalar }
import nylon_types.TypeIdentity
import super.super.super.{ Binding, Body, CallbackBound, CallbackOutput, CheckError, CheckPhase, CheckReason, ClosureCapture, ClosureCaptureSpec, ClosureDemand, Context, Fact, FunctionDeclaration, FunctionId, GenericArgument, ProductDemand, ValueType, child, name, node, primitive_scalar, source_file, take_owned_place, unsupported_reason }
import super.super.super.types.nominal_types.{ signature_type }
import super.super.generic_bodies.body_helpers.{ require_call_safety }
import super.super.super.resolution.name_lookup.{ function_target }
import super.super.super.resolution.intrinsics.macro_reference_scope
import super.super.super.resolution.intrinsics.operator_span
import super.super.super.checking.places.{ checked_fact, ungroup }
import super.super.super.checking.body_checking.expression
import super.{ DirectCallbackTarget }
import super.closure_captures.{ alias_capture, alias_capture_source, capture_data_type, closure_env_from_value, resolve_deferred_callback_output }
import super.type_helpers.{ generic_value_argument }

pub parent fn direct_callback_argument<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    declaration: FunctionDeclaration, bound: CallbackBound, read inferred: List<GenericArgument?>): DirectCallbackTarget throws CheckError {
    let decl_module = declaration.module_index
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let argument_node = ungroup(parsed, id)
    // A local closure passed by name (`let reader = fn(x: i32): i32 { value + x }`, `apply(reader, 1)`):
    // its literal supplies the callback with the captures it resolved where it was defined, and its
    // environment is built at the argument.
    let alias_closure: NodeId? = if node(parsed, argument_node).kind.is(NodeKind.Name),
        let success(alias_name) = take capture name(bytes, parsed, node(parsed, argument_node)),
        let present(found) = context.resolve(body, alias_name),
        let present(ValueType.Closure(literal)) = found.scalar {
        if let present(literal_fact) = checked_fact(body, literal),
            let present(Binding.Closure(true, _, _)) = literal_fact.binding, !found.writable {
            throw CheckError(CheckPhase.Ownership, node(parsed, argument_node).span, "mut view requires a mutable place")
        }
        present(literal)
    } else { none }
    let operand = if let present(literal) = alias_closure { literal } else { argument_node }
    let item = node(parsed, operand)
    let owner = context.owner.module_index
    let taking = bound.taking
    let bound_inputs = node(source_file(context.sources, decl_module).syntax, bound.inputs)
    let expected_arity = (bound_inputs.children.end - bound_inputs.children.begin) as usize
    if item.kind.is(NodeKind.Closure) {
        let arity = item.children.end - item.children.begin
        if arity < 2u32 || arity > 5u32 { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericClosureShape) }
        let has_mode = node(parsed, child(parsed, item, 0u32)).kind.is(NodeKind.Modifier)
        let offset = has_mode as u32
        let mode_taking = taking
        var owned_capture_refused = false
        // Only an explicit `take fn` closure owns its captures; satisfying a `take fn`
        // bound alone consumes the environment, whose plain captures stay views.
        var capture_taking = false
        if has_mode {
            let mode = node(parsed, child(parsed, item, 0u32)).span
            let mode_sp = read bytes[mode.begin as usize..mode.end as usize]
            // An owned-capture closure stays repeatedly callable when the bound does not consume
            // it, as long as no capture is an owned value its body could consume (checked below).
            if mode_sp == b"take" { capture_taking = true }
            if mode_sp == b"take" && !taking { owned_capture_refused = true }
            if mode_sp != b"take" && mode_sp != b"mut" && mode_sp != b"read" && mode_sp != b"unsafe" {
                throw unsupported_reason(mode, CheckReason.UnsupportedGenericClosureMode)
            }
        }
        let parameters = node(parsed, child(parsed, item, offset))
        if !parameters.kind.is(NodeKind.Parameters) {
            throw unsupported_reason(item.span, CheckReason.UnsupportedGenericClosureShape)
        }
        if (parameters.children.end - parameters.children.begin) as usize != expected_arity {
            throw CheckError(CheckPhase.Type, parameters.span, "callable parameter count does not match its bound")
        }
        let root_pos = arity - 1u32
        let root = child(parsed, item, root_pos).index
        if !node(parsed, NodeId(root)).kind.is(NodeKind.Block) { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericClosureShape) }
        var closure_locals = Set<List<u8>>()
        var param_names = List<List<u8>>()
        var param_types = List<DataType>()
        let decl_src = source_file(context.sources, decl_module)
        let decl_mounts = read context.package_mounts[context.sources[decl_module].package_index]
        for pos in 0usize..expected_arity {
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
                let sub_data: DataType? = if p_ann.kind.is(NodeKind.TypeName) && p_ann.children.end - p_ann.children.begin == 1u32,
                    let present(subs) = context.declarations[owner].member_substitutions.get(context.owner.index),
                    let success(sp) = capture name(bytes, parsed, node(parsed, child(parsed, p_ann, 0u32))),
                    let present(ident) = subs.get(sp) {
                    present(DataType.Store(ident.id()))
                } else { none }
                let base_data = if let present(sd) = sub_data { sd } else {
                    try signature_type(context.types.store, context.sources, context.declarations, context.layouts, context.mounts,
                        context.libraries, owner, p_ann, true, false, false, true)
                }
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
            } else {
                let bound_p = node(decl_src.syntax, child(decl_src.syntax, bound_inputs, pos as u32))
                try signature_type(context.types.store, context.sources, context.declarations, context.layouts, decl_mounts,
                    context.libraries, decl_module, bound_p, true, false, false, true)
            }
            param_types.push(pty)
        }
        var seen_captures = Set<List<u8>>()
        var written_captures = Set<List<u8>>()
        var capture_nodes = List<(List<u8>, NodeId)>()
        var pending = List<NodeId>()
        pending.push(NodeId(root))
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
            if part.kind.is(NodeKind.Field) && part.children.end - part.children.begin >= 1u32 {
                pending.push(child(parsed, part, 0u32))
                continue
            }
            if part.kind.is(NodeKind.Name),
                let success(spelling) = take capture name(bytes, parsed, part),
                !closure_locals.contains(spelling),
                !seen_captures.contains(spelling) {
                // A local closure's body names what it captured by the bindings recorded where it
                // was defined; a literal's by what its names resolve to here.
                let captured_here = if alias_closure.is_present() { alias_capture_source(body, current).is_present() }
                    else { context.resolve(body, spelling).is_present() }
                if captured_here {
                    let _ = seen_captures.insert(spelling.as_slice().to_vec())
                    capture_nodes.push((spelling.as_slice().to_vec(), current))
                }
            }
            var cpos = part.children.end
            while cpos > part.children.begin {
                cpos -= 1u32
                let next_node = parsed.children[cpos as usize]
                pending.push(next_node)
            }
        }
        if let present(env_entry) = context.declarations[owner].closure_envs.get((context.owner.index, operand.index)) {
            let env_id = env_entry.0
            let invoke_fn = env_entry.1
            if alias_closure.is_present() {
                // One local closure can be passed under several bounds; the environment built for
                // the first must be passed the way this bound takes it.
                let invoke = read context.declarations[invoke_fn.module_index].functions[invoke_fn.index]
                let by_value = invoke.parameters.is_empty() || !context.types.store.is_place(invoke.parameters[0usize])
                let copyable = context.layouts[env_id.module_index][env_id.index].value_eligible
                if (taking && !by_value) || (!taking && by_value && !copyable) { throw unsupported_reason(node(parsed, argument_node).span, CheckReason.UnsupportedGenericClosureEnvironment) }
            }
            for ci in 0usize..capture_nodes.len() {
                let cap_name = read capture_nodes[ci].0
                let cap_node = capture_nodes[ci].1
                let (is_param, src_slot, cap_scalar) = if alias_closure.is_present() {
                    let present((alias_param, alias_slot, alias_scalar, _)) = alias_capture(context, body, cap_name, cap_node, capture_taking) else {
                        throw unsupported_reason(node(parsed, argument_node).span, CheckReason.UnsupportedGenericClosureCapture)
                    }
                    (alias_param, alias_slot, alias_scalar)
                } else {
                    let present(captured) = context.resolve(body, cap_name) else { continue }
                    match captured.binding {
                        Binding.Local(idx) | Binding.MutableAlias(idx) => (false, idx, captured.scalar),
                        Binding.Parameter(idx) => (true, idx, captured.scalar),
                        _ => { continue }
                    }
                }
                let is_owned = context.owns_value(cap_scalar)
                if owned_capture_refused && is_owned {
                    throw CheckError(CheckPhase.Type, item.span, "callable does not satisfy its declared invocation mode")
                }
                let moved = capture_taking && is_owned
                if moved && alias_closure.is_present() {
                    // A `take fn` local closure moved its captures into its own locals where it was
                    // defined; passing it moves them on into the environment.
                    let _ = body.taken_places.insert((is_param, src_slot + 0usize))
                } else if moved {
                    let _ = try take_owned_place(context, mut body, cap_node, cap_node, true, true)
                } else if !capture_taking && (is_owned || written_captures.contains(cap_name)) {
                    if is_param { let _ = body.addressed_parameters.insert(src_slot + 0usize) }
                    else { let _ = body.addressed_locals.insert(src_slot + 0usize) }
                }
                body.captures.push(ClosureCapture(argument_node, is_param, src_slot, ci, moved))
            }
            body.record(argument_node, Fact(present(ValueType.Product(env_id)), present(Binding.ClosureConstruct(env_id)), none))
            if id.index != argument_node.index {
                body.record(id, Fact(present(ValueType.Product(env_id)), present(Binding.ClosureConstruct(env_id)), none))
            }
            return DirectCallbackTarget.ClosureEnv(env_id, invoke_fn, true)
        }
        var capture_specs = List<ClosureCaptureSpec>()
        for ci in 0usize..capture_nodes.len() {
            let cap_name = read capture_nodes[ci].0
            let cap_node = capture_nodes[ci].1
            let (cap_scalar, cap_source_writable) = if alias_closure.is_present() {
                let present((_, _, alias_scalar, alias_writable)) = alias_capture(context, body, cap_name, cap_node, capture_taking) else {
                    throw unsupported_reason(node(parsed, argument_node).span, CheckReason.UnsupportedGenericClosureCapture)
                }
                (alias_scalar, alias_writable)
            } else {
                let present(captured) = context.resolve(body, cap_name) else { continue }
                (captured.scalar, captured.writable)
            }
            let present(val) = cap_scalar else { throw unsupported_reason(node(parsed, cap_node).span, CheckReason.UnsupportedGenericClosureCapture) }
            let present(base_dt) = capture_data_type(context, mut body, val) else { throw unsupported_reason(node(parsed, cap_node).span, CheckReason.UnsupportedGenericClosureCapture) }
            let is_owned = context.owns_value(cap_scalar)
            if owned_capture_refused && is_owned {
                throw CheckError(CheckPhase.Type, item.span, "callable does not satisfy its declared invocation mode")
            }
            let is_written = written_captures.contains(cap_name)
            // A view capture becomes a place unless it already is one (`as_place` maps a value to
            // its place type, so it cannot tell). A writable binding is captured exclusively: the
            // body may mutate it through a method or `mut` argument, not only by assignment.
            let cap_dt = if !capture_taking && (is_owned || is_written) && !context.types.store.is_place(base_dt) {
                let acc = if is_written || (cap_source_writable && context.types.store.enumeration_of(base_dt).is_none()) { PointerAccess.Mut } else { PointerAccess.Read }
                if let present(sc) = base_dt.scalar() { context.types.store.place(Pointee.Scalar(sc), acc) }
                else if let present(p) = context.types.store.product_of(base_dt) { context.types.store.place(Pointee.Product(p), acc) }
                else if let present(e) = context.types.store.enumeration_of(base_dt) { context.types.store.place(Pointee.Enumeration(e), acc) }
                else if let present(a) = context.types.store.array_of(base_dt) { context.types.store.place(Pointee.Array(a), acc) }
                else { base_dt }
            } else { base_dt }
            let cap_writable = cap_source_writable || capture_taking
            capture_specs.push(ClosureCaptureSpec(cap_name.as_slice().to_vec(), cap_dt, cap_writable))
        }
        let result = if root_pos >= offset + 2u32 {
            let annotation_id = child(parsed, item, offset + 1u32)
            let annotation = node(parsed, annotation_id)
            if annotation.kind.is(NodeKind.TypeApply) &&
                context.declarations[owner].product_applications.get(annotation.span.begin).is_none() {
                body.product_demand = present(ProductDemand.GenericApplyProduct(owner, annotation_id, annotation.span))
                throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericProductDemand)
            }
            let sub_res: DataType? = if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32,
                let present(subs) = context.declarations[owner].member_substitutions.get(context.owner.index),
                let success(sp) = capture name(bytes, parsed, node(parsed, child(parsed, annotation, 0u32))),
                let present(ident) = subs.get(sp) {
                present(DataType.Store(ident.id()))
            } else { none }
            if let present(sr) = sub_res { sr } else {
                try signature_type(context.types.store, context.sources, context.declarations, context.layouts, context.mounts,
                    context.libraries, owner, annotation, true, true, false, true)
            }
        } else {
            match bound.output {
                CallbackOutput.Scalar(sc) => DataType.from_scalar(sc),
                CallbackOutput.Parameter(out_slot) => {
                    if let present(arg) = inferred[out_slot], let present(dt) = generic_value_argument(context.types.store, arg) { dt }
                    else { DataType.from_scalar(Scalar.Unit) }
                },
                CallbackOutput.Deferred(out_id) => {
                    try resolve_deferred_callback_output(context, declaration, out_id)
                }
            }
        }
        body.closure_demand = present(ClosureDemand(operand, NodeId(root), result, none, take capture_specs, take param_names, take param_types, true, mode_taking))
        throw unsupported_reason(item.span, CheckReason.UnsupportedGenericClosureDemand)
    }
    if item.kind.is(NodeKind.Name) {
        let spelling = try name(bytes, parsed, item)
        if context.resolve(body, spelling).is_none() {
            let scope = macro_reference_scope(context.source, item.span.begin).or(owner)
            let declaration = try function_target(context, scope, spelling, item.span)
            let functions = read context.declarations[declaration.module_index]
            let present(index) = functions.definition_ids[declaration.index] else { throw unsupported_reason(item.span, CheckReason.UnsupportedGenericCallbackTarget) }
            let target = read functions.functions[index]
            if target.parameters.len() != expected_arity {
                throw CheckError(CheckPhase.Type, item.span, "callable parameter count does not match its bound")
            }
            try require_call_safety(target.unsafe_call, body.unsafe_context, item.span)
            if target.c_symbol.is_present() || target.track_caller {
                throw unsupported_reason(item.span, CheckReason.UnsupportedGenericCallbackTarget)
            }
            return DirectCallbackTarget.Direct(FunctionId(declaration.module_index, index))
        }
    }
    let actual = try expression(context, mut body, id, true, false, false, none, false, false, true)
    if let present((env_id, invoke_fn)) = closure_env_from_value(context, actual) {
        let target = read context.declarations[invoke_fn.module_index].functions[invoke_fn.index]
        if target.parameters.len() != expected_arity + 1usize {
            throw CheckError(CheckPhase.Type, item.span, "callable parameter count does not match its bound")
        }
        return DirectCallbackTarget.ClosureEnv(env_id, invoke_fn, false)
    }
    if let present(ValueType.Callable(callable)) = actual {
        let signature = read context.declarations[0usize].callables[callable]
        if signature.parameters.len() != expected_arity {
            throw CheckError(CheckPhase.Type, item.span, "callable parameter count does not match its bound")
        }
        // The bound is called from safe generic code, so the pointer's type must not require more.
        if signature.unsafe_call || signature.c_abi || signature.error.is_present() || signature.outcome.is_present() {
            throw unsupported_reason(item.span, CheckReason.UnsupportedGenericCallbackTarget)
        }
        let result = signature.result
        return DirectCallbackTarget.Value(context.types.store.callable_data(callable), result)
    }
    throw unsupported_reason(item.span, CheckReason.UnsupportedGenericCallbackTarget)
}

// A generic field can store a closure just like a generic callable parameter. The
// field's generic bound supplies the contextual signature, not a thin pointer.
internal fn field_closure_identity<region r>(read context: Context<region r>, mut body: Body,
    product: ProductId, parameter: usize, argument: NodeId, read inferred: List<TypeIdentity?>): TypeIdentity? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let operand = ungroup(parsed, argument)
    let item = node(parsed, operand)
    let field_alias = if item.kind.is(NodeKind.Name),
        let success(spelling) = capture name(bytes, parsed, item),
        let present(found) = context.resolve(body, spelling),
        let present(ValueType.Closure(literal)) = found.scalar { present(literal) } else { none }
    if !item.kind.is(NodeKind.Closure) && field_alias.is_none() { return none }
    let literal = if let present(id) = field_alias { id } else { operand }
    let closure = node(parsed, literal)
    let parameters = if node(parsed, child(parsed, closure, 0u32)).kind.is(NodeKind.Parameters) {
        child(parsed, closure, 0u32)
    } else if closure.children.end - closure.children.begin >= 2u32 &&
        node(parsed, child(parsed, closure, 1u32)).kind.is(NodeKind.Parameters) {
        child(parsed, closure, 1u32)
    } else { return none }
    let header = read context.declarations[product.module_index].products[product.index]
    if parameter >= header.parameters.len() { return none }
    let source = source_file(context.sources, product.module_index)
    var bound: CallbackBound? = none
    if let present(bounds) = header.parameters[parameter].bound {
        for pos in bounds.children.begin..bounds.children.end {
            let raw = node(source.syntax, source.syntax.children[pos as usize])
            let candidate = if raw.kind.is(NodeKind.TypeFor) && raw.children.end > raw.children.begin {
                node(source.syntax, child(source.syntax, raw, raw.children.end - raw.children.begin - 1u32))
            } else { raw }
            if !candidate.kind.is(NodeKind.TypeCallable) { continue }
            var cursor = 0u32
            var taking = false
            var mutable = false
            while cursor < candidate.children.end - candidate.children.begin {
                let modifier = node(source.syntax, child(source.syntax, candidate, cursor))
                if modifier.kind.is(NodeKind.TypeBinders) { cursor += 1u32; continue }
                if !modifier.kind.is(NodeKind.TypeModifier) && !modifier.kind.is(NodeKind.Modifier) { break }
                let word = read source.bytes[modifier.span.begin as usize..modifier.span.end as usize]
                if word == b"take" { taking = true }
                if word == b"mut" { mutable = true }
                cursor += 1u32
            }
            if cursor + 2u32 > candidate.children.end - candidate.children.begin { return none }
            let inputs = child(source.syntax, candidate, cursor)
            let output = node(source.syntax, child(source.syntax, candidate, cursor + 1u32))
            let value = if let present(scalar) = primitive_scalar(read source.bytes[output.span.begin as usize..output.span.end as usize]) {
                CallbackOutput.Scalar(scalar)
            } else {
                var output_parameter: usize? = none
                if output.kind.is(NodeKind.TypeName) && output.children.end - output.children.begin == 1u32,
                    let success(spelling) = capture name(source.bytes.as_slice(), source.syntax, node(source.syntax, child(source.syntax, output, 0u32))) {
                    for pi in 0usize..header.parameters.len() {
                        if header.parameters[pi].name == spelling { output_parameter = present(pi); break }
                    }
                }
                if let present(slot) = output_parameter { CallbackOutput.Parameter(slot) }
                else { CallbackOutput.Deferred(child(source.syntax, candidate, cursor + 1u32)) }
            }
            bound = present(CallbackBound(inputs, value, taking, mutable))
            break
        }
    }
    let contextual = bound.is_present()
    if bound.is_none() {
        let inputs = node(parsed, parameters)
        for pos in inputs.children.begin..inputs.children.end {
            let param = node(parsed, parsed.children[pos as usize])
            if param.children.end - param.children.begin < 2u32 { return none }
        }
        let root = child(parsed, closure, closure.children.end - closure.children.begin - 1u32)
        let explicit = if node(parsed, child(parsed, closure, 0u32)).kind.is(NodeKind.Modifier) {
            closure.children.end - closure.children.begin == 4u32
        } else { closure.children.end - closure.children.begin == 3u32 }
        var output = CallbackOutput.Scalar(Scalar.Unit)
        if !explicit {
            let _ = try expression(context, mut body, argument, true, false, false, none)
            let present(fact) = checked_fact(body, root) else { return none }
            let present(value) = fact.scalar else { return none }
            let scalar = match value {
                ValueType.Integer(_) => body.integers.known(value).or(Scalar.I32),
                ValueType.Concrete(sc) => sc,
                _ => { return none }
            }
            output = CallbackOutput.Scalar(scalar)
        }
        bound = present(CallbackBound(parameters, output, false, false))
    }
    let present(callback) = bound else { return none }
    if contextual {
        let bound_inputs = node(source.syntax, callback.inputs)
        let closure_parameters = node(parsed, parameters)
        let closure_offset = if node(parsed, child(parsed, closure, 0u32)).kind.is(NodeKind.Modifier) { 1u32 } else { 0u32 }
        for pi in 0u32..(closure_parameters.children.end - closure_parameters.children.begin) {
            if pi >= bound_inputs.children.end - bound_inputs.children.begin { break }
            let parameter = node(parsed, child(parsed, closure_parameters, pi))
            if parameter.children.end - parameter.children.begin < 2u32 { continue }
            let annotation = node(parsed, child(parsed, parameter, 1u32))
            let bound_input = node(source.syntax, child(source.syntax, bound_inputs, pi))
            if let present(actual) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]),
                let present(expected) = primitive_scalar(read source.bytes[bound_input.span.begin as usize..bound_input.span.end as usize]),
                !actual.is(expected) {
                throw CheckError(CheckPhase.Type, annotation.span, "callable parameter type does not match its bound")
            }
        }
        if closure.children.end - closure.children.begin == closure_offset + 3u32, let CallbackOutput.Scalar(expected) = callback.output {
            let annotation = node(parsed, child(parsed, closure, closure_offset + 1u32))
            if let present(actual) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]),
                !actual.is(expected) {
                throw CheckError(CheckPhase.Type, annotation.span, "callable result type does not match its bound")
            }
        }
    }
    var callback_inferred = List<GenericArgument?>()
    for argument in inferred.as_slice() {
        if let present(identity) = argument { callback_inferred.push(present(GenericArgument.Store(identity.id()))) }
        else { callback_inferred.push(none) }
    }
    let target = try direct_callback_argument(context, mut body, argument, FunctionDeclaration(product.module_index, 0usize), callback, callback_inferred)
    match target {
        DirectCallbackTarget.ClosureEnv(env, _, _) => present(TypeIdentity.Store(context.types.store.product_data(env).id())),
        _ => none
    }
}
