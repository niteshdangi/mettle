import alloc.vec.{ List }
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, EffectPayload, OutcomeType, Pointee, Scalar, SliceBacking, SliceElement }
import super.super.super.{ ArrayOperand, Binding, Body, CheckError, CheckPhase, CheckReason, Context, Fact, FunctionId, ValueType }
import super.super.super.{ call_argument, checked_fact, checked_place, child, expression, format_argument, loan_place, name, node, operator_span, product_pointee, readonly_array, record_read_wrappers, require_call_safety, source_file, thin_pointer_access, ungroup }
import super.super.super.syntax_access.unsupported_reason
import super.super.places.{ place_is_borrowed, safe_view_operand }
import super.super.store_support.{ require_value_type, store_scalar, store_unwrap_view, value_is_owned }
import super.super.loans.{ LoanMode }
import super.call_backing.{ declared_mode, move_taken_copies, mut_receiver_backing, read_argument_backing, value_region_parameter, value_with_backing }
import super.static_methods.{ call_backing_for_value }

pub parent fn check_direct_arguments<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    target: FunctionId, arguments: SyntaxNode, first: usize, value_receiver: bool, reachable: bool,
    capturing: bool, scoped_argument: bool, span: Span): (ValueType?, Binding) throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let target_scope = read context.declarations[target.module_index]
    let hdr_idx = target_scope.parameter_owners[target.index]
    let ctor_product = if hdr_idx < target_scope.function_headers.len() {
        target_scope.function_headers[hdr_idx].constructor
    } else { none }
    let target_params = read target_scope.parameters[hdr_idx]
    for position in arguments.children.begin..arguments.children.end {
        let argument = parsed.children[position as usize]
        let item = node(parsed, argument)
        var slot = first + (position - arguments.children.begin) as usize
        if item.kind.is(NodeKind.NamedArgument) {
            let argument_name = node(parsed, child(parsed, item, 0u32))
            let spelling = try name(bytes, parsed, argument_name)
            let present(found) = target_params.get(spelling) else { continue }
            slot = *found
        }
        if declared_mode(context, target, slot, b"read") == present(true) ||
            declared_mode(context, target, slot, b"mut") == present(true) {
            let value = if item.kind.is(NodeKind.NamedArgument) { child(parsed, item, 1u32) } else { argument }
            try super.super.places.require_aligned_view(context, body, value)
        }
    }
    let signature = read context.declarations[target.module_index].functions[target.index]
    let mutable_result = if signature.result_source.is_present(), let present(_) = context.types.store.mut_product_place(signature.result) {
        if let present(initializer) = body.receiver_loan_initializer, initializer.index == id.index {
            true
        } else {
            throw unsupported_reason(span, CheckReason.UnsupportedMutableResult)
        }
    } else { false }
    var result_value = ValueType.from_result(context.types.store, signature.result)
    if first == 1usize, value_region_parameter(result_value) == present(0usize) {
        let callee = node(parsed, child(parsed, node(parsed, id), 0u32))
        let base = child(parsed, callee, 0u32)
        let parameter = signature.parameters[0usize]
        let backing = if context.types.store.is_receiver_borrow(parameter) {
            try read_argument_backing(context, body, base, span)
        } else if context.types.store.mut_product_place(parameter).is_present() {
            mut_receiver_backing(context, body, base)
        } else {
            let present(fact) = checked_fact(body, base) else { throw unsupported_reason(span, CheckReason.UnsupportedCallBacking) }
            let present(actual) = fact.scalar else { throw unsupported_reason(span, CheckReason.UnsupportedCallBacking) }
            let present(backing) = call_backing_for_value(context.types.store, parameter, actual) else {
                throw CheckError(CheckPhase.Type, span, "receiver does not match the region parameter type")
            }
            backing
        }
        let present(resolved) = value_with_backing(result_value, backing) else { throw unsupported_reason(span, CheckReason.UnsupportedCallBacking) }
        result_value = resolved
    } else if first == 1usize, signature.result_source.is_none() || signature.result_source == present(0usize),
        !signature.parameters.is_empty(),
        context.types.store.is_receiver_borrow(signature.parameters[0usize]),
        let present((_, SliceBacking.Anonymous)) = result_value.slice(),
        !body.required_constant && context.owner.index < context.declarations[context.owner.module_index].functions.len() {
        // A slice viewed from a read receiver lives in the storage of the
        // borrowed parameter that the receiver place is rooted at.
        let callee = node(parsed, child(parsed, node(parsed, id), 0u32))
        let base = ungroup(parsed, child(parsed, callee, 0u32))
        if let present(place) = try checked_place(context, mut body, base),
            place.path.root.parameter && !place.borrowed_field,
            context.types.store.is_receiver_borrow(context.declarations[context.owner.module_index].functions[context.owner.index].parameters[place.path.root.index]),
            let present(resolved) = value_with_backing(result_value, SliceBacking.Parameter(place.path.root.index)) {
            result_value = resolved
        }
    }
    let variadic = if let present(symbol) = signature.c_symbol.as_view() { symbol.variadic } else { false }
    try require_call_safety(signature.unsafe_call || variadic, body.unsafe_context, span)
    let callee_source = source_file(context.sources, target.module_index)
    let callee_features = super.super.super.declaration.source_items.function_target_features(
        callee_source.bytes.as_slice(), callee_source.syntax, node(callee_source.syntax, signature.declaration))
    if !callee_features.is_empty() && !body.required_constant &&
        context.owner.index < context.declarations[context.owner.module_index].functions.len() {
        let caller_decl = context.declarations[context.owner.module_index].functions[context.owner.index].declaration
        let caller_features = super.super.super.declaration.source_items.function_target_features(
            context.source.bytes.as_slice(), context.source.syntax, node(context.source.syntax, caller_decl))
        for required in callee_features.as_slice() {
            let req = required.as_slice()
            if super.super.super.declaration.source_items.baseline_target_feature(req) { continue }
            var established = false
            for avail in caller_features.as_slice() {
                if avail.as_slice() == req { established = true; break }
                if avail.as_slice() == b"avx2" && (req == b"avx" || req == b"sse4.2" || req == b"sse4.1" || req == b"ssse3" || req == b"sse3") {
                    established = true; break
                }
                if avail.as_slice() == b"avx" && (req == b"sse4.2" || req == b"sse4.1" || req == b"ssse3" || req == b"sse3") {
                    established = true; break
                }
            }
            if !established {
                throw CheckError(CheckPhase.Feature, span, "target operation/call requires established target feature availability")
            }
        }
    }
    let supplied = (arguments.children.end - arguments.children.begin) as usize + first
    let required = if let present(defaults) = signature.defaults { defaults.first_parameter } else { signature.parameters.len() }
    let arg_count = (arguments.children.end - arguments.children.begin) as usize
    let coroutine_poll = first == 1usize && arg_count == 1usize && signature.parameters.len() == 1usize &&
        context.declarations[target.module_index].async_functions.contains_key(target.index)
    var seen_named = false
    var assigned = List<bool>()
    for _ in 0usize..signature.parameters.len() { assigned.push(false) }
    for ai in 0usize..first {
        if ai < assigned.len() { assigned[ai] = true }
    }
    var resolved_slots = List<usize>()
    for ai in 0usize..arg_count {
        let argument = child(parsed, arguments, ai as u32)
        let arg_span = node(parsed, argument).span
        if node(parsed, argument).kind.is(NodeKind.NamedArgument) {
            seen_named = true
            let nnode = node(parsed, child(parsed, node(parsed, argument), 0u32))
            let arg_span = node(parsed, child(parsed, node(parsed, argument), 1u32)).span
            let present(slot) = target_params.get(try name(bytes, parsed, nnode)) else {
                if let present(product) = ctor_product {
                    let base_id = if let present(app) = context.declarations[product.module_index].products[product.index].application.as_view() {
                        app.origin
                    } else { product }
                    let bname = context.declarations[base_id.module_index].products[base_id.index].name.as_slice()
                    body.detail = alloc.string.from_text("no constructor of '")
                    body.detail.push_str(alloc.string.String.from_utf8_lossy(bname).as_text())
                    body.detail.push_str("' accepts this argument shape")
                    throw CheckError(CheckPhase.Type, span, "no constructor accepts this argument shape")
                }
                throw CheckError(CheckPhase.Type, arg_span, "unknown or excess argument")
            }
            if *slot >= signature.parameters.len() || *slot < first {
                if let present(product) = ctor_product {
                    let base_id = if let present(app) = context.declarations[product.module_index].products[product.index].application.as_view() {
                        app.origin
                    } else { product }
                    let bname = context.declarations[base_id.module_index].products[base_id.index].name.as_slice()
                    body.detail = alloc.string.from_text("no constructor of '")
                    body.detail.push_str(alloc.string.String.from_utf8_lossy(bname).as_text())
                    body.detail.push_str("' accepts this argument shape")
                    throw CheckError(CheckPhase.Type, span, "no constructor accepts this argument shape")
                }
                throw CheckError(CheckPhase.Type, arg_span, "unknown or excess argument")
            }
            if assigned[*slot] {
                throw CheckError(CheckPhase.Type, arg_span, "duplicate argument")
            }
            assigned[*slot] = true
            resolved_slots.push(*slot)
        } else {
            if seen_named {
                throw CheckError(CheckPhase.Type, arg_span, "positional arguments must precede named arguments")
            }
            let slot = first + ai
            if !variadic && !coroutine_poll && slot >= signature.parameters.len() {
                if let present(product) = ctor_product {
                    let base_id = if let present(app) = context.declarations[product.module_index].products[product.index].application.as_view() {
                        app.origin
                    } else { product }
                    let bname = context.declarations[base_id.module_index].products[base_id.index].name.as_slice()
                    body.detail = alloc.string.from_text("no constructor of '")
                    body.detail.push_str(alloc.string.String.from_utf8_lossy(bname).as_text())
                    body.detail.push_str("' accepts this argument shape")
                    throw CheckError(CheckPhase.Type, span, "no constructor accepts this argument shape")
                }
                throw CheckError(CheckPhase.Type, arg_span, "unknown or excess argument")
            }
            if slot < assigned.len() { assigned[slot] = true }
            resolved_slots.push(slot)
        }
    }
    for req in first..required {
        if req < assigned.len() && !assigned[req] {
            if let present(product) = ctor_product {
                let base_id = if let present(app) = context.declarations[product.module_index].products[product.index].application.as_view() {
                    app.origin
                } else { product }
                let bname = context.declarations[base_id.module_index].products[base_id.index].name.as_slice()
                body.detail = alloc.string.from_text("no constructor of '")
                body.detail.push_str(alloc.string.String.from_utf8_lossy(bname).as_text())
                body.detail.push_str("' accepts this argument shape")
                throw CheckError(CheckPhase.Type, span, "no constructor accepts this argument shape")
            }
            for entry in target_params {
                if entry.value == req {
                    body.detail = alloc.string.from_text("missing required argument '")
                    body.detail.push_str(alloc.string.String.from_utf8_lossy(entry.key.as_slice()).as_text())
                    body.detail.push_str("'")
                    break
                }
            }
            throw CheckError(CheckPhase.Type, span, "function argument count does not match its parameters")
        }
    }
    // Keep the argument chosen by parameter resolution. A named argument
    // need not occupy the same position as its source parameter.
    let origin = if signature.result_source.is_present() { signature.result_source }
        else { context.types.store.region_parameter_of(signature.result) }
    if let present(source) = origin {
        if first == 1usize && source == 0usize {
            let callee = node(parsed, child(parsed, node(parsed, id), 0u32))
            let _ = body.view_arguments.insert((id.index + 0u32, 0usize), child(parsed, callee, 0u32))
        }
        for ai in 0usize..resolved_slots.len() {
            let slot = resolved_slots[ai]
            if slot != source {
                let present(group) = context.declarations[target.module_index].view_sources.get(signature.declaration.index) else { continue }
                if !group.contains(slot) { continue }
            }
            let argument = child(parsed, arguments, ai as u32)
            let actual = if node(parsed, argument).kind.is(NodeKind.NamedArgument) {
                child(parsed, node(parsed, argument), 1u32)
            } else { argument }
            let _ = body.view_arguments.insert((id.index + 0u32, slot), actual)
        }
    }
    var completes = true
    var format_slot = 0usize
    for index in first..supplied {
        let argument = child(parsed, arguments, (index - first) as u32)
        let span = node(parsed, argument).span
        let param_index = resolved_slots[index - first]
        if param_index >= signature.parameters.len() {
            if node(parsed, argument).kind.is(NodeKind.NamedArgument) {
                throw CheckError(CheckPhase.Type, span, "unknown or excess argument")
            }
            let arg_expr = if coroutine_poll && node(parsed, argument).kind.is(NodeKind.Modifier) {
                child(parsed, node(parsed, argument), 0u32)
            } else { argument }
            let actual = try expression(context, mut body, arg_expr, reachable && completes)
            if let present(value) = actual {
                if !coroutine_poll { body.c_varargs.push((span, value)) }
            } else { completes = false }
            continue
        }
        let parameter = signature.parameters[param_index]
        if let present((SliceElement.Product(product), origin)) = context.types.store.slice_of(parameter),
            let present(literal) = try readonly_array(context.source, argument) {
            if signature.error.is_present() || signature.result.is_scalar(Scalar.Never) ||
                signature.c_symbol.is_present() || supplied != signature.parameters.len() {
                throw unsupported_reason(span, CheckReason.UnsupportedArrayArgument)
            }
            let scoped = if let SliceBacking.Parameter(source) = origin {
                if !scoped_argument || context.types.store.region_parameter_of(signature.result) != present(source) {
                    throw CheckError(CheckPhase.Region, span, "array backing must stay within its enclosing consuming call")
                }
                true
            } else { false }
            let array = node(parsed, literal)
            let count = (array.children.end - array.children.begin) as usize
            if count == 0usize { throw CheckError(CheckPhase.Type, array.span, "cannot infer element type of empty array") }
            let present(layout) = context.layouts[product.module_index][product.index].layout else { throw unsupported_reason(span, CheckReason.UnsupportedArrayArgument) }
            if !layout.array_fits(count) {
                throw CheckError(CheckPhase.Type, array.span, "array size exceeds target address space")
            }
            let expected = ValueType.Product(product)
            var evaluated = true
            for position in array.children.begin..array.children.end {
                let element = parsed.children[position as usize]
                let actual = try expression(context, mut body, element, reachable && completes && evaluated,
                    false, false, present(expected))
                try require_value_type(context, mut body, actual, expected, node(parsed, element).span)
                evaluated = evaluated && actual.is_present()
            }
            let tracked = if scoped {
                let backing = SliceBacking.Temporary(literal.index)
                let ValueType.RegionProduct(descriptor, _) = result_value else { throw unsupported_reason(span, CheckReason.UnsupportedCallBacking) }
                result_value = ValueType.RegionProduct(descriptor, backing)
                ValueType.TrackedSlice(SliceElement.Product(product), backing)
            } else { ValueType.TrackedSlice(SliceElement.Product(product), SliceBacking.Anonymous) }
            let result = if evaluated { present(tracked) } else { none }
            let binding = if scoped { Binding.ScopedArray(literal) } else { Binding.ArrayArgument(literal) }
            body.record(argument, Fact(result, present(binding), none))
            completes = completes && evaluated
            continue
        }
        if let present(source) = context.types.store.region_parameter_of(parameter) {
            let consumes_descriptor = if let present((_, SliceBacking.Parameter(_))) = context.types.store.region_product_of(parameter) { true } else { false }
            let param_wants_mut_bytes = context.types.store.mutable_bytes_of(parameter).is_present()
            let param_wants_read_bytes = if let present((SliceElement.Byte, _)) = context.types.store.tracked_slice_of(parameter) { true } else { false }
            let actual = if format_slot < signature.format_parameters.len() && signature.format_parameters[format_slot] == index {
                format_slot += 1usize
                try format_argument(context, mut body, argument, parameter)
            } else {
                var operand = argument
                if consumes_descriptor {
                    let outer = node(parsed, ungroup(parsed, argument))
                    if outer.kind.is(NodeKind.Unary) {
                        let access = try operator_span(parsed, outer)
                        if read bytes[access.begin as usize..access.end as usize] == b"read" {
                            operand = child(parsed, outer, 0u32)
                        }
                    }
                }
                let param_byte_view = context.types.store.is_byte_view_data(parameter)
                let value = try expression(context, mut body, operand, reachable && completes, param_byte_view,
                    false, present(ValueType.from_data(context.types.store, parameter)), false, false, false, consumes_descriptor,
                    if param_byte_view { ArrayOperand.ReadArgument } else { ArrayOperand.None })
                record_read_wrappers(mut body, parsed, argument, operand, value)
                value
            }
            if let present(value) = actual {
                var resolved_backing = call_backing_for_value(context.types.store, parameter, value)
                if resolved_backing.is_none() && (param_wants_read_bytes || param_wants_mut_bytes) {
                    let is_u8_array = match value {
                        ValueType.Array(a) => a.element.is(Scalar.U8),
                        ValueType.Store(tid) => {
                            if let present((etid, _)) = context.types.store.array_parts(store_unwrap_view(context, tid).0) {
                                if let present(Scalar.U8) = store_scalar(etid) { true } else { false }
                            } else { false }
                        },
                        _ => false
                    }
                    if is_u8_array {
                        var base_expr = ungroup(parsed, argument)
                        let outer_arg = node(parsed, base_expr)
                        if outer_arg.kind.is(NodeKind.Unary),
                            let success(op) = capture operator_span(parsed, outer_arg) {
                            let op_bytes = read bytes[op.begin as usize..op.end as usize]
                            if op_bytes == b"read" || op_bytes == b"mut" {
                                base_expr = ungroup(parsed, child(parsed, outer_arg, 0u32))
                            }
                        }
                        if let present(place) = try checked_place(context, mut body, base_expr) {
                            if param_wants_mut_bytes && (!place.target.writable || place.read_only) {
                                throw CheckError(CheckPhase.Ownership, span, "mut view requires a mutable place")
                            }
                            let mode = if param_wants_mut_bytes { LoanMode.Exclusive } else { LoanMode.Shared }
                            try loan_place(mut body, place, argument, base_expr, span, reachable && completes, mode)
                            let view = if param_wants_mut_bytes {
                                ValueType.MutableBytes(SliceBacking.Anonymous)
                            } else {
                                ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)
                            }
                            body.record(argument, Fact(present(view), present(Binding.ByteArrayArgument(param_wants_mut_bytes, none)), none))
                            resolved_backing = present(SliceBacking.Anonymous)
                        }
                    }
                }
                let present(backing) = resolved_backing else {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the region parameter type")
                }
                if let SliceBacking.Temporary(_) = backing, supplied != signature.parameters.len() {
                    throw unsupported_reason(span, CheckReason.UnsupportedCallBacking)
                }
                if value_region_parameter(result_value) == present(source) {
                    if let SliceBacking.Temporary(_) = backing, !scoped_argument {
                        throw CheckError(CheckPhase.Region, span, "array-backed result escapes the consuming call")
                    }
                    let present(resolved) = value_with_backing(result_value, backing) else { throw unsupported_reason(span, CheckReason.UnsupportedCallBacking) }
                    result_value = resolved
                }
            }
            completes = completes && actual.is_present()
            continue
        }
        let scoped_bytes = supplied == signature.parameters.len() &&
            !context.types.store.is_receiver_borrow(signature.result) && context.types.store.region_backing_of(signature.result).is_none()
        // A `take` parameter consumes its argument even for Copy elements indexed out of a viewed place.
        if declared_mode(context, target, param_index + 0usize, b"take") == present(true) {
            var arg_inner = ungroup(parsed, argument)
            let arg_outer = node(parsed, arg_inner)
            if arg_outer.kind.is(NodeKind.Unary),
                let success(op) = capture operator_span(parsed, arg_outer),
                read bytes[op.begin as usize..op.end as usize] == b"take" {
                arg_inner = ungroup(parsed, child(parsed, arg_outer, 0u32))
            }
            let arg_node = node(parsed, arg_inner)
            if arg_node.kind.is(NodeKind.Index) && !node(parsed, child(parsed, arg_node, 1u32)).kind.is(NodeKind.Range) {
                let idx_base = ungroup(parsed, child(parsed, arg_node, 0u32))
                if let present(place) = try checked_place(context, mut body, idx_base) {
                    let viewed_base = (try place_is_borrowed(context, body, idx_base, place)) ||
                        (try safe_view_operand(context, body, idx_base)) ||
                        match place.target.scalar {
                        present(ValueType.TrackedSlice(_, _) | ValueType.MutableBytes(_) | ValueType.ReadProduct(_) | ValueType.ReadByteProduct(_) | ValueType.ByteSlicePointer(_)) => true,
                        present(ValueType.Store(tid)) => context.types.store.is_view(tid) || context.types.store.is_slice(tid),
                        _ => false
                    }
                    if viewed_base {
                        let copy_elem = !value_is_owned(context, present(ValueType.from_data(context.types.store, parameter)))
                        if copy_elem {
                            throw CheckError(CheckPhase.Ownership, arg_node.span,
                                "cannot move out of a viewed place; a `take` argument consumes its value, so copy it into a binding first")
                        }
                        throw CheckError(CheckPhase.Ownership, arg_node.span, "cannot move out of a viewed place")
                    }
                }
            }
        }
        // Only `take` consumes; other arguments borrow a value that needs no drop.
        let borrowed = if let present(product) = context.types.store.product_of(parameter) {
            declared_mode(context, target, param_index + 0usize, b"take") == present(false) &&
                context.declarations[product.module_index].products[product.index].destructor_function.is_none()
        } else { false }
        completes = (try call_argument(context, mut body, argument, reachable && completes, parameter, scoped_bytes, borrowed)) && completes
        // `mut xs: [T]` shares the tracked slice type of `read xs: [T]`: only a mutable slice is passed to it.
        if context.types.store.tracked_slice_of(parameter).is_present() &&
            declared_mode(context, target, param_index + 0usize, b"mut") == present(true) {
            let slice_operand = ungroup(parsed, argument)
            if let present(fact) = checked_fact(body, slice_operand),
                let present(ValueType.TrackedSlice(element, backing)) = fact.scalar,
                !super.super.store_support.is_mutable_slice_value(context, body, slice_operand, ValueType.TrackedSlice(element, backing)) {
                // `mut xs` passes the slice that `xs` names.
                var inner_mutable = false
                let outer_slice = node(parsed, slice_operand)
                if outer_slice.kind.is(NodeKind.Unary),
                    let success(op) = capture operator_span(parsed, outer_slice),
                    read bytes[op.begin as usize..op.end as usize] == b"mut" {
                    let inner_slice = ungroup(parsed, child(parsed, outer_slice, 0u32))
                    inner_mutable = super.super.store_support.is_mutable_slice_value(context, body, inner_slice, ValueType.TrackedSlice(element, backing))
                }
                if !inner_mutable {
                    throw CheckError(CheckPhase.Ownership, span, "a mut slice parameter requires a mutable slice")
                }
            }
        }
        if context.types.store.is_receiver_borrow(parameter) && value_region_parameter(result_value) == present(param_index) {
            let backing = try read_argument_backing(context, body, argument, span)
            let present(resolved) = value_with_backing(result_value, backing) else { throw unsupported_reason(span, CheckReason.UnsupportedCallBacking) }
            result_value = resolved
        }
    }
    if reachable && completes {
        var inputs = List<(usize, NodeId, DataType)>()
        if first == 1usize && !signature.parameters.is_empty() {
            let callee = node(parsed, child(parsed, node(parsed, id), 0u32))
            inputs.push((0usize, child(parsed, callee, 0u32), signature.parameters[0usize]))
        }
        for ai in 0usize..resolved_slots.len() {
            let slot = resolved_slots[ai]
            if slot >= signature.parameters.len() { continue }
            let arg = child(parsed, arguments, ai as u32)
            let actual = if node(parsed, arg).kind.is(NodeKind.NamedArgument) {
                child(parsed, node(parsed, arg), 1u32)
            } else { arg }
            inputs.push((slot, actual, signature.parameters[slot]))
        }
        if reachable { try move_taken_copies(context, mut body, target, inputs) }
    }
    if mutable_result && reachable && completes {
        let present(source) = origin else { throw unsupported_reason(span, CheckReason.UnsupportedMutableResult) }
        let present(actual) = body.view_arguments.get((id.index, source)) else { throw unsupported_reason(span, CheckReason.UnsupportedMutableResult) }
        let argument = node(parsed, ungroup(parsed, *actual))
        let operand = if argument.kind.is(NodeKind.Unary) {
            let access = try operator_span(parsed, argument)
            if read bytes[access.begin as usize..access.end as usize] != b"mut" { throw unsupported_reason(access, CheckReason.UnsupportedMutableResult) }
            ungroup(parsed, child(parsed, argument, 0u32))
        } else if first == 1usize && source == 0usize { ungroup(parsed, *actual) }
        else { throw unsupported_reason(argument.span, CheckReason.UnsupportedMutableResult) }
        let present(place) = try checked_place(context, mut body, operand) else { throw unsupported_reason(argument.span, CheckReason.UnsupportedMutableResult) }
        if !place.path.root.parameter && body.receiver_loan_locals.contains(place.path.root.index) {
            throw unsupported_reason(argument.span, CheckReason.UnsupportedMutableResult)
        }
        try loan_place(mut body, place, operand, operand, argument.span, reachable, LoanMode.Exclusive, false)
    }
    let binding = if let present(error) = signature.error {
        if capturing {
            let ok = if let present(p) = context.types.store.effect_payload(signature.result) { p }
                else if let present((rp, _)) = context.types.store.region_product_of(signature.result) {
                    EffectPayload.Value(nylon_types.CopyPayload.Product(rp))
                }
                else if signature.result.is_scalar(Scalar.Never) { EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.Never)) }
                else { throw unsupported_reason(span, CheckReason.UnsupportedEffectPayload) }
            let err = if let present(p) = context.types.store.effect_payload(error) { p }
                else if error.is_scalar(Scalar.Never) { EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.Unit)) }
                else if let present((ep, _)) = context.types.store.region_product_of(error) {
                    EffectPayload.Value(nylon_types.CopyPayload.Product(ep))
                }
                else { throw unsupported_reason(span, CheckReason.UnsupportedEffectPayload) }
            if let EffectPayload.BorrowedBytes = ok {
                let diagnostic = CheckError(CheckPhase.Region, span, "capture of a borrowed receiver slice requires an immediate match")
                let present(scoped) = body.scoped_slice_capture else { throw diagnostic }
                if first != 1usize || scoped.index != id.index { throw diagnostic }
                let callee = node(parsed, child(parsed, node(parsed, id), 0u32))
                let receiver_id = child(parsed, callee, 0u32)
                let present(place) = try checked_place(context, mut body, receiver_id) else {
                    throw CheckError(CheckPhase.Region, span, "captured receiver slice requires a stable receiver place")
                }
            }
            let outcome = OutcomeType(ok, err)
            let result = if completes { present(ValueType.Outcome(outcome)) } else { none }
            return (result, Binding.CaptureCall(target, outcome, value_receiver))
        }
        if !body.propagating {
            throw CheckError(CheckPhase.Effects, span, "throwing call requires try or capture")
        }
        try body.add_effect(error, span)
        Binding.ThrowingCall(target, error, value_receiver)
    } else if value_receiver { Binding.ValueReceiverCall(target) } else { Binding.Function(target) }
    let result = if completes && !signature.result.is_scalar(Scalar.Never) {
        let target_scope = read context.declarations[target.module_index]
        let hdr_idx_opt: usize? = {
            let guess = target_scope.parameter_owners[target.index]
            if guess < target_scope.definition_ids.len(), target_scope.definition_ids[guess] == present(target.index) {
                present(guess)
            } else {
                var found_hi: usize? = none
                for hi in 0usize..target_scope.definition_ids.len() {
                    if target_scope.definition_ids[hi] == present(target.index) { found_hi = present(hi); break }
                }
                found_hi
            }
        }
        let is_ctor = if let present(hdr_idx) = hdr_idx_opt {
            hdr_idx < target_scope.function_headers.len() && target_scope.function_headers[hdr_idx].constructor.is_present()
        } else { false }
        var res_val = if is_ctor, let present(p) = context.types.store.mut_product_place(signature.result) {
            ValueType.Product(p)
        } else { result_value }
        if let ValueType.Store(rtid) = res_val,
            let present(pt) = context.types.store.thin_pointer_parts(rtid),
            let Pointee.Scalar(Scalar.U8 | Scalar.Usize) = pt.pointee {
            if let present(hdr_idx) = hdr_idx_opt, hdr_idx < target_scope.function_headers.len() {
                let target_src = source_file(context.sources, target.module_index)
                let target_parsed = read target_src.syntax
                let target_bytes = target_src.bytes.as_slice()
                let res_ann = node(target_parsed, target_scope.function_headers[hdr_idx].result)
                if res_ann.kind.is(NodeKind.TypePointer) && res_ann.children.end > res_ann.children.begin {
                    let inner_ann = node(target_parsed, child(target_parsed, res_ann, 0u32))
                    if inner_ann.kind.is(NodeKind.TypePointer) && inner_ann.children.end > inner_ann.children.begin {
                        let inner_acc = try thin_pointer_access(target_bytes, target_parsed, inner_ann)
                        let inner_pt_node = node(target_parsed, child(target_parsed, inner_ann, 0u32))
                        let target_mounts = read context.package_mounts[context.sources[target.module_index].package_index]
                        let inner_pt = if inner_pt_node.kind.is(NodeKind.TypePointer) || inner_pt_node.kind.is(NodeKind.TypeCallable) ||
                            inner_pt_node.kind.is(NodeKind.TypeSlice) || inner_pt_node.kind.is(NodeKind.TypeErased) {
                            Pointee.Scalar(Scalar.U8)
                        } else {
                            try product_pointee(context.sources, context.declarations, target_mounts, context.libraries,
                                target.module_index, none, inner_pt_node)
                        }
                        res_val = ValueType.DoublePointer(pt.access, nylon_types.ThinPointer(inner_acc, inner_pt))
                    } else if inner_ann.kind.is(NodeKind.TypeName),
                        let present(subs) = target_scope.member_substitutions.get(target.index) {
                        let sp = read target_bytes[inner_ann.span.begin as usize..inner_ann.span.end as usize]
                        if let present(found_sub) = subs.get(sp.to_vec()),
                            let present(sub_pt) = context.types.store.thin_pointer_parts(found_sub.id()) {
                            res_val = ValueType.DoublePointer(pt.access, sub_pt)
                        }
                    }
                }
            }
        }
        present(res_val)
    } else { none }
    (result, binding)
}
