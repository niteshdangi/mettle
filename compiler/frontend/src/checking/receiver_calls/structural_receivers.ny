import alloc.vec.List
import core.text.Text
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ Pointee, Scalar, SliceBacking, TypeId }
import super.super.super.{ Binding, CheckError, CheckPhase, CheckReason, CheckedPlace, Context, Body, Fact, FunctionId, InherentOwner, MutArgument, NominalType, ProductDemand, ValueType, checked_fact, checked_place, child, declared_module, enumeration, expression, inherent_method_declaration, loan_place, name, node, require_call_safety, specialize_typed_call, take_owned_place, ungroup, unsupported_reason }
import super.super.loans.LoanMode
import super.super.store_support.{ copy_payload_to_store_id, is_mutable_slice_value, require_value_type, slice_element_to_pointee, store_is_text, store_unwrap_view, value_is_owned }
import super.super.super.interface_solving.interfaces
import super.super.super.generics.materialization.structural_members.{ has_generic_optional_extension_member, has_generic_outcome_extension_member, has_generic_slice_extension_member }
import super.super.calls.direct_calls.{ generic_implementation_witness }
import super.{ ReceiverCall }

// The owner of the generic extension members (`extend<T> T?`, `extend<T, E> (Outcome<T, E>)`) of
// an optional or outcome receiver, by value or through a view.
pub parent fn structural_receiver_owner<region r>(read context: Context<region r>, input: ValueType?): InherentOwner? {
    match input {
        present(ValueType.Optional(payload)) => {
            let present(payload_tid) = copy_payload_to_store_id(context.types.store, payload) else { return none }
            present(InherentOwner.Optional(payload_tid))
        },
        present(ValueType.Outcome(outcome)) => {
            let present(outcome_data) = context.types.store.find_outcome_data(outcome) else { return none }
            let outcome_tid = outcome_data.id()
            if context.types.store.outcome_parts(outcome_tid).is_none() { return none }
            present(InherentOwner.Outcome(outcome_tid))
        },
        present(ValueType.Store(tid)) => {
            let inner = store_unwrap_view(context, tid).0
            if let present(payload_tid) = context.types.store.optional_payload(inner) { return present(InherentOwner.Optional(payload_tid)) }
            if context.types.store.outcome_parts(inner).is_present() { return present(InherentOwner.Outcome(inner)) }
            none
        },
        _ => none
    }
}

// Text views and chars have native pattern lowering; do not infer the unsized Text identity
// as a by-value generic argument when the native operation already checks these patterns.
pub parent fn native_text_pattern<region r>(read context: Context<region r>, read body: Body, arguments: SyntaxNode, read spelling: [u8]): bool {
    if arguments.children.end - arguments.children.begin != 1u32 { return false }
    let search = read spelling == b"starts_with" || read spelling == b"ends_with" || read spelling == b"contains" ||
        read spelling == b"find" || read spelling == b"rfind" || read spelling == b"strip_prefix" ||
        read spelling == b"split"
    let trim = read spelling == b"trim_matches"
    if !search && !trim { return false }
    let parsed = read context.source.syntax
    var argument = ungroup(parsed, child(parsed, arguments, 0u32))
    while node(parsed, argument).kind.is(NodeKind.Unary) {
        let item = node(parsed, argument)
        let present(operation) = item.operation else { break }
        let span = parsed.tokens[operation as usize].span
        if read context.source.bytes[span.begin as usize..span.end as usize] != b"read" { break }
        argument = ungroup(parsed, child(parsed, item, 0u32))
    }
    let item = node(parsed, argument)
    let value = if item.kind.is(NodeKind.Text) {
        present(ValueType.Text(SliceBacking.Static))
    } else if item.kind.is(NodeKind.Character) {
        present(ValueType.Concrete(Scalar.Char))
    } else if item.kind.is(NodeKind.Name),
        let success(identifier) = capture name(context.source.bytes.as_slice(), parsed, item),
        let present(found) = context.resolve(body, identifier) {
        found.scalar
    } else if let present(fact) = checked_fact(body, argument) { fact.scalar } else { none }
    if let present(ValueType.Concrete(Scalar.Char)) = value { return true }
    if search, let present(actual) = value {
        if actual.is_text() { return true }
        if let ValueType.Store(tid) = actual { return store_is_text(context, tid) }
    }
    false
}

// A call of a member of `extend<T> T?` or `extend<T, E> (Outcome<T, E>)` (`value.map(f)`,
// `value.is_present_and(test)`): the receiver
// is moved, copied or lent as the member's receiver asks, and a member with its own generic
// parameters is specialized like a generic function call. A member not materialized yet is
// recorded as a demand for the checking loop.
pub parent fn structural_extension_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId, callee: SyntaxNode,
    member: SyntaxNode, base: NodeId, receiver_node: SyntaxNode, receiver_id: NodeId, operand: NodeId,
    read placed: CheckedPlace?, input: ValueType?, explicit: LoanMode?, arguments: SyntaxNode, owner: InherentOwner,
    reachable: bool, capturing: bool): ReceiverCall? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let member_name = try name(bytes, parsed, member)
    let present(declaration) = try inherent_method_declaration(context, owner, member, true) else {
        match owner {
            InherentOwner.Optional(payload) => {
                if has_generic_optional_extension_member(context.types.store, context.sources, context.declarations, payload, member_name) {
                    body.product_demand = present(ProductDemand.GenericOptionalMethod(payload, member_name, callee.span))
                    throw unsupported_reason(callee.span, CheckReason.GenericMethodDemand)
                }
            },
            InherentOwner.Outcome(outcome) => {
                if has_generic_outcome_extension_member(context.types.store, context.sources, context.declarations, outcome, member_name) {
                    body.product_demand = present(ProductDemand.GenericOutcomeMethod(outcome, member_name, callee.span))
                    throw unsupported_reason(callee.span, CheckReason.GenericMethodDemand)
                }
            },
            _ => {}
        }
        return none
    }
    let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
    let present(recv) = header.method_receiver else { return none }
    var value_receiver = false
    match recv.access {
        interfaces.Receiver.Take => {
            if explicit.is_present() {
                throw CheckError(CheckPhase.Ownership, receiver_node.span, "consuming method requires an owned receiver")
            }
            if value_is_owned(context, input) && placed.is_present() {
                let moved = try take_owned_place(context, mut body, base, base, reachable, true)
                if moved.is_none() { throw unsupported_reason(receiver_node.span, CheckReason.UnsupportedReceiverMove) }
            }
            value_receiver = true
        },
        interfaces.Receiver.Mut => {
            if let present(LoanMode.Shared) = explicit {
                throw CheckError(CheckPhase.Ownership, receiver_node.span, "mutable place required for mutable borrow or receiver")
            }
            let present(place) = placed.as_view() else {
                throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
            }
            try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Exclusive)
        },
        _ => {
            if let present(place) = placed.as_view() {
                try loan_place(mut body, place, base, operand, receiver_node.span, reachable, LoanMode.Shared)
            } else {
                let _ = body.mutable_arguments.insert(base.index, MutArgument.Temporary(receiver_id))
            }
        }
    }
    if let present(signature) = header.generics.as_view() {
        let types = if callee.kind.is(NodeKind.GenericApply) { present(node(parsed, child(parsed, callee, 1u32))) } else { none }
        let value = try specialize_typed_call(context, mut body, NodeId(id.index), declaration, signature, types, arguments,
            reachable, capturing, false, none)
        body.record(id, Fact(value, none, none))
        return present(ReceiverCall.Checked(value))
    }
    let present(index) = context.declarations[declaration.module_index].definition_ids[declaration.index] else { return none }
    present(ReceiverCall.Resolve(present(FunctionId(declaration.module_index, index)), value_receiver))
}

// `value.into()` with no `into` of its own stands for the target's `From` witness (`extend<T, U: From<T>> T
// implements Into<U>`): the expected type names the target, and the receiver is moved into `from`.
pub parent fn blanket_into_call<region r>(read context: Context<region r>, mut body: Body, member: SyntaxNode, base: NodeId,
    receiver_node: SyntaxNode, read placed: CheckedPlace?, input: ValueType?,
    explicit: LoanMode?, arguments: SyntaxNode, source: Pointee, expected_value: ValueType?,
    reachable: bool): ReceiverCall? throws CheckError {
    if arguments.children.begin != arguments.children.end { return none }
    let bytes = context.source.bytes.as_slice()
    if read bytes[member.span.begin as usize..member.span.end as usize] != b"into" { return none }
    let target = match expected_value {
        present(ValueType.Product(p)) => interfaces.Target.Product(p),
        present(ValueType.Enumeration(e)) => interfaces.Target.Enumeration(e),
        present(ValueType.Concrete(s)) => interfaces.Target.Scalar(s),
        _ => { return none }
    }
    if let Pointee.Product(product) = source {
        if (try inherent_method_declaration(context, InherentOwner.Product(product), member, true)).is_present() { return none }
        if let interfaces.Target.Product(p) = target, p.is(product) { return none }
    }
    let present(core_root) = context.libraries.get(b"core".to_vec()) else { return none }
    let present(convert) = declared_module(context.sources, *core_root, b"convert".to_vec()) else { return none }
    let present(from_name) = context.declarations[convert.index].type_names.get(b"From".to_vec()) else { return none }
    let NominalType.Interface(contract) = *from_name else { return none }
    // Read before `supplied.push(source)`: the push moves the source for later ownership checks.
    let source_product = if let Pointee.Product(product) = source { present(product) } else { none }
    let source_enumeration = if let Pointee.Enumeration(enumeration) = source { present(enumeration) } else { none }
    var supplied = List<Pointee>()
    supplied.push(source)
    let table = read context.declarations[contract.module_index].interfaces
    let function = match capture table.select(contract.index, target, take supplied, b"from".to_vec(), member.span) {
        success(found) => found,
        failure(_) => {
            let present(found) = try generic_implementation_witness(context, mut body, target, b"from".to_vec(), member.span) else { return none }
            // The inherent `from` must take this source; another `From` implementation is not this conversion.
            let parameters = read context.declarations[found.module_index].functions[found.index].parameters
            if parameters.len() != 1usize { return none }
            let takes_source = if let present(product) = source_product {
                if let present(p) = context.types.store.product_of(parameters[0usize]) { p.is(product) } else { false }
            } else if let present(enumeration) = source_enumeration {
                if let present(e) = context.types.store.enumeration_of(parameters[0usize]) { e.is(enumeration) } else { false }
            } else { false }
            if !takes_source { return none }
            found
        }
    }
    if explicit.is_present() {
        throw CheckError(CheckPhase.Ownership, receiver_node.span, "consuming method requires an owned receiver")
    }
    if value_is_owned(context, input) && placed.is_present() {
        let moved = try take_owned_place(context, mut body, base, base, reachable, true)
        if moved.is_none() { throw unsupported_reason(receiver_node.span, CheckReason.UnsupportedReceiverMove) }
    }
    present(ReceiverCall.Resolve(present(function), true))
}

// `end.offset_from(start)` and its byte and unsigned forms: the distance between two pointers into one
// allocation, in elements of the pointee (or bytes). The element form requires the same pointer type.
pub parent fn pointer_distance_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId, callee: SyntaxNode,
    arguments: SyntaxNode, receiver_id: NodeId, input: ValueType?, read spelling: [u8], reachable: bool): ReceiverCall? throws CheckError {
    let parsed = read context.source.syntax
    try require_call_safety(true, body.unsafe_context, callee.span)
    let bytes_form = spelling.len() > 5usize && read spelling[0usize..5usize] == b"byte_"
    let unsigned = spelling.len() > 9usize && read spelling[spelling.len() - 9usize..spelling.len()] == b"_unsigned"
    let origin_id = child(parsed, arguments, 0u32)
    let origin = try expression(context, mut body, origin_id, reachable, false, false, input)
    if !bytes_form, let present(recv) = input {
        try require_value_type(context, mut body, origin, recv, node(parsed, origin_id).span)
    }
    let result = if origin.is_present() && input.is_present() {
        present(ValueType.Concrete(if unsigned { Scalar.Usize } else { Scalar.Isize }))
    } else { none }
    let flags: u8 = (if bytes_form { 1u8 } else { 0u8 }) | (if unsigned { 2u8 } else { 0u8 })
    body.record(id, Fact(result, present(Binding.Ext(56u8, flags, receiver_id, origin_id, NodeId(0u32))), none))
    present(ReceiverCall.Checked(result))
}

// The element type of a slice receiver value, for members of `extend<T> [T]`.
pub parent fn slice_receiver_element<region r>(read context: Context<region r>, actual: ValueType): TypeId? {
    match actual {
        ValueType.Array(array) => {
            let present(identity) = context.types.store.find_identity_named(Pointee.Scalar(array.element)) else { return none }
            present(identity.id())
        },
        ValueType.TrackedSlice(element, _) => {
            let present(pointee) = slice_element_to_pointee(element) else { return none }
            let present(identity) = context.types.store.find_identity_named(pointee) else { return none }
            present(identity.id())
        },
        ValueType.MutableBytes(_) => {
            let present(identity) = context.types.store.find_identity_named(Pointee.Scalar(Scalar.U8)) else { return none }
            present(identity.id())
        },
        ValueType.Store(tid) => {
            let (inner, viewed, _) = store_unwrap_view(context, tid)
            // An array unsizes to its slice, as each receiver step of the seed does.
            if let present((element, _)) = context.types.store.array_parts(inner) { return present(element) }
            // An unsized slice place such as `list[..]` is no view the call could pass.
            if !viewed { return none }
            context.types.store.slice_element(inner)
        },
        _ => none
    }
}

// The materialized member of `extend<T> [T]` named by `member` for slices of `element`. When the
// member exists but is not materialized yet, records the demand so the checking loop materializes it.
pub parent fn generic_slice_target<region r>(read context: Context<region r>, mut body: Body, callee: SyntaxNode, member: SyntaxNode,
    receiver_node: SyntaxNode, receiver_id: NodeId, value: ValueType, element: TypeId): FunctionId? throws CheckError {
    let bytes = context.source.bytes.as_slice()
    let parsed = read context.source.syntax
    let member_name = try name(bytes, parsed, member)
    let present(method) = try inherent_method_declaration(context, InherentOwner.Slice(element), member, true) else {
        if has_generic_slice_extension_member(context.types.store, context.sources, context.declarations, element, member_name) {
            body.product_demand = present(ProductDemand.GenericSliceMethod(element, member_name, callee.span))
            throw unsupported_reason(callee.span, CheckReason.GenericMethodDemand)
        }
        return none
    }
    let header = read context.declarations[method.module_index].function_headers[method.index]
    let present(receiver_access) = header.method_receiver else { return none }
    let writes = if let interfaces.Receiver.Mut = receiver_access.access { true } else { false }
    // A writable array binding lends a `mut [T]` view of itself.
    let writable_array = writes && (if let ValueType.Array(_) = value { true } else { false }) &&
        (if let present(place) = try checked_place(context, mut body, receiver_id) { place.target.writable } else { false })
    if writes && !writable_array && !is_mutable_slice_value(context, body, receiver_id, value) {
        throw CheckError(CheckPhase.Ownership, receiver_node.span, "mut view requires a mutable place")
    }
    let present(index) = context.declarations[method.module_index].definition_ids[method.index] else { return none }
    present(FunctionId(method.module_index, index))
}

// The `Ext` 55 flag of a bitwise or ordering atomic read-modify-write.
pub parent fn scalar_atomic_mask_op(read spelling: [u8]): u8? {
    if read spelling == b"fetch_and" { present(10u8) } else if read spelling == b"fetch_or" { present(11u8) }
    else if read spelling == b"fetch_xor" { present(12u8) } else if read spelling == b"fetch_nand" { present(13u8) }
    else if read spelling == b"fetch_max" { present(14u8) } else if read spelling == b"fetch_min" { present(15u8) }
    else { none }
}
