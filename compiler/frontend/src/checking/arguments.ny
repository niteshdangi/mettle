import alloc.string.String;
import alloc.vec.List;
import core.iter.Iterator;
import nylon_foundation.Span;
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode };
import nylon_types.{ DataType, FieldType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement, TypeId };
import nylon_types.TypeIdentity;
import super.patterns.branch_joining.{ coerce_placeholder_value }
import super.loans.LoanMode;
import super.super.{ ArrayOperand, Binding, Body, CellSource, CheckError, CheckPhase, CheckReason, ConstantType, Context, Fact, FunctionId, GenericArgument, GenericType, MutArgument,
    NominalType, SourceFile, Specialization, SpecializationArguments, SpecializedEffect, ValueType, child, name, node, require_type, source_file };
import super.super.syntax_access.unsupported_reason
import super.super.types.nominal_types.product_member;
import super.super.generics.generic_bodies.body_helpers.{ dependent_constructor_field, require_call_safety }
import super.super.resolution.name_lookup.{ constant_target, constructor_target, declared_module, function_target, inside_module };
import super.super.resolution.intrinsics.operator_span;
import super.super.generics.obligations.nominal_bound;
import super.places.{ checked_fact, checked_place, loan_place, optional_cell_source, product_field_index, ungroup };
import super.body_checking.expression;
import super.erasure.{ erased_argument, store_erased_shape };
import super.store_support.{ mode_is_mut, require_value_type, store_enum_id, store_generic_arg, store_index_info, store_is_bytes, store_is_text, store_product_id, store_scalar, store_unify, store_unwrap_view, value_type_to_store_id };

internal fn format_literal_choice(read parsed: Parsed, id: NodeId): bool {
    let item = node(parsed, id)
    if item.kind.is(NodeKind.Text) { return true }
    let count = item.children.end - item.children.begin
    if (item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.Block)) && count == 1u32 {
        let inner = child(parsed, item, 0u32)
        return !node(parsed, inner).semicolon && format_literal_choice(parsed, inner)
    }
    item.kind.is(NodeKind.If) && count == 3u32 &&
        format_literal_choice(parsed, child(parsed, item, 1u32)) &&
        format_literal_choice(parsed, child(parsed, item, 2u32))
}

fn mark_format_choice<region r>(read context: Context<region r>, mut body: Body,
    id: NodeId, expected: DataType, value: ValueType): Unit throws CheckError {
    let parsed = read context.source.syntax
    let item = node(parsed, id)
    if item.kind.is(NodeKind.Text) {
        let _ = try format_argument(context, mut body, id, expected)
        return
    }
    if item.kind.is(NodeKind.If) {
        try mark_format_choice(context, mut body, child(parsed, item, 1u32), expected, value)
        try mark_format_choice(context, mut body, child(parsed, item, 2u32), expected, value)
    } else {
        try mark_format_choice(context, mut body, child(parsed, item, 0u32), expected, value)
    }
    let binding = if let present(fact) = checked_fact(body, id) { fact.binding } else { none }
    body.record(id, Fact(present(value), binding, none))
}

fn format_message_product<region r>(read context: Context<region r>, expected: DataType, span: Span): ProductId throws CheckError {
    if let present(message) = context.types.store.product_of(expected) { return message }
    if let present((message, _)) = context.types.store.region_product_of(expected) { return message }
    if let present(core_root) = context.libraries.get(b"core".to_vec()),
        let present(fmt_mod) = declared_module(context.sources, *core_root, b"fmt".to_vec()),
        let present(found_message) = context.declarations[fmt_mod.index].type_names.get(b"Message".to_vec()),
        let NominalType.Product(message) = *found_message {
        message
    } else {
        throw CheckError(CheckPhase.Signature, span, "a 'format' parameter must have type core.fmt.Message")
    }
}

internal fn format_argument<region r>(read context: Context<region r>, mut body: Body,
    argument: NodeId, expected: DataType): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    var cursor = argument
    var wrappers = List<NodeId>()
    while true {
        let item = node(parsed, cursor)
        if item.kind.is(NodeKind.NamedArgument) && item.children.end - item.children.begin == 2u32 {
            wrappers.push(cursor)
            cursor = child(parsed, item, 1u32)
            continue
        }
        if !(item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.Block)) ||
            item.children.end - item.children.begin != 1u32 { break }
        let inner = child(parsed, item, 0u32)
        if item.kind.is(NodeKind.Block) && node(parsed, inner).semicolon { break }
        wrappers.push(cursor)
        cursor = inner
    }
    let item = node(parsed, cursor)
    if item.kind.is(NodeKind.Name) {
        let spelling = try name(context.source.bytes.as_slice(), parsed, item)
        if let present(found) = context.resolve(body, spelling), context.format_parameter(found.binding) {
            body.record(cursor, Fact(found.scalar, present(found.binding), none))
            for wrapper in wrappers.as_slice() { body.record(wrapper, Fact(found.scalar, none, none)) }
            return found.scalar
        }
    }
    let message = try format_message_product(context, expected, item.span)
    if item.kind.is(NodeKind.Interpolation) || item.kind.is(NodeKind.Text) {
        let scope = message.module_index
        let functions = read context.declarations[scope]
        var hole_count = 0usize
        if item.kind.is(NodeKind.Interpolation) {
            for index in item.children.begin..item.children.end {
                let part = node(parsed, parsed.children[index as usize])
                if part.kind.is(NodeKind.FormatHole) && part.children.end > part.children.begin {
                    hole_count += 1usize
                }
            }
        }
        if hole_count > 0usize {
            let present(msg_decl_idx) = functions.names.get(b"message".to_vec()) else { throw unsupported_reason(item.span, CheckReason.UnsupportedFormatProtocol) }
            let present(tf_decl_idx) = functions.names.get(b"text_field".to_vec()) else { throw unsupported_reason(item.span, CheckReason.UnsupportedFormatProtocol) }
            let present(piece_decl_idx) = functions.names.get(b"piece".to_vec()) else { throw unsupported_reason(item.span, CheckReason.UnsupportedFormatProtocol) }
            let present(rs_decl_idx) = functions.names.get(b"render_sized".to_vec()) else { throw unsupported_reason(item.span, CheckReason.UnsupportedFormatProtocol) }
            let rs_decl = super.super.FunctionDeclaration(scope, *rs_decl_idx)
            let present(msg_idx) = functions.definition_ids[*msg_decl_idx] else { throw unsupported_reason(item.span, CheckReason.UnsupportedFormatProtocol) }
            let present(tf_idx) = functions.definition_ids[*tf_decl_idx] else { throw unsupported_reason(item.span, CheckReason.UnsupportedFormatProtocol) }
            let present(piece_idx) = functions.definition_ids[*piece_decl_idx] else { throw unsupported_reason(item.span, CheckReason.UnsupportedFormatProtocol) }
            let present(field_prod) = context.types.store.product_of(functions.functions[tf_idx].result) else { throw unsupported_reason(item.span, CheckReason.UnsupportedFormatProtocol) }
            let err_ty = if let present(found_err) = functions.type_names.get(b"Error".to_vec()),
                let NominalType.Product(ep) = *found_err {
                present(context.types.store.product_data(ep))
            } else { none }
            for index in item.children.begin..item.children.end {
                let part_id = parsed.children[index as usize]
                let part = node(parsed, part_id)
                if part.kind.is(NodeKind.FormatHole) && part.children.end > part.children.begin {
                    let hole_expr = child(parsed, part, 0u32)
                    let actual = try expression(context, mut body, hole_expr, true, false, false, none, false, false, true)
                    body.record(part_id, Fact(none, none, none))
                    if let present(val) = actual {
                        let gen_arg: GenericArgument? = match val {
                            ValueType.Text(_) | ValueType.ReadByteProduct(_) => none,
                            ValueType.Integer(_) => {
                                let sc = body.integers.known(val).or(Scalar.I32)
                                try require_type(context.types.store, mut body, actual, ValueType.Concrete(sc), node(parsed, hole_expr).span)
                                if let present(tid) = value_type_to_store_id(context.types.store, body.integers, ValueType.Concrete(sc)) {
                                    present(GenericArgument.Store(tid))
                                } else { none }
                            },
                            ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.MutReceiverResult(p) | ValueType.RegionProduct(p, _) => {
                                let is_byte_display = context.layouts[p.module_index][p.index].fields.len() == 1usize &&
                                    (if let present((bp, 0usize, PointerAccess.Read)) = context.types.store.field_region_product_of(context.layouts[p.module_index][p.index].fields[0usize].field_type) {
                                        context.layouts[bp.module_index][bp.index].layout.is_none()
                                    } else { false })
                                if context.declarations[p.module_index].products[p.index].name.as_slice() == b"String" || is_byte_display { none }
                                else if let present(tid) = value_type_to_store_id(context.types.store, body.integers, val) {
                                    present(GenericArgument.Store(tid))
                                } else { none }
                            },
                            ValueType.Store(tid) => {
                                if store_is_text(context, tid) { none }
                                else { present(GenericArgument.Store(tid)) }
                            },
                            ValueType.Concrete(_) | ValueType.Enumeration(_) | ValueType.Optional(_) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) => {
                                if let present(tid) = value_type_to_store_id(context.types.store, body.integers, val) {
                                    present(GenericArgument.Store(tid))
                                } else { throw unsupported_reason(node(parsed, hole_expr).span, CheckReason.UnsupportedFormatValue) }
                            },
                            _ => throw unsupported_reason(node(parsed, hole_expr).span, CheckReason.UnsupportedFormatValue)
                        }
                        if let present(ga) = gen_arg {
                            body.specializations.push(Specialization(part_id, rs_decl,
                                SpecializationArguments.Explicit(alloc.vec.from_array([ga]), present(DataType.from_scalar(Scalar.Unit)), err_ty, none, none),
                                SpecializedEffect.FunctionAddress))
                        }
                    }
                }
            }
            let site = 0x8000_0000u32 | cursor.index
            let value = present(ValueType.RegionProduct(message, SliceBacking.Temporary(site)))
            body.record(cursor, Fact(value, present(Binding.FormatRecipe(FunctionId(scope, msg_idx),
                FunctionId(scope, tf_idx), FunctionId(scope, piece_idx), field_prod)), none))
            for wrapper in wrappers.as_slice() { body.record(wrapper, Fact(value, none, none)) }
            return value
        }
        let declaration = try function_target(context, scope, b"literal".to_vec(), item.span)
        if declaration.module_index != scope { throw unsupported_reason(item.span, CheckReason.UnsupportedFormatProtocol) }
        let present(index) = functions.definition_ids[declaration.index] else { throw unsupported_reason(item.span, CheckReason.UnsupportedFormatProtocol) }
        let literal = read functions.functions[index]
        if !literal.exported || !literal.unsafe_call || literal.error.is_present() || literal.track_caller ||
            literal.parameters.len() != 1usize ||
            !(if let present(SliceBacking.Parameter(0usize)) = context.types.store.text_backing_of(literal.parameters[0usize]) { true } else { false }) ||
            !(if let present((msg, SliceBacking.Parameter(0usize))) = context.types.store.region_product_of(literal.result) { msg.is(message) } else { false }) {
            throw unsupported_reason(item.span, CheckReason.UnsupportedFormatProtocol)
        }
        let value = present(ValueType.RegionProduct(message, SliceBacking.Static))
        body.record(cursor, Fact(value, present(Binding.FormatLiteral(FunctionId(scope, index))), none))
        for wrapper in wrappers.as_slice() { body.record(wrapper, Fact(value, none, none)) }
        return value
    }
    if item.kind.is(NodeKind.Unsafe) && item.children.end - item.children.begin == 1u32 {
        let outer = body.unsafe_context
        body.unsafe_context = true
        let inner = try format_argument(context, mut body, child(parsed, item, 0u32), expected)
        body.unsafe_context = outer
        body.record(cursor, Fact(inner, none, none))
        for wrapper in wrappers.as_slice() { body.record(wrapper, Fact(inner, none, none)) }
        return inner
    }
    if item.kind.is(NodeKind.Block) && item.children.end > item.children.begin {
        let mark = body.shadows.len()
        var active = true
        let count = item.children.end - item.children.begin
        for pos in 0u32..(count - 1u32) {
            let stmt = child(parsed, item, pos)
            active = (try expression(context, mut body, stmt, active)).is_present()
        }
        let tail = child(parsed, item, count - 1u32)
        let result = if node(parsed, tail).semicolon {
            let _ = try expression(context, mut body, tail, active)
            throw CheckError(CheckPhase.Type, item.span, "an f-string can only be passed to a 'format' parameter")
        } else {
            try format_argument(context, mut body, tail, expected)
        }
        body.restore_scope(mark)
        body.record(cursor, Fact(result, none, none))
        for wrapper in wrappers.as_slice() { body.record(wrapper, Fact(result, none, none)) }
        return result
    }
    if item.kind.is(NodeKind.If) && format_literal_choice(parsed, cursor) {
        let original = try expression(context, mut body, cursor, true)
        if let present(ty) = original, ty.is_text() {
            let result = ValueType.RegionProduct(message, SliceBacking.Static)
            try mark_format_choice(context, mut body, cursor, expected, result)
            for wrapper in wrappers.as_slice() { body.record(wrapper, Fact(present(result), none, none)) }
            return present(result)
        }
        throw unsupported_reason(item.span, CheckReason.UnsupportedFormatChoice)
    }
    if item.kind.is(NodeKind.If) && item.children.end - item.children.begin == 3u32 {
        let cond_id = child(parsed, item, 0u32)
        let cond_ty = try expression(context, mut body, cond_id, true, false, true)
        if let present(value) = cond_ty, !store_unify(context, mut body, value, ValueType.Concrete(Scalar.Bool)) {
            throw CheckError(CheckPhase.Type, node(parsed, cond_id).span, "if condition must be bool")
        }
        let left = try format_argument(context, mut body, child(parsed, item, 1u32), expected)
        let right = try format_argument(context, mut body, child(parsed, item, 2u32), expected)
        let joined = match (left, right) {
            (present(ValueType.RegionProduct(m1, b1)), present(ValueType.RegionProduct(m2, b2))) => {
                if !m1.is(m2) { throw CheckError(CheckPhase.Type, item.span, "if branches must have the same result type") }
                let backing = if let present(common) = b1.common(b2) { common } else { SliceBacking.Anonymous }
                present(ValueType.RegionProduct(m1, backing))
            },
            (present(ValueType.RegionProduct(m1, b1)), none) => present(ValueType.RegionProduct(m1, b1)),
            (none, present(ValueType.RegionProduct(m2, b2))) => present(ValueType.RegionProduct(m2, b2)),
            (none, none) => none,
            _ => { throw CheckError(CheckPhase.Type, item.span, "if branches must have the same result type") }
        }
        body.record(cursor, Fact(joined, none, none))
        for wrapper in wrappers.as_slice() { body.record(wrapper, Fact(joined, none, none)) }
        return joined
    }
    let fallback = try expression(context, mut body, cursor, true, false, false, present(ValueType.RegionProduct(message, SliceBacking.Anonymous)))
    let present(actual_val) = fallback else {
        for wrapper in wrappers.as_slice() { body.record(wrapper, Fact(none, none, none)) }
        return none
    }
    if let ValueType.RegionProduct(found, _) = actual_val, found.is(message) {
        for wrapper in wrappers.as_slice() { body.record(wrapper, Fact(fallback, none, none)) }
        return fallback
    }
    if let ValueType.Product(found) = actual_val, found.is(message) {
        let res = present(ValueType.RegionProduct(message, SliceBacking.Anonymous))
        body.record(cursor, Fact(res, none, none))
        for wrapper in wrappers.as_slice() { body.record(wrapper, Fact(res, none, none)) }
        return res
    }
    if actual_val.is_text() {
        let res = present(ValueType.RegionProduct(message, SliceBacking.Anonymous))
        for wrapper in wrappers.as_slice() { body.record(wrapper, Fact(res, none, none)) }
        return res
    }
    throw CheckError(CheckPhase.Type, node(parsed, argument).span, "argument does not match the expected format message type")
}

internal fn readonly_array(read source: SourceFile, argument: NodeId): NodeId? throws CheckError {
    let parsed = read source.syntax
    var literal = ungroup(parsed, argument)
    let outer = node(parsed, literal)
    if outer.kind.is(NodeKind.Unary) {
        let op = try operator_span(parsed, outer)
        let spelling = read source.bytes.as_slice()[op.begin as usize..op.end as usize]
        if spelling == b"read" {
            literal = ungroup(parsed, child(parsed, outer, 0u32))
        }
    }
    if node(parsed, literal).kind.is(NodeKind.Array) { present(literal) } else { none }
}

internal fn place_argument<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    reachable: bool, read_only: bool, infer_read: bool = false, expected: ValueType? = none): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    var operand = ungroup(parsed, id)
    let outer = node(parsed, operand)
    var mode = if read_only { LoanMode.Shared } else { LoanMode.Exclusive }
    if outer.kind.is(NodeKind.Unary) {
        let operation = try operator_span(parsed, outer)
        let spelling = read bytes[operation.begin as usize..operation.end as usize]
        if spelling == b"read" || spelling == b"mut" {
            if spelling == b"read" && !read_only {
                throw CheckError(CheckPhase.Ownership, outer.span, "mut view requires a mutable place")
            }
            if spelling == b"mut" { mode = LoanMode.Exclusive }
            operand = ungroup(parsed, child(parsed, outer, 0u32))
        }
    }
    let place = node(parsed, operand)
    if let present(found) = try checked_place(context, mut body, operand) {
        let direct = infer_read && generic_direct_read(context, found.target.scalar)
        try loan_place(mut body, found, id, operand, place.span, reachable, mode, !direct)
        if direct { record_read_wrappers(mut body, parsed, id, operand, found.target.scalar) }
        return found.target.scalar
    }
    if !read_only && place.kind.is(NodeKind.Name) {
        if let present(const_idx) = try constant_target(context, context.owner.module_index,
            try name(context.source.bytes.as_slice(), parsed, place), place.span),
            let ConstantType.StaticScalar(_, _) = context.constants[const_idx].ty {
            if !context.constants[const_idx].mutable {
                throw CheckError(CheckPhase.Ownership, place.span, "cannot borrow immutable static storage as mutable", CheckReason.MutableStaticBorrow)
            }
            let actual = try expression(context, mut body, operand, reachable, false, false, expected, false, false, false)
            if let present(fact) = checked_fact(body, operand), let present(Binding.StaticScalar(index)) = fact.binding,
                let present(ValueType.Concrete(scalar)) = actual {
                let _ = body.mutable_arguments.insert(id.index, MutArgument.StaticScalar(index, scalar))
                return actual
            }
        }
        let _ = try expression(context, mut body, operand, reachable)
        throw CheckError(CheckPhase.Ownership, place.span, "mut view requires a mutable place")
    }
    let projecting = if let LoanMode.Shared = mode { true } else { false }
    let actual = try expression(context, mut body, operand, reachable, false, false, expected, false, false, projecting)
    if let present(fact) = checked_fact(body, operand), let present(Binding.StaticScalar(index)) = fact.binding,
        let present(ValueType.Concrete(scalar)) = actual {
        if !projecting { throw CheckError(CheckPhase.Ownership, place.span, "cannot borrow immutable static storage as mutable", CheckReason.MutableStaticBorrow) }
        let _ = body.mutable_arguments.insert(id.index, MutArgument.StaticScalar(index, scalar))
        return actual
    }
    if projecting, let present(ValueType.ReadProduct(_) | ValueType.Erased(_)) = actual {
        record_read_wrappers(mut body, parsed, id, operand, actual)
        return actual
    }
    if projecting, let present(ValueType.Store(tid)) = actual,
        context.types.store.is_view(tid) || context.types.store.is_erased(tid) {
        record_read_wrappers(mut body, parsed, id, operand, actual)
        return actual
    }
    if infer_read && generic_direct_read(context, actual) {
        if !projecting { throw unsupported_reason(place.span, CheckReason.UnsupportedPlaceArgument) }
        record_read_wrappers(mut body, parsed, id, operand, actual)
        return actual
    }
    if !projecting, let present(fact) = checked_fact(body, operand),
        let present(Binding.ArrayIndex(_) | Binding.MutableSliceIndex | Binding.ListIndex(_)) = fact.binding {
        let _ = body.mutable_arguments.insert(id.index, MutArgument.Projected(operand))
        return actual
    }
    // `mut xs[i]` on a writable slice (`mut xs: [T]`, `list.as_mut_slice()`) lends the element in place, like an
    // indexed assignment (the middle's `writable_slice_element`); a copy would lose the callee's write.
    if !projecting && place.kind.is(NodeKind.Index), let present(fact) = checked_fact(body, operand), fact.binding.is_none() {
        let base_id = ungroup(parsed, child(parsed, place, 0u32))
        let base_value = if let present(base_fact) = checked_fact(body, base_id) { base_fact.scalar } else { none }
        let element_slice = match base_value {
            present(ValueType.TrackedSlice(SliceElement.Scalar(_), _) | ValueType.MutableBytes(_)) => true,
            _ => false
        }
        if element_slice, let present(slice_value) = base_value,
            super.store_support.is_mutable_slice_value(context, body, base_id, slice_value) {
            body.record(operand, Fact(fact.scalar, present(Binding.ArrayIndex(true)), fact.integer))
            let _ = body.mutable_arguments.insert(id.index, MutArgument.Projected(operand))
            return actual
        }
    }
    let _ = body.mutable_arguments.insert(id.index, MutArgument.Temporary(operand))
    actual
}

internal fn record_read_wrappers(mut body: Body, read parsed: Parsed, id: NodeId, operand: NodeId, actual: ValueType?): Unit {
    var wrapper = id
    while wrapper.index != operand.index {
        body.record(wrapper, Fact(actual, none, none))
        wrapper = child(parsed, node(parsed, wrapper), 0u32)
    }
}

fn generic_direct_read<region r>(read context: Context<region r>, value: ValueType?): bool {
    let present(actual) = value else { return false }
    actual.is_text() || actual.slice().is_present() || actual.receiver_borrow_operand().is_present() ||
        match actual {
            ValueType.ByteSlicePointer(_) | ValueType.ReadByteProduct(_) | ValueType.Optional(_) | ValueType.Erased(_) => true,
            ValueType.Store(tid) => {
                let dt = DataType.Store(tid)
                let store = read context.types.store
                store.is_pointer(tid) || store.is_view(tid) || store.is_text_data(dt) ||
                    store.is_byte_view_data(dt) || store.is_slice(tid) || store.is_optional(tid) ||
                    store.is_erased(tid) || store.read_byte_product_of(dt).is_present()
            },
            _ => false
        }
}

internal fn call_argument_value<region r>(read context: Context<region r>, mut body: Body, argument: NodeId,
    reachable: bool, expected: ValueType): bool throws CheckError {
    let parsed = read context.source.syntax
    let argument = if node(parsed, argument).kind.is(NodeKind.NamedArgument) {
        child(parsed, node(parsed, argument), 1u32)
    } else { argument }
    let span = node(parsed, argument).span
    let expected_opt = match expected {
        ValueType.Optional(cp) => present(cp),
        ValueType.Store(tid) => context.types.store.optional_payload_of(DataType.Store(tid)),
        _ => none
    }
    let erased_param = expected_opt.is_present()
    let actual = try expression(context, mut body, argument, reachable, false, false,
        present(expected), false, false, erased_param, false, ArrayOperand.None)
    let actual_opt = match actual {
        present(ValueType.Optional(cp)) => present(cp),
        present(ValueType.Store(tid)) => context.types.store.optional_payload_of(DataType.Store(tid)),
        _ => none
    }
    let matching_read = if let present(cp2) = expected_opt {
        (if let present(cp1) = actual_opt {
            (if let nylon_types.CopyPayload.Product(p1) = cp1, let nylon_types.CopyPayload.ReadProduct(p2) = cp2 { p1.is(p2) } else { false }) ||
            (if let nylon_types.CopyPayload.Enumeration(e1) = cp1, let nylon_types.CopyPayload.ReadEnumeration(e2) = cp2 { e1.is(e2) } else { false })
        } else { false }) ||
        coerce_placeholder_value(context, mut body, argument, actual, ValueType.Optional(cp2))
    } else {
        coerce_placeholder_value(context, mut body, argument, actual, expected)
    }
    if let present(value) = actual, !matching_read && !store_unify(context, mut body, value, expected) {
        if let present(payload) = expected_opt, store_unify(context, mut body, value, ValueType.from_data(context.types.store, context.types.store.copy_value_type(payload))) {
            throw unsupported_reason(span, CheckReason.UnsupportedOptionalArgument)
        }
        super.super.record_type_mismatch(mut body, expected, value, span)
        throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
    }
    actual.is_present()
}

internal fn call_argument<region r>(read context: Context<region r>, mut body: Body, argument: NodeId,
    reachable: bool, parameter: DataType, scoped_bytes: bool = false, borrowed: bool = false): bool throws CheckError {
    if let present(payload) = context.types.store.optional_payload_of(parameter) {
        return try call_argument_value(context, mut body, argument, reachable, ValueType.Optional(payload))
    }
    if let present(array) = context.types.store.array_of(parameter) {
        return try call_argument_value(context, mut body, argument, reachable, ValueType.Array(array))
    }
    let parsed = read context.source.syntax
    let argument = if node(parsed, argument).kind.is(NodeKind.NamedArgument) {
        child(parsed, node(parsed, argument), 1u32)
    } else { argument }
    let span = node(parsed, argument).span
    if let present(shape) = context.types.store.erased_of(parameter) {
        return try erased_argument(context, mut body, argument, reachable, shape)
    }
    if let DataType.Store(tid) = parameter, let present(shape) = store_erased_shape(context, tid) {
        return try erased_argument(context, mut body, argument, reachable, shape)
    }
    if let present((expected, cell_access)) = context.types.store.optional_cell_of(parameter), let PointerAccess.Read = cell_access {
        let (source, payload) = try optional_cell_argument(context, body, argument)
        if !payload.is(expected) { throw CheckError(CheckPhase.Type, span, "cell payload does not match the parameter type") }
        body.record(argument, Fact(none, present(Binding.OptionalCellArgument(source, payload)), none))
        return true
    }
    if let present(expected) = context.types.store.read_atomic_of(parameter) {
        var operand = ungroup(parsed, argument)
        let outer = node(parsed, operand)
        if outer.kind.is(NodeKind.Unary) {
            let access = try operator_span(parsed, outer)
            let bytes = context.source.bytes.as_slice()
            if read bytes[access.begin as usize..access.end as usize] != b"read" {
                throw CheckError(CheckPhase.Ownership, outer.span, "atomic storage requires shared access")
            }
            operand = ungroup(parsed, child(parsed, outer, 0u32))
        }
        let actual = try expression(context, mut body, operand, reachable, false, false, none, false, false, true)
        try require_type(context.types.store, mut body, actual, ValueType.AtomicPlace(expected), span)
        let _ = body.mutable_arguments.insert(argument.index, MutArgument.AtomicPlace(operand))
        return actual.is_present()
    }
    let descriptor = if let present((product, SliceBacking.Anonymous)) = context.types.store.exclusive_byte_descriptor_of(parameter) {
        present(product)
    } else { none }
    let exclusive = (if let present(SliceBacking.Anonymous) = context.types.store.mutable_bytes_of(parameter) { true } else { false }) || descriptor.is_present()
    if exclusive && !scoped_bytes { throw unsupported_reason(span, CheckReason.UnsupportedScopedByteArgument) }
    if scoped_bytes && (exclusive || (if let present((SliceElement.Byte, SliceBacking.Anonymous)) = context.types.store.tracked_slice_of(parameter) { true } else { false })) {
        var operand = ungroup(parsed, argument)
        if let present(product) = descriptor {
            let call = node(parsed, operand)
            if !call.kind.is(NodeKind.Call) { throw unsupported_reason(call.span, CheckReason.UnsupportedByteDescriptor) }
            let callee = node(parsed, child(parsed, call, 0u32))
            if !callee.kind.is(NodeKind.Name) { throw unsupported_reason(callee.span, CheckReason.UnsupportedByteDescriptor) }
            let spelling = try name(context.source.bytes.as_slice(), parsed, callee)
            if let present(found) = try constructor_target(context, context.owner.module_index, spelling, callee.span), found.is(product) {
                let arguments = node(parsed, child(parsed, call, 1u32))
                if arguments.children.end - arguments.children.begin != 1u32 {
                    throw CheckError(CheckPhase.Type, arguments.span, "constructor argument count does not match its fields")
                }
                if !(try super.places.product_field_visible(context, product, 0usize, context.owner.module_index)) {
                    throw CheckError(CheckPhase.Name, callee.span, "constructor has a private product field")
                }
                operand = ungroup(parsed, child(parsed, arguments, 0u32))
            } else {
                throw CheckError(CheckPhase.Type, callee.span, "argument does not match the parameter type")
            }
        }
        let outer = node(parsed, operand)
        if outer.kind.is(NodeKind.Unary) {
            let operation = try operator_span(parsed, outer)
            let access = read context.source.bytes.as_slice()[operation.begin as usize..operation.end as usize]
            if exclusive && access == b"read" {
                throw CheckError(CheckPhase.Ownership, outer.span, "mut view requires a mutable place")
            }
            if access == b"read" || (exclusive && access == b"mut") {
                operand = ungroup(parsed, child(parsed, outer, 0u32))
            }
        }
        let item = node(parsed, operand)
        let range = if item.kind.is(NodeKind.Index) {
            let subscript = node(parsed, child(parsed, item, 1u32))
            if subscript.kind.is(NodeKind.Range) { present(subscript) } else { none }
        } else { none }
        let base = if range.is_present() { ungroup(parsed, child(parsed, item, 0u32)) } else { operand }
        let backing = SliceBacking.Temporary(argument.index)
        let view = if let present(id) = descriptor {
            ValueType.ExclusiveByteDescriptor(id, backing)
        } else if exclusive {
            ValueType.MutableBytes(backing)
        } else {
            ValueType.TrackedSlice(SliceElement.Byte, backing)
        }
        let mode = if exclusive { LoanMode.Exclusive } else { LoanMode.Shared }
        let subject = node(parsed, base)
        if subject.kind.is(NodeKind.Name) || subject.kind.is(NodeKind.Field),
            let present(place) = try checked_place(context, mut body, base) {
            if let present(ValueType.Array(array)) = place.target.scalar, array.element.is(Scalar.U8) {
                if let present(subscript) = range {
                    if descriptor.is_present() { throw unsupported_reason(subscript.span, CheckReason.UnsupportedByteDescriptor) }
                    let (bounds, result) = try check_slice_range(context, mut body, subscript, reachable, present(view))
                    try loan_place(mut body, place, argument, base, span, reachable && result.is_present(), mode)
                    body.record(argument, Fact(result, present(bounds), none))
                    return result.is_present()
                }
                try loan_place(mut body, place, argument, base, span, reachable, mode)
                body.record(argument, Fact(present(view), present(Binding.ByteArrayArgument(exclusive, descriptor)), none))
                return true
            }
            if range.is_none(), let present(ValueType.MutableBytes(_)) = place.target.scalar,
                let Binding.Parameter(index) = place.target.binding {
                try loan_place(mut body, place, argument, base, span, reachable, mode, false)
                body.record(argument, Fact(present(view), present(Binding.ByteSliceReborrow(index, exclusive, descriptor)), none))
                return true
            }
        }
        if range.is_none() && item.kind.is(NodeKind.Field) {
            let parent = ungroup(parsed, child(parsed, item, 0u32))
            if node(parsed, parent).kind.is(NodeKind.Name), let present(place) = try checked_place(context, mut body, parent),
                let present(ValueType.ExclusiveByteDescriptor(product, _)) = place.target.scalar,
                let Binding.Parameter(index) = place.target.binding {
                let _ = try product_field_index(context, product, item)
                try loan_place(mut body, place, argument, parent, span, reachable, mode, false)
                body.record(argument, Fact(present(view), present(Binding.ByteSliceReborrow(index, exclusive, descriptor)), none))
                return true
            }
        }
        if exclusive {
            let val = try expression(context, mut body, operand, reachable, false, false, none, false, false, true)
            let ok = match val {
                present(ValueType.MutableBytes(_)) => true,
                present(ValueType.ByteSlicePointer(PointerAccess.Mut)) => true,
                present(ValueType.Array(a)) => a.element.is(Scalar.U8),
                present(ValueType.Product(p)) => context.declarations[p.module_index].products[p.index].name.as_slice() == b"List<u8>",
                present(ValueType.Store(tid)) => store_is_bytes(context, tid),
                _ => false
            }
            if ok { return true }
            throw CheckError(CheckPhase.Ownership, span, "mutable byte slice requires an exclusive byte array or slice place")
        }
    }
    // `mut name` passed to a raw mutable byte pointer lends the named storage; evaluating it
    // by value would hand the callee a copy to fill.
    let raw_mut_place = (if let present(PointerAccess.Mut) = context.types.store.byte_slice_pointer_of(parameter) { true } else { false }) && {
        let outer = node(parsed, ungroup(parsed, argument))
        outer.kind.is(NodeKind.Unary) &&
            read context.source.bytes.as_slice()[(try operator_span(parsed, outer)).begin as usize..(try operator_span(parsed, outer)).end as usize] == b"mut" &&
            node(parsed, ungroup(parsed, child(parsed, outer, 0u32))).kind.is(NodeKind.Name)
    }
    let native_bridge_view = context.types.store.tracked_slice_of(parameter).is_present() ||
        context.types.store.mutable_bytes_of(parameter).is_present() ||
        context.types.store.text_backing_of(parameter).is_present() ||
        context.types.store.region_product_of(parameter).is_present() ||
        context.types.store.exclusive_byte_descriptor_of(parameter).is_present()
    let store_view_param = if !native_bridge_view, let DataType.Store(tid) = parameter { context.types.store.is_view(tid) } else { false }
    let store_view_read = if store_view_param, let DataType.Store(tid) = parameter {
        !mode_is_mut(context.types.store.view(tid).mode)
    } else { false }
    // `read x` / `mut x` passed where a thin pointer to a scalar is expected (a view generic argument such as
    // `T = read i32 from a`) lends the place; the lowering passes its address.
    let lent_argument = {
        let outer = node(parsed, ungroup(parsed, argument))
        if outer.kind.is(NodeKind.Unary) {
            let op = try operator_span(parsed, outer)
            let spelled = read context.source.bytes.as_slice()[op.begin as usize..op.end as usize]
            spelled == b"read" || spelled == b"mut"
        } else { false }
    }
    let scalar_pointer_place: (Scalar, bool)? = if lent_argument, let present(pointer) = context.types.store.pointer_of(parameter),
        let Pointee.Scalar(pointee_scalar) = pointer.pointee {
        present((pointee_scalar, if let PointerAccess.Read = pointer.access { true } else { false }))
    } else { none }
    let actual = if store_view_param {
        try place_argument(context, mut body, argument, reachable, store_view_read,
            false, present(ValueType.from_data(context.types.store, parameter)))
    } else if let present((pointee_scalar, read_only)) = scalar_pointer_place {
        try place_argument(context, mut body, argument, reachable, read_only, false, present(ValueType.Concrete(pointee_scalar)))
    } else if context.types.store.stored_type(parameter).is_present() || context.types.store.is_receiver_borrow(parameter) || raw_mut_place {
        try place_argument(context, mut body, argument, reachable, context.types.store.is_read_place(parameter) || context.types.store.is_receiver_borrow(parameter),
            false, present(ValueType.from_data(context.types.store, parameter)))
    } else {
        let param_byte_view = context.types.store.is_byte_view_data(parameter)
        let param_text = context.types.store.is_text_data(parameter)
        let erased_param = param_byte_view || param_text ||
            (if let present(PointerAccess.Read) = context.types.store.byte_slice_pointer_of(parameter) { true } else { false }) ||
            context.types.store.tracked_slice_of(parameter).is_present() ||
            context.types.store.region_product_of(parameter).is_present() ||
            (if !native_bridge_view, let DataType.Store(tid) = parameter {
                context.types.store.is_view(tid) || context.types.store.is_slice(tid) || context.types.store.is_optional(tid)
            } else { false })
        try expression(context, mut body, argument, reachable, param_byte_view,
            false, present(ValueType.from_data(context.types.store, parameter)), false, false, erased_param || borrowed, false,
            if param_byte_view { ArrayOperand.ReadArgument } else { ArrayOperand.None })
    }
    // Product places are looked up first: the reference compiler cannot lower their nested patterns inside this tuple.
    let product_place = if let present((id, _)) = context.types.store.product_place(parameter) { present(id) } else { none }
    let read_product_place = if let present(id) = context.types.store.read_product_place(parameter) { present(id) } else { none }
    // A product value passed where a thin pointer to that product is expected.
    let pointer_read = if let present(pointer) = context.types.store.pointer_of(parameter),
        let Pointee.Product(expected) = pointer.pointee,
        let present(ValueType.Product(found) | ValueType.ReadProduct(found)) = actual {
        found.module_index == expected.module_index && found.index == expected.index
    } else { false }
    let param_product = context.types.store.product_of(parameter)
    let actual_ptr_read = if let present(ValueType.Store(atid)) = actual,
        let present(pointer) = context.types.store.thin_pointer_parts(atid),
        let Pointee.Product(found) = pointer.pointee {
        if let present(expected) = context.types.store.read_byte_product_of(parameter) {
            found.module_index == expected.module_index && found.index == expected.index
        } else if let present(expected) = param_product {
            found.module_index == expected.module_index && found.index == expected.index
        } else if let present(expected) = read_product_place {
            found.module_index == expected.module_index && found.index == expected.index
        } else { false }
    } else { false }
    let product_value_match = if let present(expected) = param_product {
        match actual {
            present(ValueType.ReadProduct(found)) => found.module_index == expected.module_index && found.index == expected.index,
            present(ValueType.Product(p1)) => p1.is(expected) || coerce_placeholder_value(context, mut body, argument, actual, ValueType.Product(expected)),
            _ => false
        }
    } else { false }
    let byte_slice_access = context.types.store.byte_slice_pointer_of(parameter)
    let mut_byte_slice_match = if let present(PointerAccess.Mut) = byte_slice_access {
        match actual {
            present(ValueType.Array(a)) => a.element.is(Scalar.U8),
            present(ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(PointerAccess.Mut)) => true,
            _ => false
        }
    } else { false }
    let read_byte_slice_match = (if let present(PointerAccess.Read) = byte_slice_access { true } else { false }) && actual.is_present()
    let read_byte_product_match = if let present(expected) = context.types.store.read_byte_product_of(parameter),
        let present(ValueType.Product(found) | ValueType.ReadProduct(found)) = actual {
        found.module_index == expected.module_index && found.index == expected.index || {
            let fname = context.declarations[found.module_index].products[found.index].name.as_slice()
            let ename = context.declarations[expected.module_index].products[expected.index].name.as_slice()
            (fname == b"PathBuf" && (ename == b"Path" || ename == b"OsStr")) ||
            (fname == b"OsString" && (ename == b"OsStr" || ename == b"Path")) ||
            (fname == b"String" && (ename == b"Path" || ename == b"OsStr"))
        }
    } else { false }
    let param_mut_bytes = context.types.store.mutable_bytes_of(parameter).is_present()
    let param_tracked_slice = context.types.store.tracked_slice_of(parameter)
    let slice_or_mut_bytes_match = if param_mut_bytes {
        match actual {
            present(ValueType.Array(a)) => a.element.is(Scalar.U8),
            present(ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(PointerAccess.Mut)) => true,
            _ => false
        }
    } else if let present((b, _)) = param_tracked_slice {
        match actual {
            present(ValueType.TrackedSlice(a, _)) => a.is(b),
            present(ValueType.Array(a)) => match b {
                SliceElement.Scalar(s) => a.element.is(s),
                SliceElement.Byte => a.element.is(Scalar.U8),
                _ => false
            },
            present(ValueType.Store(tid)) => if let present((a, _)) = context.types.store.tracked_slice_of(DataType.Store(tid)) {
                a.is(b)
            } else if let present((elem_tid, _, _)) = store_index_info(context, store_unwrap_view(context, tid).0) {
                match b {
                    SliceElement.Byte => elem_tid.same(TypeId.u8()),
                    SliceElement.Scalar(s) => if let present(es) = store_scalar(elem_tid) { es.is(s) } else { false },
                    SliceElement.Product(p) => if let present(ep) = store_product_id(context, elem_tid) { ep.is(p) } else { false },
                    SliceElement.Enumeration(e) => if let present(ee) = store_enum_id(context, elem_tid) { ee.is(e) } else { false },
                    SliceElement.Store(sid) => elem_tid.same(sid),
                    _ => false
                }
            } else { false },
            _ => false
        }
    } else { false }
    let region_product_match = if let present((expected, _)) = context.types.store.region_product_of(parameter),
        let present(ValueType.Product(found) | ValueType.ReadProduct(found) | ValueType.RegionProduct(found, _)) = actual {
        found.is(expected)
    } else { false }
    let scalar_pointer_match = if let present((pointee_scalar, _)) = scalar_pointer_place, let present(ValueType.Concrete(found)) = actual {
        found.is(pointee_scalar)
    } else { false }
    let matching_read = scalar_pointer_match || pointer_read || actual_ptr_read || product_value_match || mut_byte_slice_match || read_byte_slice_match || read_byte_product_match || slice_or_mut_bytes_match || region_product_match || match (actual, parameter, product_place, read_product_place) {
        (present(ValueType.MutReceiverResult(found)), _, present(expected), _) =>
            found.module_index == expected.module_index && found.index == expected.index,
        (present(ValueType.RegionProduct(found, _)), _, present(expected), _) =>
            found.module_index == expected.module_index && found.index == expected.index,
        (present(ValueType.ReadProduct(found)), _, present(expected), _) =>
            found.module_index == expected.module_index && found.index == expected.index,
        (present(ValueType.ReadByteProduct(found)), _, _, present(expected)) =>
            found.module_index == expected.module_index && found.index == expected.index,
        (present(v), _, _, present(expected)) => {
            let pname = context.declarations[expected.module_index].products[expected.index].name.as_slice()
            (v.is_text() && pname == b"String") || (v.is_bytes() && pname == b"List<u8>")
        },
        (present(ValueType.Product(p1)), _, present(p2), _) =>
            p1.is(p2) || coerce_placeholder_value(context, mut body, argument, actual, ValueType.Product(p2)),
        _ => false
    }
    if let present(value) = actual, !matching_read && !store_unify(context, mut body, value, ValueType.from_data(context.types.store, parameter)),
        !((if let present((SliceElement.Byte, SliceBacking.Anonymous)) = param_tracked_slice { true } else { false }) && value.is_byte_view()),
        !((if let present(SliceBacking.Anonymous) = context.types.store.text_backing_of(parameter) { true } else { false }) && value.is_text()) {
        if (if let present((SliceElement.Byte, SliceBacking.Static)) = param_tracked_slice { true } else { false }),
            let ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) = value {
            try require_type(context.types.store, mut body, actual, ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static), span)
        }
        super.super.record_type_mismatch(mut body, ValueType.from_data(context.types.store, parameter), value, span)
        throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
    }
    actual.is_present()
}

internal fn optional_cell_argument<region r>(read context: Context<region r>, read body: Body,
    argument: NodeId): (CellSource, ProductId) throws CheckError {
    let parsed = read context.source.syntax
    var operand = ungroup(parsed, argument)
    let outer = node(parsed, operand)
    if outer.kind.is(NodeKind.Unary) {
        let access = try operator_span(parsed, outer)
        if read context.source.bytes.as_slice()[access.begin as usize..access.end as usize] != b"read" {
            throw CheckError(CheckPhase.Ownership, outer.span, "cell storage requires shared access")
        }
        operand = ungroup(parsed, child(parsed, outer, 0u32))
    }
    let present(place) = try optional_cell_source(context, body, node(parsed, operand)) else {
        throw CheckError(CheckPhase.Type, node(parsed, argument).span, "argument is not a readonly optional cell")
    }
    place
}

internal fn raw_witness_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId, callee: SyntaxNode,
    arguments: SyntaxNode, reachable: bool): bool throws CheckError {
    let parsed = read context.source.syntax
    let dereference = node(parsed, ungroup(parsed, child(parsed, callee, 0u32)))
    if !dereference.kind.is(NodeKind.Unary) || body.required_constant { return false }
    let operator = try operator_span(parsed, dereference)
    if read context.source.bytes[operator.begin as usize..operator.end as usize] != b"*" { return false }
    if context.owner.index >= context.declarations[context.owner.module_index].functions.len() { return false }
    let caller = read context.declarations[context.owner.module_index].functions[context.owner.index]
    if caller.parameters.len() != 1usize { return false }
    let present(owner) = context.types.store.mut_product_place(caller.parameters[0usize]) else { return false }
    let product = read context.declarations[owner.module_index].products[owner.index]
    let present(destructor) = product.destructor_function else { return false }
    if destructor.module_index != context.owner.module_index || destructor.index != context.owner.index { return false }
    let present(application) = product.application.as_view() else { return false }
    if application.arguments.len() != 1usize { return false }
    let present(pointee) = context.types.store.product_of(DataType.Store(application.arguments[0usize].id())) else { return false }
    let pointer = child(parsed, dereference, 0u32)
    let present(place) = try checked_place(context, mut body, pointer) else { return false }
    if !place.path.root.parameter || place.path.root.index != 0usize || place.path.fields.len() != 1usize { return false }
    let present(ValueType.Store(actual_tid)) = place.target.scalar else { return false }
    let present(actual) = context.types.store.thin_pointer_parts(actual_tid) else { return false }
    let expected = nylon_types.ThinPointer(PointerAccess.Mut, Pointee.Product(pointee))
    if !actual.is(expected) {
        throw CheckError(CheckPhase.Type, dereference.span, "raw witness receiver requires an exact mutable nominal pointer")
    }
    let template = read context.declarations[application.origin.module_index].products[application.origin.index]
    let present(bounds) = template.parameters[0usize].bound else { return false }
    let definition = source_file(context.sources, application.origin.module_index)
    let field_index = place.path.fields[0usize]
    let field = context.layouts[owner.module_index][owner.index].fields[field_index].declaration
    let (_, annotation, _) = try product_member(definition.bytes.as_slice(), definition.syntax, node(definition.syntax, field))
    let GenericType.Store(field_tid) =
        try dependent_constructor_field(context, application.origin, 0usize, annotation) else { return false }
    let present((f_acc, f_slot)) = context.types.store.pointer_generic_param_of(field_tid) else { return false }
    if !(if let PointerAccess.Mut = f_acc { true } else { false }) || f_slot != 0usize { return false }
    let member = node(parsed, child(parsed, callee, 1u32))
    let method = try name(context.source.bytes.as_slice(), parsed, member)
    let mounts = read context.package_mounts[context.sources[application.origin.module_index].package_index]
    var target: FunctionId? = none
    for index in bounds.children.begin..bounds.children.end {
        let bound = node(definition.syntax, definition.syntax.children[index as usize])
        let contract = try nominal_bound(context.sources, context.declarations, mounts, context.libraries, application.origin.module_index, bound)
        let table = read context.declarations[contract.module_index].interfaces
        if !table.is_unsafe(contract.index) { continue }
        let present(methods) = table.typed_methods(contract.index) else { continue }
        if !methods.contains_key(method) { continue }
        if target.is_present() {
            throw CheckError(CheckPhase.Type, member.span, "raw receiver method is ambiguous across interface bounds")
        }
        let instance = try table.read_instance(contract.index, pointee, member.span)
        let present(selected) = table.witness_method(instance, method) else { throw unsupported_reason(member.span, CheckReason.UnsupportedWitnessCall) }
        target = present(selected)
    }
    let present(target) = target else { return false }
    let function = read context.declarations[target.module_index].functions[target.index]
    if !function.unsafe_call || function.c_symbol.is_present() || function.track_caller || function.error.is_present() ||
        !function.result.is_scalar(Scalar.Unit) || function.parameters.is_empty() ||
        !function.parameters[0usize].is(context.types.store.place(Pointee.Product(pointee), PointerAccess.Mut)) { throw unsupported_reason(member.span, CheckReason.UnsupportedWitnessCall) }
    try require_call_safety(true, body.unsafe_context, operator)
    if function.parameters.len() - 1usize != (arguments.children.end - arguments.children.begin) as usize {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    var completes = true
    for index in 1usize..function.parameters.len() {
        let operand = child(parsed, arguments, (index - 1usize) as u32)
        completes = (try call_argument(context, mut body, operand, reachable && completes, function.parameters[index])) && completes
    }
    let result = if completes { present(ValueType.Concrete(Scalar.Unit)) } else { none }
    body.record(id, Fact(result, present(Binding.RawWitnessCall(target, pointer, field_index)), none))
    true
}

internal fn check_slice_range<region r>(read context: Context<region r>, mut body: Body, subscript: SyntaxNode,
    reachable: bool, base: ValueType?): (Binding, ValueType?) throws CheckError {
    if body.required_constant { throw unsupported_reason(subscript.span, CheckReason.UnsupportedRequiredConstant) }
    let parsed = read context.source.syntax
    let present(operation) = subscript.operation else { throw unsupported_reason(subscript.span, CheckReason.UnsupportedRange) }
    let operator = parsed.tokens[operation as usize].span
    let inclusive = read context.source.bytes.as_slice()[operator.begin as usize..operator.end as usize] == b"..="
    var lower: NodeId? = none
    var upper: NodeId? = none
    var completes = base.is_present()
    for position in subscript.children.begin..subscript.children.end {
        let bound = parsed.children[position as usize]
        let bound_node = node(parsed, bound)
        let value = try expression(context, mut body, bound, reachable && completes)
        try require_value_type(context, mut body, value, ValueType.Concrete(Scalar.Usize), bound_node.span)
        completes = completes && value.is_present()
        if bound_node.tokens.begin < operation { lower = present(bound) }
        else { upper = present(bound) }
    }
    let view = if !completes { none }
        else if let present(ValueType.ByteArray(_)) = base { present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)) }
        else if let present(ValueType.Product(product) | ValueType.ReadProduct(product)) = base {
            // A `List<T>` slices into its elements; other products here are byte containers.
            let header = read context.declarations[product.module_index].products[product.index]
            var element = SliceElement.Byte
            if let present(app) = header.application.as_view(), !app.arguments.is_empty(),
                context.declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"List",
                let present(pointee) = context.types.store.identity_pointee(app.arguments[0usize]),
                let present(found) = SliceElement.from_pointee(pointee) {
                element = found
            }
            present(ValueType.TrackedSlice(element, SliceBacking.Anonymous))
        }
        else if let present(ValueType.Store(tid)) = base {
            if let present((elem, _)) = context.types.store.array_parts(tid) {
                if elem.same(nylon_types.TypeId.u8()) { present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)) }
                else { present(ValueType.TrackedSlice(SliceElement.Store(elem), SliceBacking.Anonymous)) }
            } else { base }
        }
        else { base }
    (Binding.SliceRange(lower, upper, inclusive), view)
}
