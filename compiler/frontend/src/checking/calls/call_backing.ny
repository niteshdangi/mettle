import alloc.vec.{ List }
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode }
import nylon_types.{ DataType, Pointee, SliceBacking }
import super.super.super.{ Binding, Body, CheckError, CheckPhase, Context, Fact, FunctionId, NominalType, ValueType }
import super.super.super.{ checked_fact, child, generic_type_argument, name, node, operator_span, product_pointee, source_file, ungroup }
import super.super.super.types.nominal_types.{ annotation_nominal }
import super.super.store_support.{ generic_arg_pointee }
import super.super.super.interface_solving.interfaces

// Selects the witness of a qualified interface call whose interface arguments name
// the specialized function's own type parameters, which the plain annotation cannot resolve.
pub parent fn specialized_interface_witness<region r>(read context: Context<region r>, read body: Body, scope: usize,
    annotation: SyntaxNode, target: interfaces.Target, read method: List<u8>, span: Span): FunctionId? throws CheckError {
    if body.required_constant || context.type_arguments.is_empty() || !annotation.kind.is(NodeKind.TypeApply) { return none }
    if context.owner.index >= context.declarations[scope].parameter_owners.len() { return none }
    let origin = context.declarations[scope].parameter_owners[context.owner.index]
    if origin >= context.declarations[scope].function_headers.len() { return none }
    let present(gen_sig) = context.declarations[scope].function_headers[origin].generics.as_view() else { return none }
    let source = source_file(context.sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let head = node(parsed, child(parsed, annotation, 0u32))
    if !head.kind.is(NodeKind.TypeName) { return none }
    let present(NominalType.Interface(contract)) = try super.super.super.types.nominal_types.annotation_nominal(
        context.sources, context.declarations, context.mounts, context.libraries, scope, head) else { return none }
    var supplied = List<Pointee>()
    var substituted = false
    let interface_arguments = node(parsed, child(parsed, annotation, 1u32))
    for offset in interface_arguments.children.begin..interface_arguments.children.end {
        let raw = node(parsed, parsed.children[offset as usize])
        if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
        if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 { continue }
        let argument = try generic_type_argument(parsed, parsed.children[offset as usize])
        var slot: usize? = none
        if argument.kind.is(NodeKind.TypeName) {
            let spelling = read bytes[argument.span.begin as usize..argument.span.end as usize]
            for ni in 0usize..gen_sig.names.len() {
                if gen_sig.names[ni].as_slice() == spelling { slot = present(ni); break }
            }
        }
        if let present(index) = slot {
            if index >= context.type_arguments.len() { return none }
            let present(pointee) = generic_arg_pointee(context.types.store, context.type_arguments[index]) else { return none }
            supplied.push(pointee)
            substituted = true
        } else {
            let success(pointee) = capture product_pointee(context.sources, context.declarations, context.mounts,
                context.libraries, scope, none, argument) else { return none }
            supplied.push(pointee)
        }
    }
    if !substituted { return none }
    if let success(fn_id) = capture context.declarations[contract.module_index].interfaces.select(
        contract.index, target, take supplied, method, span) {
        return present(fn_id)
    }
    none
}

fn stable_read_result<region r>(read context: Context<region r>, read body: Body, id: NodeId): SliceBacking? {
    let parsed = read context.source.syntax
    // A field projected from a borrowed call result lives in the same backing place.
    var cursor = ungroup(parsed, id)
    while node(parsed, cursor).kind.is(NodeKind.Field) {
        cursor = ungroup(parsed, child(parsed, node(parsed, cursor), 0u32))
    }
    let id = cursor
    let item = node(parsed, id)
    if !item.kind.is(NodeKind.Call) { return none }
    let present(fact) = checked_fact(body, id) else { return none }
    let present(Binding.Function(target)) = fact.binding else { return none }
    let signature = read context.declarations[target.module_index].functions[target.index]
    if !context.types.store.is_receiver_borrow(signature.result) { return none }
    let callee = node(parsed, child(parsed, item, 0u32))
    let arguments = node(parsed, child(parsed, item, 1u32))
    let count = (arguments.children.end - arguments.children.begin) as usize
    let method = callee.kind.is(NodeKind.Field) && signature.parameters.len() == count + 1usize
    let result_source = if signature.result_source.is_present() { signature.result_source }
        else { context.types.store.region_parameter_of(signature.result) }
    let source = if let present(slot) = result_source, let present(actual) = body.view_arguments.get((id.index, slot)) {
        *actual
    } else if method && (result_source.is_none() || result_source == present(0usize)) {
        child(parsed, callee, 0u32)
    } else if let present(slot) = result_source, slot >= (method as usize), slot - (method as usize) < count {
        child(parsed, arguments, (slot - (method as usize)) as u32)
    } else { return none }
    if let present(root) = body.mutable_arguments.get(source.index) {
        match *root {
            super.super.super.MutArgument.Parameter(index) => {
                if context.owner.index >= context.declarations[context.owner.module_index].functions.len() { return none }
                let parameter = context.declarations[context.owner.module_index].functions[context.owner.index].parameters[index]
                present(if context.types.store.is_receiver_borrow(parameter) { SliceBacking.Parameter(index) } else { SliceBacking.Anonymous })
            },
            super.super.super.MutArgument.Temporary(_) => none,
            _ => present(SliceBacking.Anonymous)
        }
    } else { none }
}

// A `mut` receiver that is the caller's own receiver-place parameter forwards
// that parameter's region; any other receiver gives an anonymous backing.
pub parent fn mut_receiver_backing<region r>(read context: Context<region r>, read body: Body, id: NodeId): SliceBacking {
    if let present(source) = body.mutable_arguments.get(id.index),
        let super.super.super.MutArgument.Parameter(index) = *source,
        context.owner.index < context.declarations[context.owner.module_index].functions.len() {
        let parameters = read context.declarations[context.owner.module_index].functions[context.owner.index].parameters
        if index < parameters.len() && (context.types.store.mut_product_place(parameters[index]).is_present() ||
            context.types.store.is_receiver_borrow(parameters[index])) {
            return SliceBacking.Parameter(index)
        }
    }
    SliceBacking.Anonymous
}

pub parent fn read_argument_backing<region r>(read context: Context<region r>, read body: Body, id: NodeId, span: Span): SliceBacking throws CheckError {
    if let present(source) = body.mutable_arguments.get(id.index) {
        match *source {
            super.super.super.MutArgument.Parameter(index) => {
                if context.owner.index < context.declarations[context.owner.module_index].functions.len() &&
                    context.types.store.is_receiver_borrow(context.declarations[context.owner.module_index].functions[context.owner.index].parameters[index]) {
                    return SliceBacking.Parameter(index)
                }
            },
            super.super.super.MutArgument.Temporary(operand) => {
                let present(backing) = stable_read_result(context, body, operand) else {
                    throw CheckError(CheckPhase.Region, span, "borrowed result requires a stable backing place")
                }
                return backing
            },
            _ => {}
        }
    }
    SliceBacking.Anonymous
}

pub parent fn value_region_parameter(value: ValueType): usize? {
    let backing: SliceBacking? = match value {
        ValueType.RegionProduct(_, b) | ValueType.ExclusiveByteDescriptor(_, b) | ValueType.MutableBytes(b) => present(b),
        ValueType.Text(SliceBacking.Parameter(idx)) => present(SliceBacking.Parameter(idx)),
        _ => if let present((_, b)) = value.slice() { present(b) } else { none }
    }
    if let present(SliceBacking.Parameter(idx)) = backing { present(idx) } else { none }
}

pub parent fn value_with_backing(value: ValueType, backing: SliceBacking): ValueType? {
    if let ValueType.RegionProduct(id, _) = value { return present(ValueType.RegionProduct(id, backing)) }
    if let ValueType.ExclusiveByteDescriptor(id, _) = value { return present(ValueType.ExclusiveByteDescriptor(id, backing)) }
    if let ValueType.MutableBytes(_) = value { return present(ValueType.MutableBytes(backing)) }
    if let present((element, _)) = value.slice() { return present(ValueType.TrackedSlice(element, backing)) }
    if let ValueType.Text(SliceBacking.Parameter(_)) = value {
        return if let SliceBacking.Temporary(_) = backing { none } else { present(ValueType.Text(backing)) }
    }
    none
}

fn names_place(read parsed: Parsed, id: NodeId): bool {
    var cursor = ungroup(parsed, id)
    if node(parsed, cursor).kind.is(NodeKind.Unary) {
        cursor = ungroup(parsed, child(parsed, node(parsed, cursor), 0u32))
    }
    node(parsed, cursor).kind.is(NodeKind.Name) || node(parsed, cursor).kind.is(NodeKind.Field)
}

// Whether a parameter of a function (in this module or an imported module) is declared with a mode.
internal fn declared_mode<region r>(read context: Context<region r>, target: FunctionId, slot: usize,
    read wanted: [u8]): bool? {
    if target.module_index >= context.sources.len() || target.module_index >= context.declarations.len() { return none }
    let target_source = source_file(context.sources, target.module_index)
    let parsed = read target_source.syntax
    let bytes = target_source.bytes.as_slice()
    let scope = read context.declarations[target.module_index]
    if target.index >= scope.functions.len() { return none }
    let signature = read scope.functions[target.index]
    if (signature.declaration.index as usize) >= parsed.nodes.len() { return none }
    let function = node(parsed, signature.declaration)
    for pos in function.children.begin..function.children.end {
        let list = node(parsed, parsed.children[pos as usize])
        if !list.kind.is(NodeKind.Parameters) { continue }
        var formal_len = 0usize
        for at in list.children.begin..list.children.end {
            if node(parsed, parsed.children[at as usize]).kind.is(NodeKind.Parameter) {
                formal_len = formal_len + 1usize
            }
        }
        if signature.parameters.len() < formal_len || signature.parameters.len() > formal_len + 1usize { return none }
        let receiver_offset = signature.parameters.len() - formal_len
        if slot < receiver_offset {
            var is_mut = false
            var is_take = false
            for mpos in function.children.begin..function.children.end {
                let child_node = node(parsed, parsed.children[mpos as usize])
                if !child_node.kind.is(NodeKind.Modifier) { continue }
                let mword = read bytes[child_node.span.begin as usize..child_node.span.end as usize]
                if mword == b"take" { is_take = true }
                else if mword == b"mut" { is_mut = true }
            }
            if is_take { return present(read b"take"[..] == wanted) }
            if is_mut { return present(read b"mut"[..] == wanted) }
            return present(read b"read"[..] == wanted)
        }
        let target_formal = slot - receiver_offset
        if target_formal >= formal_len { return none }
        var seen = 0usize
        for at in list.children.begin..list.children.end {
            let parameter = node(parsed, parsed.children[at as usize])
            if !parameter.kind.is(NodeKind.Parameter) { continue }
            if seen != target_formal {
                seen = seen + 1usize
                continue
            }
            let explicit_receiver = parameter.children.end > parameter.children.begin && {
                let first_child = node(parsed, child(parsed, parameter, 0u32))
                first_child.kind.is(NodeKind.Modifier) &&
                    read bytes[first_child.span.begin as usize..first_child.span.end as usize] == b"receiver"
            }
            let present(operation) = parameter.operation else {
                return present(if explicit_receiver { read b"take"[..] == wanted } else { false })
            }
            let word = parsed.tokens[operation as usize].span
            return present(read bytes[word.begin as usize..word.end as usize] == wanted)
        }
        return none
    }
    none
}

// Whether an expression is an explicit `read` or `mut` borrow of a local.
internal fn borrows_local<region r>(read context: Context<region r>, read body: Body, id: NodeId): bool throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let item = node(parsed, ungroup(parsed, id))
    if !item.kind.is(NodeKind.Unary) { return false }
    let op = try operator_span(parsed, item)
    let word = read bytes[op.begin as usize..op.end as usize]
    if word != b"mut" && word != b"read" { return false }
    let operand = node(parsed, ungroup(parsed, child(parsed, item, 0u32)))
    if !operand.kind.is(NodeKind.Name) { return false }
    let present(entry) = context.resolve(body, try name(bytes, parsed, operand)) else { return false }
    let present(Binding.Local(_)) = present(entry.binding) else { return false }
    true
}

// A `take` parameter consumes a named scalar as well as an owned value.
pub parent fn move_taken_copies<region r>(read context: Context<region r>, mut body: Body, target: FunctionId,
    read inputs: List<(usize, NodeId, DataType)>): Unit throws CheckError {
    let parsed = read context.source.syntax
    for input in inputs.as_slice() {
        if declared_mode(context, target, input.0 + 0usize, b"take") != present(true) { continue }
        let actual = ungroup(parsed, input.1)
        if !node(parsed, actual).kind.is(NodeKind.Name) { continue }
        let present(fact) = checked_fact(body, actual) else { continue }
        let present(Binding.Local(slot)) = fact.binding else { continue }
        if let present(ValueType.ReadProduct(product)) = fact.scalar,
            !context.declarations[product.module_index].products[product.index].copyable,
            let present(binding) = super.super.patterns.arm_bindings.enclosing_arm_binding(context, actual) {
            let bytes = context.source.bytes.as_slice()
            throw super.super.patterns.arm_bindings.borrowed_payload_move(mut body, binding, read bytes[binding.span.begin as usize..binding.span.end as usize])
        }
        let present(ValueType.Concrete(_) | ValueType.Integer(_)) = fact.scalar else { continue }
        body.record(actual, Fact(fact.scalar, present(Binding.TakeLocal(slot)), none))
        let _ = body.taken_places.insert((false, slot))
    }
}

fn is_aggregate(read store: nylon_types.TypeStore, value: DataType): bool {
    store.product_of(value).is_present() || store.region_product_of(value).is_present() ||
        store.product_place(value).is_present() || store.erased_of(value).is_present()
}
