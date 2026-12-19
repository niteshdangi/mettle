import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List }
import nylon_foundation.{ Span }
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, Pointee, Scalar }
import super.super.super.checking.patterns.store_patterns.{ collect_tuple_pattern }
import super.super.super.interface_solving.interfaces
import super.super.super.interface_solving.interface_conformance.registration.{ require_interface_proof, require_text_interface_proof }
import super.super.super.{ CheckError, CheckPhase, CheckReason, Context, FunctionDeclaration, GenericMoves, GenericPayload, GenericSignature, GenericType, ValueType, child, name, node, source_file }
import super.super.super.syntax_access.unsupported_reason
import super.super.super.resolution.intrinsics.{ operator_span }
import super.super.specialization.substitution.{ concrete_generic_type }
import super.super.super.checking.places.{ ungroup }
import super.super.super.checking.body_checking.{ expression }
import super.super.super.checking.store_support.{ scalar_to_store }
import super.body_helpers.{ require_call_safety, require_generic_type }
import super.generic_values.{ check_generic_value }
import super.signatures.{ gt_any_product, gt_is_bytes, gt_is_never, gt_is_text, gt_product, gt_read_product, gt_scalar }

pub parent fn check_bare_call<region r>(read context: Context<region r>, read signature: GenericSignature,
    read parameters: Map<List<u8>, usize>, mut moved: GenericMoves, target: FunctionDeclaration,
    arguments: SyntaxNode, span: Span, effect: bool, receiver_root: usize? = none): GenericType throws CheckError {
    let declaration = read context.declarations[target.module_index].function_headers[target.index]
    let present(callee) = declaration.generics.as_view() else { throw unsupported_reason(span, CheckReason.UnsupportedGenericCall) }
    if !callee.implicit_read { throw unsupported_reason(span, CheckReason.UnsupportedGenericCall) }
    try require_call_safety(declaration.unsafe_call, moved.unsafe_context, span)
    let source = source_file(context.sources, target.module_index)
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let caller = read context.declarations[context.owner.module_index].function_headers[context.owner.index]
    let count = (arguments.children.end - arguments.children.begin) as usize
    if count > callee.parameters.len() {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    var loans = Map<usize, bool>()
    if let present(root) = receiver_root { try record_interface_loan(mut loans, root, false, span) }
    for position in 0usize..callee.parameters.len() {
        let formal = node(source.syntax, declaration.parameters[position])
        if position >= count {
            let arity = formal.children.end - formal.children.begin
            if arity == 0u32 || !node(source.syntax, child(source.syntax, formal, arity - 1u32)).kind.is(NodeKind.DefaultValue) {
                throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
            }
            continue
        }
        let argument = child(parsed, arguments, position as u32)
        let at = node(parsed, argument).span
        let required = callee.parameters[position]
        if let GenericType.ReadInterface(bound) = required {
            let present(operation) = formal.operation else { throw unsupported_reason(at, CheckReason.UnsupportedGenericInterfaceArgument) }
            let mode = source.syntax.tokens[operation as usize].span
            let spelling = read source.bytes.as_slice()[mode.begin as usize..mode.end as usize]
            let exclusive = spelling == b"mut"
            if spelling != b"read" && !exclusive { throw unsupported_reason(at, CheckReason.UnsupportedGenericInterfaceArgument) }
            var operand = ungroup(parsed, argument)
            let outer = node(parsed, operand)
            if outer.kind.is(NodeKind.Unary) {
                let op = try operator_span(parsed, outer)
                let prefix = read bytes[op.begin as usize..op.end as usize]
                if prefix != spelling { throw CheckError(CheckPhase.Ownership, at, "interface argument access does not match the parameter") }
                operand = ungroup(parsed, child(parsed, outer, 0u32))
            }
            let actual = node(parsed, operand)
            if !actual.kind.is(NodeKind.Name) {
                if exclusive { throw unsupported_reason(at, CheckReason.UnsupportedGenericInterfaceArgument) }
                let value = try check_generic_value(context, signature, parameters, mut moved, operand, false, false, none, true)
                if gt_is_never(value) { return value }
                if gt_is_text(context.types.store, value) || (if let GenericType.BorrowedText(_) = value { true } else { false }) {
                    try require_text_interface_proof(context.sources, context.declarations, context.package_mounts,
                        context.libraries, bound, at)
                    if let GenericType.BorrowedText(origin) = value {
                        for source in moved.origins[origin].as_slice() { try record_interface_loan(mut loans, source, false, at) }
                    }
                    continue
                }
                throw unsupported_reason(at, CheckReason.UnsupportedGenericInterfaceArgument)
            }
            let binding = try name(bytes, parsed, actual)
            if let present(index) = moved.find_local(binding.as_slice()) {
                let root = signature.parameters.len() + index
                if moved.slots[root] { throw CheckError(CheckPhase.Ownership, at, "generic binding has already been moved", CheckReason.MovedBinding) }
                let value = moved.locals[index].value
                try moved.require_live_view(value, moved.slots.len(), at)
                if exclusive {
                    if !moved.locals[index].writable {
                        throw CheckError(CheckPhase.Ownership, at, "mutable interface forwarding requires a mutable place")
                    }
                    if gt_product(context.types.store, value).is_none() {
                        throw CheckError(CheckPhase.Ownership, at, "cannot borrow a readonly place as mutable")
                    }
                    try moved.require_exclusive_view(root, at)
                }
                let present(product) = gt_any_product(context.types.store, value) else { throw unsupported_reason(at, CheckReason.UnsupportedGenericInterfaceArgument) }
                if let GenericType.BorrowedProduct(_, origin) = value {
                    for source in moved.origins[origin].as_slice() {
                        try record_interface_loan(mut loans, source, false, at)
                    }
                }
                try require_interface_proof(context.types.store, context.sources, context.declarations, context.layouts, context.libraries,
                    bound, interfaces.Target.Product(product), Map<usize, Pointee>(), at)
                try record_interface_loan(mut loans, root, exclusive, at)
                continue
            }
            let present(found) = parameters.get(binding) else { throw unsupported_reason(at, CheckReason.UnsupportedGenericInterfaceArgument) }
            let slot = *found
            if moved.slots[slot] { throw CheckError(CheckPhase.Ownership, at, "generic binding has already been moved", CheckReason.MovedBinding) }
            if let GenericType.Store(tid) = signature.parameters[slot] {
                let dt = DataType.Store(tid)
                if exclusive {
                    let present(op) = node(parsed, caller.parameters[slot]).operation else { throw unsupported_reason(at, CheckReason.UnsupportedGenericInterfaceArgument) }
                    let mode = parsed.tokens[op as usize].span
                    if read bytes[mode.begin as usize..mode.end as usize] != b"mut" {
                        throw CheckError(CheckPhase.Ownership, at, "mutable interface forwarding requires a mutable parameter")
                    }
                }
                if let present(product) = {
                    if let present(p) = context.types.store.read_byte_product_of(dt) { present(p) }
                    else if let present((p, _)) = context.types.store.product_place(dt) { present(p) }
                    else { context.types.store.product_of(dt) }
                } {
                    try require_interface_proof(context.types.store, context.sources, context.declarations, context.layouts, context.libraries,
                        bound, interfaces.Target.Product(product), Map<usize, Pointee>(), at)
                    try record_interface_loan(mut loans, slot, exclusive, at)
                    continue
                }
                if context.types.store.is_text_data(dt) {
                    if exclusive { throw unsupported_reason(at, CheckReason.UnsupportedGenericInterfaceArgument) }
                    try require_text_interface_proof(context.sources, context.declarations, context.package_mounts, context.libraries, bound, at)
                    try record_interface_loan(mut loans, slot, exclusive, at)
                    continue
                }
                if let present(scalar) = dt.scalar() {
                    try require_interface_proof(context.types.store, context.sources, context.declarations, context.layouts, context.libraries,
                        bound, interfaces.Target.Scalar(scalar), Map<usize, Pointee>(), at)
                    try record_interface_loan(mut loans, slot, exclusive, at)
                    continue
                }
                if let present(eid) = context.types.store.enumeration_of(dt) {
                    try require_interface_proof(context.types.store, context.sources, context.declarations, context.layouts, context.libraries,
                        bound, interfaces.Target.Enumeration(eid), Map<usize, Pointee>(), at)
                    try record_interface_loan(mut loans, slot, exclusive, at)
                    continue
                }
                throw unsupported_reason(at, CheckReason.UnsupportedGenericInterfaceArgument)
            }
            let GenericType.ReadInterface(actual_bound) = signature.parameters[slot] else { throw unsupported_reason(at, CheckReason.UnsupportedGenericInterfaceArgument) }
            if actual_bound.module_index != bound.module_index || actual_bound.index != bound.index {
                throw CheckError(CheckPhase.Type, at, "interface argument does not satisfy the required bound")
            }
            if exclusive {
                let present(op) = node(parsed, caller.parameters[slot]).operation else { throw unsupported_reason(at, CheckReason.UnsupportedGenericInterfaceArgument) }
                let mode = parsed.tokens[op as usize].span
                if read bytes[mode.begin as usize..mode.end as usize] != b"mut" {
                    throw CheckError(CheckPhase.Ownership, at, "mutable interface forwarding requires a mutable parameter")
                }
            }
            try record_interface_loan(mut loans, slot, exclusive, at)
            continue
        }
        let expected = gt_scalar(required)
        let actual = try check_generic_value(context, signature, parameters, mut moved, argument, false, false, expected)
        if gt_is_never(actual) { return actual }
        if gt_is_bytes(context.types.store, required), let GenericType.BorrowedBytes(origin) = actual {
            for root in moved.origins[origin].as_slice() { try record_interface_loan(mut loans, root, false, at) }
            continue
        }
        if gt_is_text(context.types.store, required), let GenericType.BorrowedText(origin) = actual,
            let present(op) = formal.operation {
            let mode = source.syntax.tokens[op as usize].span
            if read source.bytes.as_slice()[mode.begin as usize..mode.end as usize] == b"read" {
                for root in moved.origins[origin].as_slice() { try record_interface_loan(mut loans, root, false, at) }
                continue
            }
        }
        if let present(product) = {
            if let GenericType.BorrowedProduct(p, _) = actual { present(p) }
            else { gt_product(context.types.store, actual) }
        } {
            if let present(id) = gt_read_product(context.types.store, required),
                id.module_index == product.module_index && id.index == product.index {
                continue
            }
        }
        try require_generic_type(context.types.store, actual, required, at)
    }
    if !effect {
        if callee.error.is_present() {
            throw CheckError(CheckPhase.Effects, span, "throwing call requires try or capture")
        }
        return callee.result
    }
    let present(error) = callee.error else {
        throw CheckError(CheckPhase.Effects, span, "try/capture requires a typed throwing expression")
    }
    let present(output) = concrete_generic_type(context.types.store, callee.result) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericResult) }
    let present(problem) = concrete_generic_type(context.types.store, error) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericFailure) }
    if context.types.store.is_receiver_borrow(output) || context.types.store.is_receiver_borrow(problem) { throw unsupported_reason(span, CheckReason.UnsupportedGenericCapture) }
    let present(ok) = context.types.store.effect_payload(output) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericCapture) }
    let present(err) = context.types.store.effect_payload(problem) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericFailure) }
    GenericType.CapturedOutcome(GenericPayload.Concrete(ok), GenericPayload.Concrete(err))
}

fn record_interface_loan(mut loans: Map<usize, bool>, slot: usize, exclusive: bool, span: Span): Unit throws CheckError {
    if let present(prior) = loans.get(slot), exclusive || *prior {
        throw CheckError(CheckPhase.Ownership, span, "interface argument conflicts with an earlier argument")
    }
    let _ = loans.insert(slot, exclusive)
}

pub parent fn bind_generic_pattern<region r>(read context: Context<region r>, mut moved: GenericMoves, id: NodeId,
    value: GenericType): Unit throws CheckError {
    let parsed = read context.source.syntax
    let pattern = node(parsed, id)
    if pattern.kind.is(NodeKind.Name) {
        moved.bind(try name(context.source.bytes.as_slice(), parsed, pattern), value)
        return
    }
    if !pattern.kind.is(NodeKind.PatternTuple) { throw unsupported_reason(pattern.span, CheckReason.UnsupportedGenericPattern) }
    let present(product) = gt_product(context.types.store, value) else {
        if let GenericType.Store(vtid) = value, context.types.store.generic_param_slot(vtid).is_present() { throw unsupported_reason(pattern.span, CheckReason.UnsupportedGenericPattern) }
        throw CheckError(CheckPhase.Type, pattern.span, "tuple pattern requires a tuple value")
    }
    var entries = List<(NodeId, ValueType)>()
    var names = Set<List<u8>>()
    try collect_tuple_pattern(context, id, ValueType.Product(product), mut entries, mut names)
    for (binding, field) in entries.as_slice() {
        let leaf = node(parsed, binding)
        if !leaf.kind.is(NodeKind.Name) { continue }
        let ty = match field {
            ValueType.Concrete(scalar) => GenericType.Store(scalar_to_store(scalar)),
            ValueType.Product(product) => GenericType.Store(context.types.store.product_data(product).id()),
            ValueType.Enumeration(id) => GenericType.Store(context.types.store.enumeration_data(id).id()),
            _ => { throw unsupported_reason(leaf.span, CheckReason.UnsupportedGenericPattern) }
        }
        moved.bind(try name(context.source.bytes.as_slice(), parsed, leaf), ty)
    }
}
