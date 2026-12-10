import alloc.string.String;
import alloc.vec.List;
import core.iter.Iterator;
import mettle_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode };
import mettle_types.{ DataType, FieldType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement };
import mettle_types.TypeIdentity;
import super.patterns.coerce_placeholder_value;
import super.loans.LoanMode;
import super.super.{ ArrayOperand, Binding, Body, CellSource, CheckError, CheckPhase, Context, Fact, FunctionId, GenericArgument, GenericType, MutArgument,
    NominalType, SourceFile, Specialization, SpecializationArguments, SpecializedEffect, ValueType, child, name, node, require_type, source_file, unsupported };
import super.super.types.nominal_types.product_member;
import super.super.generics.generic_bodies.{ dependent_constructor_field, require_call_safety };
import super.super.resolution.name_lookup.{ constructor_target, function_target, inside_module };
import super.super.resolution.intrinsics.operator_span;
import super.super.generics.obligations.nominal_bound;
import super.places.{ checked_fact, checked_place, loan_place, optional_cell_source, product_field_index, ungroup };
import super.body_checking.expression;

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

internal fn format_argument<region r>(read context: Context<region r>, mut body: Body,
    argument: NodeId, expected: DataType): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    var cursor = argument
    var wrappers = List<NodeId>()
    while true {
        let item = node(parsed, cursor)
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
    if item.kind.is(NodeKind.Interpolation) || item.kind.is(NodeKind.Text) {
        let DataType.RegionProduct(message, _) = expected else { throw unsupported(item.span) }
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
            let present(msg_decl_idx) = functions.names.get(b"message".to_vec()) else { throw unsupported(item.span) }
            let present(tf_decl_idx) = functions.names.get(b"text_field".to_vec()) else { throw unsupported(item.span) }
            let present(piece_decl_idx) = functions.names.get(b"piece".to_vec()) else { throw unsupported(item.span) }
            let present(rs_decl_idx) = functions.names.get(b"render_sized".to_vec()) else { throw unsupported(item.span) }
            let rs_decl = super.super.FunctionDeclaration(scope, *rs_decl_idx)
            let present(msg_idx) = functions.definition_ids[*msg_decl_idx] else { throw unsupported(item.span) }
            let present(tf_idx) = functions.definition_ids[*tf_decl_idx] else { throw unsupported(item.span) }
            let present(piece_idx) = functions.definition_ids[*piece_decl_idx] else { throw unsupported(item.span) }
            let DataType.Product(field_prod) = functions.functions[tf_idx].result else { throw unsupported(item.span) }
            let err_ty = if let present(found_err) = functions.type_names.get(b"Error".to_vec()),
                let NominalType.Product(ep) = *found_err {
                present(DataType.Product(ep))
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
                            ValueType.StaticText | ValueType.BorrowedText | ValueType.NamedText(_) | ValueType.ReadByteProduct(_) => none,
                            ValueType.Concrete(sc) => present(GenericArgument.Named(Pointee.Scalar(sc))),
                            ValueType.Integer(_) => {
                                let sc = body.integers.known(val).or(Scalar.I32)
                                try require_type(mut body, actual, ValueType.Concrete(sc), node(parsed, hole_expr).span)
                                present(GenericArgument.Named(Pointee.Scalar(sc)))
                            },
                            ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.RegionProduct(p, _) => {
                                let is_byte_display = context.layouts[p.module_index][p.index].fields.len() == 1usize &&
                                    (if let FieldType.RegionReadProduct(bp, 0usize) = context.layouts[p.module_index][p.index].fields[0usize].field_type {
                                        context.layouts[bp.module_index][bp.index].layout.is_none()
                                    } else { false })
                                if context.declarations[p.module_index].products[p.index].name.as_slice() == b"String" || is_byte_display { none }
                                else { present(GenericArgument.Named(Pointee.Product(p))) }
                            },
                            ValueType.Enumeration(e) => present(GenericArgument.Named(Pointee.Enumeration(e))),
                            _ => throw unsupported(node(parsed, hole_expr).span)
                        }
                        if let present(ga) = gen_arg {
                            body.specializations.push(Specialization(part_id, rs_decl,
                                SpecializationArguments.Explicit(alloc.vec.from_array([ga]), DataType.Scalar(Scalar.Unit), err_ty, none),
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
        if declaration.module_index != scope { throw unsupported(item.span) }
        let present(index) = functions.definition_ids[declaration.index] else { throw unsupported(item.span) }
        let literal = read functions.functions[index]
        if !literal.exported || !literal.unsafe_call || literal.error.is_present() || literal.track_caller ||
            literal.parameters.len() != 1usize || !literal.parameters[0usize].is(DataType.NamedText(0usize)) ||
            !literal.result.is(DataType.RegionProduct(message, SliceBacking.Parameter(0usize))) {
            throw unsupported(item.span)
        }
        let value = present(ValueType.RegionProduct(message, SliceBacking.Static))
        body.record(cursor, Fact(value, present(Binding.FormatLiteral(FunctionId(scope, index))), none))
        for wrapper in wrappers.as_slice() { body.record(wrapper, Fact(value, none, none)) }
        return value
    }
    let DataType.RegionProduct(message, _) = expected else {
        throw CheckError(CheckPhase.Feature, node(parsed, argument).span, "native format recipe construction is not supported yet")
    }
    if item.kind.is(NodeKind.If) && format_literal_choice(parsed, cursor) {
        let original = try expression(context, mut body, cursor, true)
        if let present(ty) = original, ty.is_text() {
            let result = ValueType.RegionProduct(message, SliceBacking.Static)
            try mark_format_choice(context, mut body, cursor, expected, result)
            for wrapper in wrappers.as_slice() { body.record(wrapper, Fact(present(result), none, none)) }
            return present(result)
        }
        throw unsupported(item.span)
    }
    let fallback = try expression(context, mut body, cursor, true, false, false, present(ValueType.RegionProduct(message, SliceBacking.Anonymous)))
    if let present(ValueType.RegionProduct(found, _)) = fallback, found.is(message) {
        return fallback
    }
    throw CheckError(CheckPhase.Feature, node(parsed, argument).span, "native format recipe construction is not supported yet")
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
        let direct = infer_read && generic_direct_read(found.target.scalar)
        try loan_place(mut body, found, id, operand, place.span, reachable, mode, !direct)
        if direct { record_read_wrappers(mut body, parsed, id, operand, found.target.scalar) }
        return found.target.scalar
    }
    if !read_only && place.kind.is(NodeKind.Name) {
        let _ = try expression(context, mut body, operand, reachable)
        throw CheckError(CheckPhase.Ownership, place.span, "mut view requires a mutable place")
    }
    let projecting = if let LoanMode.Shared = mode { true } else { false }
    let actual = try expression(context, mut body, operand, reachable, false, false, expected, false, false, projecting)
    if let present(fact) = checked_fact(body, operand), let present(Binding.StaticScalar(index)) = fact.binding,
        let present(ValueType.Concrete(scalar)) = actual {
        if !projecting { throw CheckError(CheckPhase.Ownership, place.span, "cannot borrow immutable static storage as mutable") }
        let _ = body.mutable_arguments.insert(id.index, MutArgument.StaticScalar(index, scalar))
        return actual
    }
    if projecting, let present(ValueType.ReadProduct(_)) = actual {
        record_read_wrappers(mut body, parsed, id, operand, actual)
        return actual
    }
    if infer_read && generic_direct_read(actual) {
        if !projecting { throw unsupported(place.span) }
        record_read_wrappers(mut body, parsed, id, operand, actual)
        return actual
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

fn generic_direct_read(value: ValueType?): bool {
    let present(actual) = value else { return false }
    actual.is_text() || actual.slice().is_present() || actual.receiver_borrow_operand().is_present() ||
        match actual {
            ValueType.ByteSlicePointer(_) | ValueType.ReadByteProduct(_) | ValueType.Optional(_) | ValueType.Pointer(_) => true,
            _ => false
        }
}

internal fn call_argument<region r>(read context: Context<region r>, mut body: Body, argument: NodeId,
    reachable: bool, parameter: DataType, scoped_bytes: bool = false): bool throws CheckError {
    let parsed = read context.source.syntax
    let argument = if node(parsed, argument).kind.is(NodeKind.NamedArgument) {
        child(parsed, node(parsed, argument), 1u32)
    } else { argument }
    let span = node(parsed, argument).span
    if let DataType.ReadOptionalCell(expected) = parameter {
        let (source, payload) = try optional_cell_argument(context, body, argument)
        if !payload.is(expected) { throw CheckError(CheckPhase.Type, span, "cell payload does not match the parameter type") }
        body.record(argument, Fact(none, present(Binding.OptionalCellArgument(source, payload)), none))
        return true
    }
    if let DataType.ReadAtomicPointer(expected) = parameter {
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
        try require_type(mut body, actual, ValueType.AtomicPlace(expected), span)
        let _ = body.mutable_arguments.insert(argument.index, MutArgument.AtomicPlace(operand))
        return actual.is_present()
    }
    let descriptor = if let DataType.ExclusiveByteDescriptor(product, SliceBacking.Anonymous) = parameter {
        present(product)
    } else { none }
    let exclusive = parameter.is(DataType.MutableBytes(SliceBacking.Anonymous)) || descriptor.is_present()
    if exclusive && !scoped_bytes { throw unsupported(span) }
    if scoped_bytes && (exclusive || parameter.is(DataType.BorrowedBytes)) {
        var operand = ungroup(parsed, argument)
        if let present(product) = descriptor {
            let call = node(parsed, operand)
            if !call.kind.is(NodeKind.Call) { throw unsupported(call.span) }
            let callee = node(parsed, child(parsed, call, 0u32))
            if !callee.kind.is(NodeKind.Name) { throw unsupported(callee.span) }
            let spelling = try name(context.source.bytes.as_slice(), parsed, callee)
            if let present(found) = try constructor_target(context, context.owner.module_index, spelling, callee.span), found.is(product) {
                let arguments = node(parsed, child(parsed, call, 1u32))
                if arguments.children.end - arguments.children.begin != 1u32 {
                    throw CheckError(CheckPhase.Type, arguments.span, "constructor argument count does not match its fields")
                }
                let field = read context.layouts[product.module_index][product.index].fields[0usize]
                if !field.exported && !inside_module(context.sources, context.owner.module_index, product.module_index) {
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
        } else { ValueType.from_data(backing.byte_view(exclusive)) }
        let mode = if exclusive { LoanMode.Exclusive } else { LoanMode.Shared }
        let subject = node(parsed, base)
        if subject.kind.is(NodeKind.Name) || subject.kind.is(NodeKind.Field),
            let present(place) = try checked_place(context, mut body, base) {
            if let present(ValueType.Array(array)) = place.target.scalar, array.element.is(Scalar.U8) {
                if let present(subscript) = range {
                    if descriptor.is_present() { throw unsupported(subscript.span) }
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
                _ => false
            }
            if ok { return true }
            throw CheckError(CheckPhase.Ownership, span, "mutable byte slice requires an exclusive byte array or slice place")
        }
    }
    let actual = if parameter.stored_type().is_present() || parameter.is_receiver_borrow() {
        try place_argument(context, mut body, argument, reachable, parameter.is_read_place() || parameter.is_receiver_borrow(),
            false, present(ValueType.from_data(parameter)))
    } else {
        let erased_param = parameter.is_byte_view() || parameter.is_text() || match parameter {
            DataType.ByteSlicePointer(PointerAccess.Read) | DataType.Optional(mettle_types.CopyPayload.ReadProduct(_)) | DataType.Optional(mettle_types.CopyPayload.ReadEnumeration(_)) | DataType.BorrowedProducts(_) | DataType.TrackedSlice(_, _) => true,
            _ => false
        }
        try expression(context, mut body, argument, reachable, parameter.is_byte_view(),
            false, present(ValueType.from_data(parameter)), false, false, erased_param, false,
            if parameter.is_byte_view() { ArrayOperand.ReadArgument } else { ArrayOperand.None })
    }
    let matching_read = match (actual, parameter) {
        (present(ValueType.MutReceiverResult(found)), DataType.ReadProductPlace(expected) | DataType.ProductPlace(expected)) =>
            found.module_index == expected.module_index && found.index == expected.index,
        (present(ValueType.RegionProduct(found, _)), DataType.ReadProductPlace(expected) | DataType.ProductPlace(expected)) =>
            found.module_index == expected.module_index && found.index == expected.index,
        (present(ValueType.ReadProduct(found)), DataType.ReadProductPlace(expected) | DataType.ProductPlace(expected) | DataType.Product(expected)) =>
            found.module_index == expected.module_index && found.index == expected.index,
        (present(ValueType.ReadByteProduct(found)), DataType.ReadProductPlace(expected)) =>
            found.module_index == expected.module_index && found.index == expected.index,
        (present(ValueType.Product(found) | ValueType.ReadProduct(found)), DataType.ReadByteProduct(expected)) =>
            found.module_index == expected.module_index && found.index == expected.index || {
                let fname = context.declarations[found.module_index].products[found.index].name.as_slice()
                let ename = context.declarations[expected.module_index].products[expected.index].name.as_slice()
                (fname == b"PathBuf" && (ename == b"Path" || ename == b"OsStr")) ||
                (fname == b"OsString" && (ename == b"OsStr" || ename == b"Path")) ||
                (fname == b"String" && (ename == b"Path" || ename == b"OsStr"))
            },
        (present(ValueType.Array(a)), DataType.MutableBytes(_) | DataType.ByteSlicePointer(PointerAccess.Mut)) => a.element.is(Scalar.U8),
        (present(ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(PointerAccess.Mut)), DataType.MutableBytes(_) | DataType.ByteSlicePointer(PointerAccess.Mut)) => true,
        (present(ValueType.Pointer(pointer)), DataType.ReadProductPlace(expected) | DataType.ReadByteProduct(expected) | DataType.Product(expected)) =>
            if let Pointee.Product(found) = pointer.pointee {
                found.module_index == expected.module_index && found.index == expected.index
            } else { false },
        (present(ValueType.Product(found) | ValueType.ReadProduct(found)), DataType.Pointer(pointer)) =>
            if let Pointee.Product(expected) = pointer.pointee {
                found.module_index == expected.module_index && found.index == expected.index
            } else { false },
        (present(ValueType.TrackedSlice(a, _)), DataType.TrackedSlice(b, _)) => a.is(b),
        (present(ValueType.TrackedSlice(SliceElement.Product(a), _)), DataType.BorrowedProducts(b)) => a.is(b),
        (present(ValueType.BorrowedProducts(a)), DataType.TrackedSlice(SliceElement.Product(b), _)) => a.is(b),
        (present(ValueType.Array(a)), DataType.TrackedSlice(SliceElement.Scalar(s), _)) => a.element.is(s),
        (present(ValueType.Array(a)), DataType.TrackedSlice(SliceElement.Byte, _) | DataType.BorrowedBytes) => a.element.is(Scalar.U8),
        (present(v), DataType.ReadProductPlace(expected)) => {
            let pname = context.declarations[expected.module_index].products[expected.index].name.as_slice()
            (v.is_text() && pname == b"String") || (v.is_bytes() && pname == b"List<u8>")
        },
        (present(ValueType.Product(p1)), DataType.Product(p2) | DataType.ReadProductPlace(p2) | DataType.ProductPlace(p2)) =>
            p1.is(p2) || coerce_placeholder_value(context, mut body, argument, actual, ValueType.Product(p2)),
        (present(ValueType.Optional(cp1)), DataType.Optional(cp2)) =>
            (if let mettle_types.CopyPayload.Product(p1) = cp1, let mettle_types.CopyPayload.ReadProduct(p2) = cp2 { p1.is(p2) } else { false }) ||
            (if let mettle_types.CopyPayload.Enumeration(e1) = cp1, let mettle_types.CopyPayload.ReadEnumeration(e2) = cp2 { e1.is(e2) } else { false }) ||
            coerce_placeholder_value(context, mut body, argument, actual, ValueType.Optional(cp2)),
        (present(_), DataType.ByteSlicePointer(PointerAccess.Read)) => true,
        _ => false
    }
    if let present(value) = actual, !matching_read && !body.integers.unify(value, ValueType.from_data(parameter)),
        !(parameter.is(DataType.BorrowedBytes) && value.is_byte_view()),
        !(parameter.is(DataType.BorrowedText) && value.is_text()) {
        if let DataType.Optional(payload) = parameter, body.integers.unify(value, ValueType.from_data(payload.value_type())) {
            throw unsupported(span)
        }
        if parameter.is(DataType.StaticBytes), let ValueType.BorrowedBytes = value {
            try require_type(mut body, actual, ValueType.StaticBytes, span)
        }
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
    arguments: SyntaxNode, reachable: bool, mark: usize): bool throws CheckError {
    let parsed = read context.source.syntax
    let dereference = node(parsed, ungroup(parsed, child(parsed, callee, 0u32)))
    if !dereference.kind.is(NodeKind.Unary) || body.required_constant { return false }
    let operator = try operator_span(parsed, dereference)
    if read context.source.bytes[operator.begin as usize..operator.end as usize] != b"*" { return false }
    let caller = read context.declarations[context.owner.module_index].functions[context.owner.index]
    if caller.parameters.len() != 1usize { return false }
    let DataType.ProductPlace(owner) = caller.parameters[0usize] else { return false }
    let product = read context.declarations[owner.module_index].products[owner.index]
    let present(destructor) = product.destructor_function else { return false }
    if destructor.module_index != context.owner.module_index || destructor.index != context.owner.index { return false }
    let present(application) = product.application.as_view() else { return false }
    if application.arguments.len() != 1usize { return false }
    let TypeIdentity.Named(Pointee.Product(pointee)) = application.arguments[0usize] else { return false }
    let pointer = child(parsed, dereference, 0u32)
    let present(place) = try checked_place(context, mut body, pointer) else { return false }
    if !place.path.root.parameter || place.path.root.index != 0usize || place.path.fields.len() != 1usize { return false }
    let present(ValueType.Pointer(actual)) = place.target.scalar else { return false }
    let expected = mettle_types.ThinPointer(PointerAccess.Mut, Pointee.Product(pointee))
    if !actual.is(expected) {
        throw CheckError(CheckPhase.Type, dereference.span, "raw witness receiver requires an exact mutable nominal pointer")
    }
    let template = read context.declarations[application.origin.module_index].products[application.origin.index]
    let present(bounds) = template.parameters[0usize].bound else { return false }
    let definition = source_file(context.sources, application.origin.module_index)
    let field_index = place.path.fields[0usize]
    let field = context.layouts[owner.module_index][owner.index].fields[field_index].declaration
    let (_, annotation, _) = try product_member(definition.bytes.as_slice(), definition.syntax, node(definition.syntax, field))
    let GenericType.PointerParameter(PointerAccess.Mut, 0usize) =
        try dependent_constructor_field(context, application.origin, 0usize, annotation) else { return false }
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
        let present(selected) = table.witness_method(instance, method) else { throw unsupported(member.span) }
        target = present(selected)
    }
    let present(target) = target else { return false }
    let function = read context.declarations[target.module_index].functions[target.index]
    if !function.unsafe_call || function.c_symbol.is_present() || function.track_caller || function.error.is_present() ||
        !function.result.is_scalar(Scalar.Unit) || function.parameters.is_empty() ||
        !function.parameters[0usize].is(DataType.ProductPlace(pointee)) { throw unsupported(member.span) }
    try require_call_safety(true, body.unsafe_context, operator)
    try body.check_unloaned(place.path.root, place.path.fields.as_slice(), node(parsed, pointer).span, reachable, LoanMode.Shared)
    if function.parameters.len() - 1usize != (arguments.children.end - arguments.children.begin) as usize {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    try body.check_unloaned(place.path.root, place.path.fields.as_slice(), dereference.span, reachable, LoanMode.Shared)
    var completes = true
    for index in 1usize..function.parameters.len() {
        let operand = child(parsed, arguments, (index - 1usize) as u32)
        completes = (try call_argument(context, mut body, operand, reachable && completes, function.parameters[index])) && completes
    }
    if reachable && completes { try body.exclusive_loans.check_activation(mark, callee.span) }
    body.exclusive_loans.release_to(mark)
    let result = if completes { present(ValueType.Concrete(Scalar.Unit)) } else { none }
    body.record(id, Fact(result, present(Binding.RawWitnessCall(target, pointer, field_index)), none))
    true
}

internal fn check_slice_range<region r>(read context: Context<region r>, mut body: Body, subscript: SyntaxNode,
    reachable: bool, base: ValueType?): (Binding, ValueType?) throws CheckError {
    if body.required_constant { throw unsupported(subscript.span) }
    let parsed = read context.source.syntax
    let present(operation) = subscript.operation else { throw unsupported(subscript.span) }
    let operator = parsed.tokens[operation as usize].span
    let inclusive = read context.source.bytes.as_slice()[operator.begin as usize..operator.end as usize] == b"..="
    var lower: NodeId? = none
    var upper: NodeId? = none
    var completes = base.is_present()
    for position in subscript.children.begin..subscript.children.end {
        let bound = parsed.children[position as usize]
        let bound_node = node(parsed, bound)
        let value = try expression(context, mut body, bound, reachable && completes)
        try require_type(mut body, value, ValueType.Concrete(Scalar.Usize), bound_node.span)
        completes = completes && value.is_present()
        if bound_node.tokens.begin < operation { lower = present(bound) }
        else { upper = present(bound) }
    }
    let view = if !completes { none }
        else if let present(ValueType.ByteArray(_)) = base { present(ValueType.StaticBytes) }
        else if let present(ValueType.Product(_) | ValueType.ReadProduct(_)) = base { present(ValueType.BorrowedBytes) }
        else { base }
    (Binding.SliceRange(lower, upper, inclusive), view)
}
