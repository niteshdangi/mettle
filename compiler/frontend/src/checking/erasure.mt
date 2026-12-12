// Erased (`any I`) views: coercions and dispatch. Port of the view-erasure parts of
// bootstrap/types/erasure.cpp and the erasure coercions of bootstrap/semantics.
import alloc.vec.List;
import mettle_foundation.Span;
import mettle_syntax.{ NodeId, NodeKind, SyntaxNode };
import mettle_types.{ ErasedTable, FunctionRef };
import super.super.{ Binding, Body, CheckError, CheckPhase, Context, ErasedArgument, Fact, ValueType, child, name, node };
import super.super.interface_solving.interfaces;
import super.super.resolution.intrinsics.operator_span;
import super.places.ungroup;
import super.arguments.{ call_argument, place_argument };
import super.body_checking.expression;

// The interface target a concrete value erases through.
internal fn erasure_target(value: ValueType?, span: Span): interfaces.Target throws CheckError {
    match value {
        present(ValueType.Product(id) | ValueType.ReadProduct(id) | ValueType.MutReceiverResult(id)) => interfaces.Target.Product(id),
        present(ValueType.Concrete(scalar)) => interfaces.Target.Scalar(scalar),
        present(ValueType.Enumeration(id)) => interfaces.Target.Enumeration(id),
        _ => { throw CheckError(CheckPhase.Type, span, "value cannot be erased to this interface") }
    }
}

// The method table of `target` erased to `shape`: its witnesses in shape order, then the tables of
// the shape's direct parents for the same target.
internal fn erased_table<region r>(read context: Context<region r>, shape: usize, target: interfaces.Target, span: Span): ErasedTable throws CheckError {
    let (module_index, index) = context.declarations[0usize].erased_interfaces[shape]
    let table = read context.declarations[module_index].interfaces
    let instance = try table.erasure_instance(index, target, span)
    let methods = read table.instance_methods(instance)
    var functions = List<FunctionRef>()
    for method in context.declarations[0usize].erased_shapes[shape].methods.as_slice() {
        let present(function) = methods.get(method.name) else {
            throw CheckError(CheckPhase.Type, span, "type does not implement this interface")
        }
        functions.push(FunctionRef(function.module_index, function.index))
    }
    var parents = List<ErasedTable>()
    for parent in context.declarations[0usize].erased_shapes[shape].parents.as_slice() {
        parents.push(try erased_table(context, parent, target, span))
    }
    ErasedTable(shape, take functions, take parents)
}

// Direct-parent slots leading from `from` to `to`; empty when they are the same shape.
internal fn upcast_path<region r>(read context: Context<region r>, from: usize, to: usize): List<usize>? {
    if from == to { return present(List<usize>()) }
    let parents = read context.declarations[0usize].erased_shapes[from].parents
    for slot in 0usize..parents.len() {
        if let present(rest) = upcast_path(context, parents[slot], to) {
            var path = List<usize>()
            path.push(slot)
            for step in rest.as_slice() { { let copied0 = step; path.push(copied0) } }
            return present(path)
        }
    }
    none
}

fn has_mutable_method<region r>(read context: Context<region r>, shape: usize): bool {
    for method in context.declarations[0usize].erased_shapes[shape].methods.as_slice() {
        if method.mutable { return true }
    }
    for parent in context.declarations[0usize].erased_shapes[shape].parents.as_slice() {
        if has_mutable_method(context, parent) { return true }
    }
    false
}

// An erased view already held by a local or parameter (named directly).
internal fn erased_local<region r>(read context: Context<region r>, read body: Body, operand: NodeId): usize? throws CheckError {
    let parsed = read context.source.syntax
    let item = node(parsed, operand)
    if !item.kind.is(NodeKind.Name) { return none }
    let spelling = try name(context.source.bytes.as_slice(), parsed, item)
    let present(found) = context.resolve(body, spelling) else { return none }
    if let present(ValueType.Erased(shape)) = found.scalar { present(shape) } else { none }
}

// Check `argument` where an erased view of `shape` is expected: either an erased view (passed on,
// or upcast to a superinterface) or a concrete place borrowed and erased through its table.
internal fn erased_argument<region r>(read context: Context<region r>, mut body: Body, argument: NodeId,
    reachable: bool, shape: usize, site: Span? = none): bool throws CheckError {
    let parsed = read context.source.syntax
    let span = node(parsed, argument).span
    if blocked_shape(context, shape) {
        throw CheckError(CheckPhase.Type, site.or(span), "interface method is not dispatchable with this erased contract")
    }
    var inner = ungroup(parsed, argument)
    var explicit: bool? = none
    let outer = node(parsed, inner)
    if outer.kind.is(NodeKind.Unary) {
        let operation = try operator_span(parsed, outer)
        let spelling = read context.source.bytes.as_slice()[operation.begin as usize..operation.end as usize]
        if spelling == b"read" || spelling == b"mut" {
            explicit = present(spelling == b"read")
            inner = ungroup(parsed, child(parsed, outer, 0u32))
        }
    }
    if let present(actual) = try erased_local(context, body, inner) {
        let value = try expression(context, mut body, inner, reachable)
        let present(path) = upcast_path(context, actual, shape) else {
            throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
        }
        let key0 = argument.index; let _ = body.erasures.insert(key0, ErasedArgument(present(inner), take path, none))
        body.record(argument, Fact(present(ValueType.Erased(shape)), none, none))
        return value.is_present()
    }
    let read_only = if let present(flag) = explicit { flag } else { !has_mutable_method(context, shape) }
    if read_only && has_mutable_method(context, shape) && explicit.is_present() {
        throw CheckError(CheckPhase.Ownership, span, "mut view requires a mutable place")
    }
    let actual = try place_argument(context, mut body, argument, reachable, read_only)
    if let present(ValueType.Erased(found)) = actual {
        let present(path) = upcast_path(context, found, shape) else {
            throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
        }
        let key0 = argument.index; let _ = body.erasures.insert(key0, ErasedArgument(present(inner), take path, none))
        return true
    }
    let target = try erasure_target(actual, span)
    let table = try erased_table(context, shape, target, span)
    let key0 = argument.index; let _ = body.erasures.insert(key0, ErasedArgument(none, List<usize>(), present(table)))
    actual.is_present()
}

// The shape method a call on an erased receiver selects, searching parents breadth-first; returns
// the shape that declares it, its slot there, and the upcast path to that shape.
internal fn erased_method<region r>(read context: Context<region r>, shape: usize, read method: List<u8>): (usize, usize, List<usize>)? {
    let methods = read context.declarations[0usize].erased_shapes[shape].methods
    for slot in 0usize..methods.len() {
        if methods[slot].name.as_slice() == method.as_slice() { return present((shape, slot, List<usize>())) }
    }
    let parents = read context.declarations[0usize].erased_shapes[shape].parents
    for position in 0usize..parents.len() {
        if let present((owner, slot, rest)) = erased_method(context, parents[position], method) {
            var path = List<usize>()
            path.push(position)
            for step in rest.as_slice() { { let copied0 = step; path.push(copied0) } }
            return present((owner, slot, take path))
        }
    }
    none
}

// A method call on an erased receiver named by `base`: dispatch through the table, upcasting to the
// parent shape that declares the method.
internal fn erased_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId, base: NodeId,
    member: SyntaxNode, arguments: SyntaxNode, reachable: bool, shape: usize): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let spelling = try name(context.source.bytes.as_slice(), parsed, member)
    let present((owner, slot, _)) = erased_method(context, shape, spelling) else {
        throw CheckError(CheckPhase.Name, member.span, "unknown method for this erased interface")
    }
    let subject = try expression(context, mut body, base, reachable)
    let method = read context.declarations[0usize].erased_shapes[owner].methods[slot]
    if !method.unavailable.is_empty() {
        body.detail = alloc.string.from_text("")
        body.detail.push_str(alloc.string.String.from_utf8_lossy(method.unavailable.as_slice()).as_text())
        throw CheckError(CheckPhase.Type, node(parsed, id).span, "method is not available through this erased interface")
    }
    let count = (arguments.children.end - arguments.children.begin) as usize
    if count != method.parameters.len() {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    var completes = subject.is_present()
    for index in 0usize..count {
        let operand = child(parsed, arguments, index as u32)
        completes = (try call_argument(context, mut body, operand, reachable && completes, method.parameters[index])) && completes
    }
    let result = if completes { present(ValueType.from_result(method.result)) } else { none }
    body.record(id, Fact(result, present(Binding.ErasedCall(shape, owner, slot)), none))
    result
}

fn blocked_shape<region r>(read context: Context<region r>, shape: usize): bool {
    if !context.declarations[0usize].erased_shapes[shape].blocked.is_empty() { return true }
    for parent in context.declarations[0usize].erased_shapes[shape].parents.as_slice() {
        if blocked_shape(context, parent) { return true }
    }
    false
}
