// Erased (`any I`) views: coercions and dispatch. Port of the view-erasure parts of
// bootstrap/types/erasure.cpp and the erasure coercions of bootstrap/semantics.
import alloc.vec.List;
import mettle_foundation.Span;
import mettle_syntax.{ NodeId, NodeKind, SyntaxNode };
import mettle_types.{ DataType, ErasedTable, FieldType, FunctionRef, Pointee, PointerAccess, ProductId, Scalar, TypeId, TypeIdentity };
import super.super.{ Binding, Body, CheckError, CheckPhase, Context, ErasedArgument, Fact, ValueType, child, declared_module, name, node };
import super.super.interface_solving.interfaces;
import super.super.resolution.intrinsics.operator_span;
import super.places.ungroup;
import super.arguments.{ call_argument, place_argument };
import super.body_checking.expression;
import super.store_support.{ store_enum_id, store_product_id, store_scalar, store_unwrap_view };

internal fn store_erased_shape<region r>(read context: Context<region r>, tid: TypeId): usize? {
    let store = read context.types.store
    let inner = if store.is_view(tid) { store.view(tid).payload } else { tid }
    if let present(shape) = store.erased_of(mettle_types.DataType.Store(inner)) { return present(shape) }
    if !store.is_erased(inner) { return none }
    let decl = store.erased(inner).declaration
    let shapes = read context.declarations[0usize].erased_interfaces
    for shape in 0usize..shapes.len() {
        let (module_index, iface_index) = shapes[shape]
        if let present(number) = context.types.interface_numbers.get((module_index, iface_index)),
            *number == decl {
            return present(shape)
        }
    }
    none
}

// The interface target a concrete value erases through.
internal fn erasure_target<region r>(read context: Context<region r>, value: ValueType?, span: Span): interfaces.Target throws CheckError {
    match value {
        present(ValueType.Product(id) | ValueType.ReadProduct(id) | ValueType.MutReceiverResult(id)) => interfaces.Target.Product(id),
        present(ValueType.Concrete(scalar)) => interfaces.Target.Scalar(scalar),
        present(ValueType.Enumeration(id)) => interfaces.Target.Enumeration(id),
        present(ValueType.Store(tid)) => {
            let (inner, _, _) = store_unwrap_view(context, tid)
            if let present(id) = store_product_id(context, inner) { interfaces.Target.Product(id) }
            else if let present(id) = store_enum_id(context, inner) { interfaces.Target.Enumeration(id) }
            else if let present(scalar) = store_scalar(inner) { interfaces.Target.Scalar(scalar) }
            else { throw CheckError(CheckPhase.Type, span, "value cannot be erased to this interface") }
        },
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
    match found.scalar {
        present(ValueType.Erased(shape)) => present(shape),
        present(ValueType.Store(tid)) => store_erased_shape(context, tid),
        _ => none
    }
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
        let key0 = argument.index; let _ = body.erasures.insert(key0, ErasedArgument(present(inner), take path, none, none))
        // EvaluateDirect still needs the local or parameter binding at the inner node.
        if argument.index != inner.index {
            body.record(argument, Fact(present(ValueType.Erased(shape)), none, none))
        }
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
        let key0 = argument.index; let _ = body.erasures.insert(key0, ErasedArgument(present(inner), take path, none, none))
        return true
    }
    if let present(ValueType.Store(tid)) = actual, let present(found) = store_erased_shape(context, tid) {
        let present(path) = upcast_path(context, found, shape) else {
            throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
        }
        let key0 = argument.index; let _ = body.erasures.insert(key0, ErasedArgument(present(inner), take path, none, none))
        return true
    }
    let target = try erasure_target(context, actual, span)
    let table = try erased_table(context, shape, target, span)
    let key0 = argument.index; let _ = body.erasures.insert(key0, ErasedArgument(none, List<usize>(), present(table), none))
    actual.is_present()
}

// The shape method a call on an erased receiver selects for a specific qualified interface,
// searching `shape` and its parent shapes for `contract` before selecting `method`.
internal fn erased_method_in<region r>(read context: Context<region r>, shape: usize,
    contract: interfaces.InterfaceId, read method: List<u8>): (usize, usize, List<usize>)? {
    let contracts = read context.declarations[0usize].erased_interfaces
    if shape < contracts.len() &&
        contracts[shape].0 == contract.module_index && contracts[shape].1 == contract.index {
        return erased_method(context, shape, method)
    }
    let parents = read context.declarations[0usize].erased_shapes[shape].parents
    for position in 0usize..parents.len() {
        if let present((owner, slot, rest)) = erased_method_in(context, parents[position], contract, method) {
            var path = List<usize>()
            path.push(position)
            for step in rest.as_slice() { { let copied0 = step; path.push(copied0) } }
            return present((owner, slot, take path))
        }
    }
    none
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
    member: SyntaxNode, arguments: SyntaxNode, reachable: bool, shape: usize, evaluated: bool = false): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let spelling = try name(context.source.bytes.as_slice(), parsed, member)
    let present((owner, slot, _)) = erased_method(context, shape, spelling) else {
        throw CheckError(CheckPhase.Name, member.span, "unknown method for this erased interface")
    }
    let subject = if evaluated { present(ValueType.Erased(shape)) } else { try expression(context, mut body, base, reachable) }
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
    let result = if completes { present(ValueType.from_result(context.types.store, method.result)) } else { none }
    if let present(error) = method.error { try erased_effect(mut body, error, node(parsed, id).span) }
    body.record(id, Fact(result, present(Binding.ErasedCall(shape, owner, slot)), none))
    result
}

// A call through an erased slot whose method throws `error`: it must sit under `try`, which
// propagates the failure (capturing one through the view is not supported yet).
internal fn erased_effect(mut body: Body, error: DataType, span: Span): Unit throws CheckError {
    if !body.propagating {
        throw CheckError(CheckPhase.Effects, span, "throwing call requires try or capture")
    }
    try body.add_effect(error, span)
}

fn blocked_shape<region r>(read context: Context<region r>, shape: usize): bool {
    if !context.declarations[0usize].erased_shapes[shape].blocked.is_empty() { return true }
    for parent in context.declarations[0usize].erased_shapes[shape].parents.as_slice() {
        if blocked_shape(context, parent) { return true }
    }
    false
}

// Whether `origin` is one of alloc's owner types (bootstrap/types/type.cpp ownerSpelling).
fn owner_origin<region r>(read context: Context<region r>, origin: ProductId): bool {
    if origin.module_index >= context.declarations.len() || origin.index >= context.declarations[origin.module_index].products.len() { return false }
    let present(root) = context.libraries.get(b"alloc".to_vec()) else { return false }
    let name = read context.declarations[origin.module_index].products[origin.index].name
    let module_name = if name.as_slice() == b"Heap" { b"boxed".to_vec() }
        else if name.as_slice() == b"Shared" { b"arc".to_vec() }
        else if name.as_slice() == b"LocalShared" { b"rc".to_vec() }
        else { return false }
    let present(owner_module) = declared_module(context.sources, *root, take module_name) else { return false }
    owner_module.index == origin.module_index
}

// Owner unsizing (bootstrap/semantics/unsizing.cpp ownerUnsizeCoercion): `source` and `target` are
// instances of the same owner whose payload pointer goes from `ptr<mut T>` (T sized) to
// `ptr<mut any I>`, every other argument equal. Returns the erased shape and T's interface target.
fn owner_unsize<region r>(read context: Context<region r>, source: ProductId, target: ProductId): (usize, interfaces.Target)? {
    if source.module_index >= context.declarations.len() || source.index >= context.declarations[source.module_index].products.len() { return none }
    if source.index >= context.layouts[source.module_index].len() || target.index >= context.layouts[target.module_index].len() { return none }
    let present(from) = context.declarations[source.module_index].products[source.index].application.as_view() else { return none }
    let present(to) = context.declarations[target.module_index].products[target.index].application.as_view() else { return none }
    if !from.origin.is(to.origin) || !owner_origin(context, from.origin) { return none }
    if from.arguments.len() < 2usize || from.arguments.len() != to.arguments.len() { return none }
    let from_fields = read context.layouts[source.module_index][source.index].fields
    let to_fields = read context.layouts[target.module_index][target.index].fields
    if from_fields.is_empty() || from_fields.len() != to_fields.len() { return none }
    let present(shape) = context.types.store.identity_erased_shape(to.arguments[0usize]) else { return none }
    let present(payload) = context.types.store.identity_pointee(from.arguments[0usize]) else { return none }
    let present(pointee_ptr) = context.types.store.field_pointer_of(from_fields[0usize].field_type) else { return none }
    let PointerAccess.Mut = pointee_ptr.access else { return none }
    let pointee = pointee_ptr.pointee
    let present((PointerAccess.Mut, field_shape)) = context.types.store.field_erased_pointer_of(to_fields[0usize].field_type) else { return none }
    if field_shape != shape || pointee.identity_key() != payload.identity_key() { return none }
    for index in 1usize..from.arguments.len() {
        if from.arguments[index].key() != to.arguments[index].key() { return none }
    }
    let erased_target = match payload {
        Pointee.Product(id) => interfaces.Target.Product(id),
        Pointee.Enumeration(id) => interfaces.Target.Enumeration(id),
        Pointee.Scalar(scalar) => interfaces.Target.Scalar(scalar),
        Pointee.Store(tid) => {
            if let present(id) = store_product_id(context, tid) { interfaces.Target.Product(id) }
            else if let present(id) = store_enum_id(context, tid) { interfaces.Target.Enumeration(id) }
            else if let present(scalar) = store_scalar(tid) { interfaces.Target.Scalar(scalar) }
            else { return none }
        },
        _ => { return none }
    }
    present((shape, erased_target))
}

// Check `id` where the owner instance `target` (a `Heap<any I>`) is expected: an owner of a sized
// payload coerces by erasing its payload pointer.
internal fn owner_erasure<region r>(read context: Context<region r>, mut body: Body, id: NodeId, reachable: bool,
    target: ProductId): ValueType? throws CheckError {
    let span = node(context.source.syntax, id).span
    let value = try expression(context, mut body, id, reachable)
    let present(ValueType.Product(source)) = value else { return value }
    if source.is(target) { return value }
    let present((shape, erased_target)) = owner_unsize(context, source, target) else {
        throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
    }
    if blocked_shape(context, shape) {
        throw CheckError(CheckPhase.Type, span, "interface method is not dispatchable with this erased contract")
    }
    let table = try erased_table(context, shape, erased_target, span)
    let key0 = id.index; let _ = body.erasures.insert(key0, ErasedArgument(none, List<usize>(), present(table), present((source, target))))
    present(ValueType.Product(target))
}

// Whether `target` is an owner instance over an erased payload (`Heap<any I>`).
internal fn erased_owner<region r>(read context: Context<region r>, target: ProductId): bool {
    if target.module_index >= context.declarations.len() || target.index >= context.declarations[target.module_index].products.len() { return false }
    let present(to) = context.declarations[target.module_index].products[target.index].application.as_view() else { return false }
    if to.arguments.is_empty() { return false }
    if context.types.store.identity_erased_shape(to.arguments[0usize]).is_present() { owner_origin(context, to.origin) } else { false }
}
