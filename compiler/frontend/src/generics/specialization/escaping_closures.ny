import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List }
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import nylon_types.{ DataType, Scalar }
import super.super.super.{ Binding, Body, CheckError, CheckPhase, ClosureCaptureSpec, Context, Declarations, Function, FunctionDeclaration, GenericArgument, GenericSignature, GenericType, NominalType, ProductDemand, ValueType, child, integer, name, node, source_file }
import super.super.super.types.nominal_types.{ signature_type }
import super.super.super.declaration.declaration_syntax.{ generic_parameter }
import super.super.super.checking.places.{ checked_fact }
import super.closure_captures.{ capture_data_type }
import super.consuming_methods.{ consuming_scan_captures }
import super.substitution.{ concrete_generic_type }
import super.type_helpers.{ generic_value_argument }

internal fn escaping_closure_key(declaration: usize, read arguments: [GenericArgument]): (usize, List<(usize, usize, usize)>) {
    var keys = List<(usize, usize, usize)>()
    for argument in arguments { keys.push(argument.key()) }
    (declaration, take keys)
}

fn escaping_local_type(read bytes: [u8], read parsed: Parsed, root: NodeId, read spelling: List<u8>,
    read generic: GenericSignature, read arguments: [GenericArgument], read parameters: Map<List<u8>, usize>,
    read store: nylon_types.TypeStore, read declarations: List<Declarations>, owner: usize): DataType? throws CheckError {
    var pending = List<NodeId>()
    pending.push(root)
    while let present(current) = pending.pop() {
        let part = node(parsed, current)
        if part.kind.is(NodeKind.Binding) && part.children.end - part.children.begin >= 2u32 {
            let pattern = node(parsed, child(parsed, part, 0u32))
            if pattern.kind.is(NodeKind.Name), let success(found) = capture name(bytes, parsed, pattern), found == spelling {
                var value = child(parsed, part, 1u32)
                while node(parsed, value).kind.is(NodeKind.Group) || node(parsed, value).kind.is(NodeKind.Unary),
                    node(parsed, value).children.end > node(parsed, value).children.begin {
                    value = child(parsed, node(parsed, value), 0u32)
                }
                let item = node(parsed, value)
                if item.kind.is(NodeKind.Name), let success(found) = capture name(bytes, parsed, item),
                    let present(slot) = parameters.get(found), *slot < generic.parameters.len() {
                    let parameter = generic.parameters[*slot]
                    if let GenericType.Store(tid) = parameter, let present(index) = store.generic_param_slot(tid),
                        index < arguments.len(), let present(dt) = generic_value_argument(store, arguments[index]) { return present(dt) }
                    if let GenericType.Store(tid) = parameter, let present(index) = store.read_generic_param_slot(tid),
                        index < arguments.len(), let present(dt) = generic_value_argument(store, arguments[index]) { return present(dt) }
                    if let present(dt) = concrete_generic_type(store, parameter) { return present(dt) }
                } else if item.kind.is(NodeKind.Integer) {
                    let (scalar, _) = try integer(bytes, item.span)
                    return present(DataType.from_scalar(scalar.or(Scalar.I32)))
                } else if item.kind.is(NodeKind.Boolean) {
                    return present(DataType.from_scalar(Scalar.Bool))
                } else if item.kind.is(NodeKind.Character) {
                    return present(DataType.from_scalar(Scalar.Char))
                } else if item.kind.is(NodeKind.Call) && item.children.end > item.children.begin {
                    let callee = node(parsed, child(parsed, item, 0u32))
                    if callee.kind.is(NodeKind.Name), let success(found) = capture name(bytes, parsed, callee),
                        let present(nominal) = declarations[owner].type_names.get(found),
                        let NominalType.Product(product) = *nominal {
                        return present(store.product_data(product))
                    }
                }
                return none
            }
        }
        var pos = part.children.end
        while pos > part.children.begin {
            pos -= 1u32
            let child_node = parsed.children[pos as usize]
            pending.push(child_node)
        }
    }
    none
}

fn escaping_binding_initializer(read bytes: [u8], read parsed: Parsed, root: NodeId, read spelling: List<u8>): NodeId? throws CheckError {
    var pending = List<NodeId>()
    pending.push(root)
    while let present(current) = pending.pop() {
        let part = node(parsed, current)
        if part.kind.is(NodeKind.Binding) && part.children.end - part.children.begin >= 2u32 {
            let pattern = node(parsed, child(parsed, part, 0u32))
            if pattern.kind.is(NodeKind.Name), let success(found) = capture name(bytes, parsed, pattern), found == spelling {
                return present(child(parsed, part, 1u32))
            }
        }
        var pos = part.children.end
        while pos > part.children.begin {
            pos -= 1u32
            let child_node = parsed.children[pos as usize]
            pending.push(child_node)
        }
    }
    none
}

internal fn escaping_local_closure<region r>(read context: Context<region r>, mut body: Body, literal: NodeId): ProductDemand? throws CheckError {
    let owner = context.owner.module_index
    let index = context.owner.index
    if index >= context.declarations[owner].parameter_owners.len() { return none }
    let declaration = context.declarations[owner].parameter_owners[index]
    if declaration >= context.declarations[owner].function_headers.len() { return none }
    if context.declarations[owner].closure_envs.contains_key((index, literal.index)) { return none }
    let header = read context.declarations[owner].function_headers[declaration]
    if header.generics.is_present() || !node(context.source.syntax, header.declaration).kind.is(NodeKind.Function) { return none }
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let item = node(parsed, literal)
    let arity = item.children.end - item.children.begin
    if arity < 2u32 { return none }
    let modifier = node(parsed, child(parsed, item, 0u32))
    let offset = if modifier.kind.is(NodeKind.Modifier) { 1u32 } else { 0u32 }
    let taking = if modifier.kind.is(NodeKind.Modifier) {
        read bytes[modifier.span.begin as usize..modifier.span.end as usize] == b"take"
    } else { false }
    let parameters = node(parsed, child(parsed, item, offset))
    if !parameters.kind.is(NodeKind.Parameters) { return none }
    let root = child(parsed, item, arity - 1u32)
    if !node(parsed, root).kind.is(NodeKind.Block) { return none }
    var locals = Set<List<u8>>()
    var names = List<List<u8>>()
    var types = List<DataType>()
    for pos in parameters.children.begin..parameters.children.end {
        let param = node(parsed, parsed.children[pos as usize])
        if param.children.end == param.children.begin { return none }
        let spelling = try name(bytes, parsed, node(parsed, child(parsed, param, 0u32)))
        let _ = locals.insert(spelling.as_slice().to_vec())
        names.push(take spelling)
        let present(fact) = checked_fact(body, parsed.children[pos as usize]) else { return none }
        let present(value) = fact.scalar else { return none }
        let present(dt) = capture_data_type(context, mut body, value) else { return none }
        types.push(dt)
    }
    let result = if arity == offset + 3u32 {
        let annotation = node(parsed, child(parsed, item, offset + 1u32))
        try signature_type(context.types.store, context.sources, context.declarations, context.layouts, context.mounts,
            context.libraries, owner, annotation, true, true, false, true)
    } else if let present(fact) = checked_fact(body, root), let present(value) = fact.scalar,
        let present(dt) = capture_data_type(context, mut body, value) { dt }
    else { DataType.from_scalar(Scalar.Unit) }
    let (nodes, written) = consuming_scan_captures(bytes, parsed, root, take locals)
    var captures = List<ClosureCaptureSpec>()
    for ci in 0usize..nodes.len() {
        let spelling = read nodes[ci].0
        let id = nodes[ci].1
        let (value, binding) = if let present(found) = context.resolve(body, spelling) { (found.scalar, present(found.binding)) }
            else if let present(fact) = checked_fact(body, id), fact.scalar.is_present() { (fact.scalar, fact.binding) }
            else if let present(initializer) = try escaping_binding_initializer(bytes, parsed, header.body, spelling) {
                if node(parsed, initializer).kind.is(NodeKind.Closure) {
                    if let present(fact) = checked_fact(body, initializer), fact.scalar.is_present() { (fact.scalar, present(Binding.Local(0usize))) }
                    else { (present(ValueType.Closure(initializer)), present(Binding.Local(0usize))) }
                } else if let present(fact) = checked_fact(body, initializer) { (fact.scalar, present(Binding.Local(0usize))) }
                else { continue }
            } else { continue }
        let present(value) = value else { continue }
        var captured_value = value
        if !taking, let present(Binding.Local(_) | Binding.TakeLocal(_)) = binding {
            throw CheckError(CheckPhase.Region, node(parsed, id).span, "viewed source does not outlive the required region")
        }
        if let ValueType.Closure(inner) = captured_value, inner.index != literal.index {
            if let present(environment) = context.declarations[owner].closure_envs.get((index, inner.index)) {
                captured_value = ValueType.Product(environment.0)
            } else {
                let nested = try escaping_local_closure(context, mut body, inner)
                match take nested {
                    present(demand) => { return present(take demand) },
                    none => {}
                }
            }
        }
        let present(dt) = capture_data_type(context, mut body, captured_value) else { return none }
        if !taking && !context.types.store.is_copy(dt.id()) {
            throw CheckError(CheckPhase.Region, node(parsed, id).span, "viewed source does not outlive the required region")
        }
        let writable = written.contains(spelling) || taking
        captures.push(ClosureCaptureSpec(spelling.as_slice().to_vec(), dt, writable))
    }
    present(ProductDemand.EscapingClosure(FunctionDeclaration(owner, declaration), literal, List<GenericArgument>(),
        take captures, take names, take types, result, taking, item.span))
}

pub parent fn escaping_closure_shape<region r>(read context: Context<region r>, declaration: FunctionDeclaration,
    read generic: GenericSignature, read arguments: [GenericArgument]): (NodeId, DataType, List<List<u8>>, List<DataType>, List<ClosureCaptureSpec>, bool)? throws CheckError {
    let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
    let source = source_file(context.sources, declaration.module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var cursor = header.body
    while node(parsed, cursor).kind.is(NodeKind.Block) && node(parsed, cursor).children.end > node(parsed, cursor).children.begin {
        let block = node(parsed, cursor)
        cursor = child(parsed, block, block.children.end - block.children.begin - 1u32)
        if node(parsed, cursor).kind.is(NodeKind.Return) && node(parsed, cursor).children.end > node(parsed, cursor).children.begin {
            cursor = child(parsed, node(parsed, cursor), 0u32)
        }
        if node(parsed, cursor).kind.is(NodeKind.Group) && node(parsed, cursor).children.end > node(parsed, cursor).children.begin {
            cursor = child(parsed, node(parsed, cursor), 0u32)
        }
    }
    let literal = node(parsed, cursor)
    if !literal.kind.is(NodeKind.Closure) { return none }
    let arity = literal.children.end - literal.children.begin
    if arity < 2u32 { return none }
    let modifier = node(parsed, child(parsed, literal, 0u32))
    let offset = if modifier.kind.is(NodeKind.Modifier) { 1u32 } else { 0u32 }
    let taking = if modifier.kind.is(NodeKind.Modifier) {
        read bytes[modifier.span.begin as usize..modifier.span.end as usize] == b"take"
    } else { false }
    let parameters = node(parsed, child(parsed, literal, offset))
    if !parameters.kind.is(NodeKind.Parameters) { return none }
    let root = child(parsed, literal, arity - 1u32)
    if !node(parsed, root).kind.is(NodeKind.Block) { return none }
    var locals = Set<List<u8>>()
    var names = List<List<u8>>()
    var types = List<DataType>()
    for pos in parameters.children.begin..parameters.children.end {
        let param = node(parsed, parsed.children[pos as usize])
        if param.children.end == param.children.begin { return none }
        let spelling = try name(bytes, parsed, node(parsed, child(parsed, param, 0u32)))
        let _ = locals.insert(spelling.as_slice().to_vec())
        names.push(take spelling)
        if param.children.end - param.children.begin < 2u32 { return none }
        let ty = node(parsed, child(parsed, param, 1u32))
        if let present(slot) = try generic_parameter(bytes, parsed, ty, generic.names), slot < arguments.len(),
            let present(dt) = generic_value_argument(context.types.store, arguments[slot]) { types.push(dt) }
        else {
            types.push(try signature_type(context.types.store, context.sources, context.declarations, context.layouts,
                context.package_mounts[context.sources[declaration.module_index].package_index], context.libraries,
                declaration.module_index, ty, true, false, false, true))
        }
    }
    let result = if arity == offset + 3u32 {
        let ty = node(parsed, child(parsed, literal, offset + 1u32))
        if let present(slot) = try generic_parameter(bytes, parsed, ty, generic.names), slot < arguments.len(),
            let present(dt) = generic_value_argument(context.types.store, arguments[slot]) { dt }
        else {
            try signature_type(context.types.store, context.sources, context.declarations, context.layouts,
                context.package_mounts[context.sources[declaration.module_index].package_index], context.libraries,
                declaration.module_index, ty, true, true, false, true)
        }
    } else { DataType.from_scalar(Scalar.Unit) }
    let (nodes, written) = consuming_scan_captures(bytes, parsed, root, take locals)
    var captures = List<ClosureCaptureSpec>()
    for ci in 0usize..nodes.len() {
        let spelling = read nodes[ci].0
        let id = nodes[ci].1
        let dt = if let present(slot) = context.declarations[declaration.module_index].parameters[declaration.index].get(spelling) {
            if *slot >= generic.parameters.len() || *slot >= header.parameters.len() { continue }
            let parameter = generic.parameters[*slot]
            if let GenericType.Store(tid) = parameter, let present(index) = context.types.store.generic_param_slot(tid),
                index < arguments.len(), let present(dt) = generic_value_argument(context.types.store, arguments[index]) { dt }
            else if let GenericType.Store(tid) = parameter, let present(index) = context.types.store.read_generic_param_slot(tid),
                index < arguments.len(), let present(dt) = generic_value_argument(context.types.store, arguments[index]) { dt }
            else if let present(dt) = concrete_generic_type(context.types.store, parameter) { dt }
            else { return none }
        } else if let present(dt) = try escaping_local_type(bytes, parsed, header.body, spelling, generic, arguments,
            context.declarations[declaration.module_index].parameters[declaration.index], context.types.store,
            context.declarations, declaration.module_index) { dt }
        else { continue }
        if !taking && !context.types.store.is_copy(dt.id()) { throw CheckError(CheckPhase.Region, node(parsed, id).span, "viewed source does not outlive the required region") }
        let writable = written.contains(spelling) || taking
        captures.push(ClosureCaptureSpec(spelling.as_slice().to_vec(), dt, writable))
    }
    present((cursor, result, take names, take types, take captures, taking))
}
