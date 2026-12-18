import alloc.vec.List
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, EnumId, ProductId }
import nylon_types.store.records.ParameterMode
import super.super.super.{ Binding, CheckError, CheckPhase, CheckReason, CheckedPlace, Context, Body, Fact, FunctionId, InherentOwner, MutArgument, ProductDemand, ValueType, checked_fact, checked_place, child, declared_module, enum_witness_method, expression, has_generic_extension_member, inherent_instance_target, inherent_method_declaration, loan_place, name, node, record_read_wrappers, source_file, take_owned_place, ungroup, unsupported_reason }
import super.super.loans.LoanMode
import super.super.places.{ indexed_loan_base }
import super.super.store_support.{ is_mutable_slice_value, store_unwrap_view, value_is_owned }
import super.super.super.interface_solving.interfaces
import super.super.super.generics.materialization.structural_members.{ has_generic_slice_extension_member }

// The concrete method that a product's interface implementation supplies under this name
// (`deref`, `deref_mut`), searched in every module's interface table as receiver witnesses are.
internal fn deref_witness<region r>(read context: Context<region r>, product: ProductId, read method: List<u8>,
    span: Span): FunctionId? throws CheckError {
    for module_index in 0usize..context.declarations.len() {
        if let present(interfaces.InstanceMethod.Concrete(found)) = try context.declarations[module_index].interfaces.safe_instance_method(
            product, method, span, true) {
            return present(found)
        }
    }
    none
}

// The `deref` or `deref_mut` that a call through `Deref` projects with: the interface witness, or
// the member of a generic extension (`extend<region r> Bytes<region r> implements Deref`), whose
// specialization is demanded on first use and found among the product's methods afterwards.
pub parent fn deref_projector<region r>(read context: Context<region r>, mut body: Body, product: ProductId,
    read method: List<u8>, span: Span): FunctionId? throws CheckError {
    if let present(found) = try deref_witness(context, product, method, span) { return present(found) }
    if let present(d) = context.declarations[product.module_index].inherent_methods.get((0u8, product.index, method.as_slice().to_vec())),
        let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
        return present(FunctionId(d.module_index, fi))
    }
    if has_generic_extension_member(context.types.store, context.sources, context.declarations, context.package_mounts,
        context.libraries, product, method.as_slice().to_vec(), false) {
        body.product_demand = present(ProductDemand.GenericMethod(product, method.as_slice().to_vec(), span))
        throw unsupported_reason(span, CheckReason.GenericMethodDemand)
    }
    none
}

// Writing an index of a product that reaches its target only through `Deref` needs `DerefMut`.
// A regional product (`Bytes<region r>`) implements `Deref` through a generic extension whose
// witness is only materialized on demand, so that extension's members count as well.
internal fn require_index_deref_mut<region r>(read context: Context<region r>, product: ProductId, span: Span): Unit throws CheckError {
    let read_witness = try deref_witness(context, product, b"deref".to_vec(), span)
    let reads = read_witness.is_present() || has_generic_extension_member(context.types.store, context.sources,
        context.declarations, context.package_mounts, context.libraries, product, b"deref".to_vec(), false)
    if !reads { return }
    let write_witness = try deref_witness(context, product, b"deref_mut".to_vec(), span)
    let writes = write_witness.is_present() || has_generic_extension_member(context.types.store, context.sources,
        context.declarations, context.package_mounts, context.libraries, product, b"deref_mut".to_vec(), false)
    if !writes {
        throw CheckError(CheckPhase.Ownership, span, "selected mutable receiver requires matching DerefMut")
    }
}

// Whether a function is declared `const`; none when its declaration is not a function node.
fn declared_const<region r>(read context: Context<region r>, function: FunctionId): bool? {
    if function.module_index >= context.declarations.len() || function.module_index >= context.sources.len() { return none }
    let scope = read context.declarations[function.module_index]
    // The function's own declaration: an interface implementation method (`deref`) has no
    // header of its own, so its parameter owner does not index the function headers.
    if function.index >= scope.functions.len() { return none }
    let declaration_id = scope.functions[function.index].declaration
    let source = source_file(context.sources, function.module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    if declaration_id.index as usize >= parsed.nodes.len() { return none }
    let declaration = node(parsed, declaration_id)
    if !declaration.kind.is(NodeKind.Function) { return none }
    for position in declaration.children.begin..declaration.children.end {
        let part = node(parsed, parsed.children[position as usize])
        if part.kind.is(NodeKind.Attribute) || part.kind.is(NodeKind.Visibility) { continue }
        if !part.kind.is(NodeKind.Modifier) { break }
        if read bytes[part.span.begin as usize..part.span.end as usize] == b"const" { return present(true) }
    }
    present(false)
}

// `list.iter()` on an `alloc.vec.List` reads as `list.as_slice()`. A slice's `.iter()` stands for the slice
// itself in this checker (see the `iter` case of `check_non_nominal_receiver`), so `List.iter`, whose body is
// `self.as_slice().iter()`, cannot check against its declared `SliceIter` result; its `as_slice` gives the
// same items. `alloc.vec` itself keeps its own definitions.
pub parent fn list_iter_as_slice<region r>(read context: Context<region r>, mut body: Body, product: ProductId,
    span: Span): FunctionId? throws CheckError {
    let present(application) = context.declarations[product.module_index].products[product.index].application.as_view() else { return none }
    let present(alloc_root) = context.libraries.get(b"alloc".to_vec()) else { return none }
    let present(vector) = declared_module(context.sources, *alloc_root, b"vec".to_vec()) else { return none }
    if vector.index != application.origin.module_index || context.owner.module_index == vector.index ||
        context.declarations[vector.index].products[application.origin.index].name.as_slice() != b"List" {
        return none
    }
    if let present(d) = context.declarations[product.module_index].inherent_methods.get((0u8, product.index, b"as_slice".to_vec())),
        let present(fi) = context.declarations[d.module_index].definition_ids[d.index] {
        return present(FunctionId(d.module_index, fi))
    }
    body.product_demand = present(ProductDemand.GenericMethod(product, b"as_slice".to_vec(), span))
    throw unsupported_reason(span, CheckReason.GenericMethodDemand)
}

// A method that only the `Deref` target of the receiver's product declares: the receiver is
// loaned to `deref` (or `deref_mut` for a mutable method) as that call's `self`, the member node
// records the projecting call for lowering, and the method is resolved on the target product.
pub parent fn deref_receiver_target<region r>(read context: Context<region r>, mut body: Body, callee: SyntaxNode,
    member: SyntaxNode, base: NodeId, receiver_node: SyntaxNode, receiver_id: NodeId, operand: NodeId,
    read placed: CheckedPlace?, input: ValueType?, product: ProductId, sized: bool, explicit: LoanMode?,
    reachable: bool): FunctionId? throws CheckError {
    if !callee.kind.is(NodeKind.Field) || body.required_constant { return none }
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let present(deref_fn) = try deref_projector(context, mut body, product, b"deref".to_vec(), member.span) else { return none }
    let deref_result = context.declarations[deref_fn.module_index].functions[deref_fn.index].result
    let present(target_place) = context.types.store.product_place(deref_result) else {
        // A product whose `Deref` target is a slice (`List<T>` → `[T]`) lends that slice to the
        // members of `extend<T> [T]`.
        let result_tid = match deref_result { DataType.Store(tid) => tid }
        let (slice_tid, _, _) = store_unwrap_view(context, result_tid)
        let present(element) = context.types.store.slice_element(slice_tid) else { return none }
        let member_name = try name(bytes, parsed, member)
        let present(method) = try inherent_method_declaration(context, InherentOwner.Slice(element), member, true) else {
            if has_generic_slice_extension_member(context.types.store, context.sources, context.declarations, element, member_name) {
                body.product_demand = present(ProductDemand.GenericSliceMethod(element, member_name, callee.span))
                throw unsupported_reason(callee.span, CheckReason.GenericMethodDemand)
            }
            return none
        }
        let present(slice_target) = context.declarations[method.module_index].definition_ids[method.index] else { return none }
        let target = FunctionId(method.module_index, slice_target)
        if context.declarations[target.module_index].functions[target.index].parameters.is_empty() { return none }
        let header = read context.declarations[method.module_index].function_headers[method.index]
        let present(receiver_access) = header.method_receiver else { return none }
        let mutable = if let interfaces.Receiver.Mut = receiver_access.access { true } else { false }
        let projector = if mutable {
            let present(found) = try deref_projector(context, mut body, product, b"deref_mut".to_vec(), member.span) else {
                throw CheckError(CheckPhase.Ownership, callee.span, "selected mutable receiver requires matching DerefMut")
            }
            found
        } else { deref_fn }
        if context.declarations[projector.module_index].functions[projector.index].parameters.is_empty() { return none }
        let projector_self = context.declarations[projector.module_index].functions[projector.index].parameters[0usize]
        let _ = try bind_method_receiver(context, mut body, base, receiver_node, receiver_id, operand, placed, input, sized,
            explicit, reachable, projector_self)
        let projected = ValueType.from_result(context.types.store, context.declarations[projector.module_index].functions[projector.index].result)
        body.record(child(parsed, callee, 1u32), Fact(present(projected), present(Binding.Function(projector)), none))
        return present(target)
    }
    let target_product = target_place.0
    var selected_method = try inherent_instance_target(context, InherentOwner.Product(target_product), member)
    if selected_method.is_none() {
        let method_name = try name(bytes, parsed, member)
        for module_index in 0usize..context.declarations.len() {
            if let present(interfaces.InstanceMethod.Concrete(found)) = try context.declarations[module_index].interfaces.safe_instance_method(
                target_product, method_name.as_slice().to_vec(), member.span, true) {
                selected_method = present(found)
                break
            }
        }
    }
    let present(target) = selected_method else { return none }
    if context.declarations[target.module_index].functions[target.index].parameters.is_empty() { return none }
    let receiver_type = context.declarations[target.module_index].functions[target.index].parameters[0usize]
    let mutable = context.types.store.mut_product_place(receiver_type).is_present()
    if !mutable && !context.types.store.is_receiver_borrow(receiver_type) { return none }
    let projector = if mutable {
        let present(found) = try deref_projector(context, mut body, product, b"deref_mut".to_vec(), member.span) else {
            throw CheckError(CheckPhase.Ownership, callee.span, "selected mutable receiver requires matching DerefMut")
        }
        found
    } else { deref_fn }
    if context.declarations[projector.module_index].functions[projector.index].parameters.is_empty() { return none }
    let owner_const = declared_const(context, context.owner)
    let projector_const = declared_const(context, projector)
    if owner_const == present(true) && projector_const == present(false) {
        if mutable { throw CheckError(CheckPhase.Constant, callee.span, "call to non-const function 'deref_mut' in a constant expression") }
        throw CheckError(CheckPhase.Constant, callee.span, "call to non-const function 'deref' in a constant expression")
    }
    let projector_self = context.declarations[projector.module_index].functions[projector.index].parameters[0usize]
    let _ = try bind_method_receiver(context, mut body, base, receiver_node, receiver_id, operand, placed, input, sized,
        explicit, reachable, projector_self)
    let projected = ValueType.from_result(context.types.store, context.declarations[projector.module_index].functions[projector.index].result)
    body.record(child(parsed, callee, 1u32), Fact(present(projected), present(Binding.Function(projector)), none))
    present(target)
}

pub parent fn enum_witness_method_any<region r>(read context: Context<region r>, target: EnumId, read place: CheckedPlace?,
    member: SyntaxNode): FunctionId? throws CheckError {
    if let present(found) = try enum_witness_method(context, target, place, member) {
        return present(found)
    }
    let method_name = try name(context.source.bytes.as_slice(), context.source.syntax, member)
    if target.module_index != context.owner.module_index,
        let present(found) = try context.declarations[target.module_index].interfaces.enum_instance_method(
            target, method_name, member.span) {
        return present(found)
    }
    for mod_i in 0usize..context.declarations.len() {
        if mod_i == context.owner.module_index || mod_i == target.module_index { continue }
        if let present(found) = try context.declarations[mod_i].interfaces.enum_instance_method(
            target, method_name, member.span) {
            return present(found)
        }
    }
    none
}

// A scalar or enum receiver's method from a typed interface (one with `Self?` results or `take` methods, such as
// `core.iter.ranges.Step`), searched in the current module first and then in every other module.
pub parent fn typed_witness_method_any<region r>(read context: Context<region r>, target: interfaces.Target,
    member: SyntaxNode): FunctionId? throws CheckError {
    let method_name = try name(context.source.bytes.as_slice(), context.source.syntax, member)
    if let present(found) = try context.declarations[context.owner.module_index].interfaces.typed_instance_method(
        target, method_name, member.span) {
        return present(found)
    }
    for mod_i in 0usize..context.declarations.len() {
        if mod_i == context.owner.module_index { continue }
        if let present(found) = try context.declarations[mod_i].interfaces.typed_instance_method(
            target, method_name, member.span) {
            return present(found)
        }
    }
    none
}

// Binds a method receiver to its `self` parameter type: moves or reads a by-value receiver, loans a
// place receiver. Returns whether the receiver is passed by value.
pub parent fn bind_method_receiver<region r>(read context: Context<region r>, mut body: Body, base: NodeId,
    receiver_node: SyntaxNode, receiver_id: NodeId, operand: NodeId, read placed: CheckedPlace?,
    input: ValueType?, sized: bool, explicit: LoanMode?, reachable: bool, input_type: DataType): bool throws CheckError {
    let parsed = read context.source.syntax
    var value_receiver = false
    if let present(_) = raw_receiver_mode(context, input) {
        if context.types.store.product_of(input_type).is_present() {
            throw CheckError(CheckPhase.Ownership, receiver_node.span, "consuming method requires an owned receiver")
        }
        if let present((_, access)) = context.types.store.product_place(input_type) {
            if let nylon_types.PointerAccess.Mut = access, let present(LoanMode.Shared) = explicit {
                throw CheckError(CheckPhase.Ownership, receiver_node.span, "mutable place required for mutable borrow or receiver")
            }
            let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
            return false
        }
    }
    if let present(prod) = context.types.store.product_of(input_type) {
        if explicit.is_present() { throw unsupported_reason(receiver_node.span, CheckReason.UnsupportedReceiverAccess) }
        let is_read_view = match input {
            present(ValueType.ReadProduct(_)) => true,
            present(ValueType.Store(tid)) => {
                let (_, is_view, is_mut_view) = store_unwrap_view(context, tid)
                is_view && !is_mut_view
            },
            _ => false
        }
        if is_read_view && !context.declarations[prod.module_index].products[prod.index].copyable {
            throw CheckError(CheckPhase.Ownership, receiver_node.span, "cannot move out of a viewed place")
        }
        if value_is_owned(context, input) {
            if placed.is_present() {
                let moved = try take_owned_place(context, mut body, base, base, reachable, true)
                if moved.is_none() { throw unsupported_reason(receiver_node.span, CheckReason.UnsupportedReceiverMove) }
            } else {
                value_receiver = true
            }
        } else {
            if let present(place) = placed.as_view() {
                try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared, false)
            }
            record_read_wrappers(mut body, parsed, base, receiver_id, input)
            value_receiver = true
        }
    } else {
        let reads = context.types.store.is_receiver_borrow(input_type)
        if !reads, let present(LoanMode.Shared) = explicit {
            throw CheckError(CheckPhase.Ownership, receiver_node.span, "mutable place required for mutable borrow or receiver")
        }
        if !sized, let present(LoanMode.Exclusive) = explicit {
            throw CheckError(CheckPhase.Ownership, receiver_node.span, "cannot reborrow a readonly byte product as mutable")
        }
        let mode = explicit.or(if reads { LoanMode.Shared } else { LoanMode.Reserved })
        if let present(place) = placed.as_view() {
            // A `mut xs: [T]` view is bound immutably but its elements may be written through it.
            let mutable_view = if let present(actual) = input { is_mutable_slice_value(context, body, receiver_id, actual) } else { false }
            try loan_place(mut body, place, base, operand, receiver_node.span, reachable, mode, true, mutable_view)
        } else {
            var indexed = ungroup(parsed, receiver_id)
            while node(parsed, indexed).kind.is(NodeKind.Field) {
                indexed = ungroup(parsed, child(parsed, node(parsed, indexed), 0u32))
            }
            if !reads, let present(index_fact) = checked_fact(body, indexed),
                let present(Binding.ListIndex(_)) = index_fact.binding {
                let lender = indexed_loan_base(parsed, indexed)
                let present(place) = try checked_place(context, mut body, lender) else {
                    throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
                }
                try loan_place(mut body, place, base, lender, receiver_node.span, reachable, mode)
                let _ = body.mutable_arguments.insert(base.index, MutArgument.Projected(receiver_id))
            } else if !reads, let present(recv_fact) = checked_fact(body, receiver_id),
                let present(Binding.Ext(15u8, 4u8, _, _, _)) = recv_fact.binding {
                let _ = body.mutable_arguments.insert(base.index, MutArgument.Projected(receiver_id))
            } else {
                let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
            }
        }
    }
    value_receiver
}

pub parent fn raw_receiver_mode<region r>(read context: Context<region r>, input: ValueType?): ParameterMode? {
    if let present(ValueType.Store(tid)) = input {
        let (inner, _, _) = store_unwrap_view(context, tid)
        if context.types.store.is_pointer(inner) { return present(context.types.store.pointer(inner).mode) }
    }
    none
}

// Whether a block opens right after the expression ending at `span`.
pub parent fn opens_block(read bytes: [u8], span: Span): bool {
    var at = span.end as usize
    while at < bytes.len() && (bytes[at] == b' ' || bytes[at] == b'\n' || bytes[at] == b'\r' || bytes[at] == b'\t') { at += 1usize }
    at < bytes.len() && bytes[at] == b'{'
}
