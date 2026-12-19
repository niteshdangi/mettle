import alloc.hash_map.{ Map, Set };
import alloc.vec.List;
import core.iter.Iterator;
import nylon_foundation.Span;
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode };
import nylon_types.{ DataType, FieldType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement, TypeIdentity };
import super.loans.{ LoanMode, PlacePath, PlaceRoot };
import super.super.{ Binding, Body, CellSource, CheckError, CheckPhase, CheckReason, CheckedPlace, ConstantType, Context, Fact, Local, MutArgument,
    NominalType, SourceFile, ValueType, child, integer_magnitude, name, node, place_key, primitive_scalar, source_file, value_field_type };
import super.super.syntax_access.unsupported_reason;
import super.super.types.nominal_types.signature_type;
import super.super.generics.generic_bodies.body_helpers.{ require_call_safety }
import super.super.resolution.name_lookup.{ constant_target, inside_module, module_target, visible_at, visible_nominal };
import super.super.resolution.intrinsics.{ macro_reference_scope, operator_span };
import super.body_checking.expression;
import super.store_support.{ mode_is_mut, store_field_info, store_product_id, store_scalar, store_value_type, value_is_owned };

internal fn require_borrow_field(value: ValueType, span: Span): Unit throws CheckError {
    match value {
        ValueType.Concrete(scalar) => { if !scalar.has_scalar_storage() { throw unsupported_reason(span, CheckReason.GenericPrecheck) } },
        ValueType.Product(_) | ValueType.ReadProduct(_) | ValueType.ReadByteProduct(_) | ValueType.RegionProduct(_, _) => {},
        ValueType.Enumeration(_) | ValueType.Optional(_) | ValueType.Outcome(_) | ValueType.Array(_) => {},
        ValueType.Callable(_) | ValueType.DoublePointer(_, _) | ValueType.ByteSlicePointer(_) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) => {},
        ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | ValueType.Text(_) => {},
        ValueType.TrackedSlice(SliceElement.Product(_), SliceBacking.Anonymous) | ValueType.TrackedSlice(_, _) | ValueType.MutableBytes(_) => {},
        ValueType.Store(tid) => {
            if let present(scalar) = store_scalar(tid), !scalar.has_scalar_storage() { throw unsupported_reason(span, CheckReason.GenericPrecheck) }
        },
        _ => { throw unsupported_reason(span, CheckReason.GenericPrecheck) }
    }
}

internal fn require_union_read<region r>(read context: Context<region r>, read body: Body, product: ProductId,
    span: Span): Unit throws CheckError {
    let declaration = context.declarations[product.module_index].products[product.index].declaration
    if node(source_file(context.sources, product.module_index).syntax, declaration).kind.is(NodeKind.Union) && !body.unsafe_context {
        throw CheckError(CheckPhase.Unsafe, span, "reading a union field requires unsafe")
    }
}

internal fn product_field_visible<region r>(read context: Context<region r>, product: ProductId,
    index: usize, scope: usize): bool throws CheckError {
    let fields = read context.layouts[product.module_index][product.index].fields
    if index >= fields.len() { return false }
    let member = read fields[index]
    let header = read context.declarations[product.module_index].products[product.index]
    let owner_module = if let present(app) = header.application.as_view() {
        app.origin.module_index
    } else { product.module_index }
    if !member.exported {
        return inside_module(context.sources, scope, owner_module)
    }
    let def_source = source_file(context.sources, owner_module)
    let def_parsed = read def_source.syntax
    if member.declaration.index as usize >= def_parsed.nodes.len() { return true }
    let decl = node(def_parsed, member.declaration)
    if !decl.kind.is(NodeKind.FieldDeclaration) { return true }
    var offset = 0u32
    let total = decl.children.end - decl.children.begin
    while offset < total && node(def_parsed, child(def_parsed, decl, offset)).kind.is(NodeKind.Attribute) {
        offset += 1u32
    }
    if offset >= total { return true }
    let first = node(def_parsed, child(def_parsed, decl, offset))
    if !first.kind.is(NodeKind.Visibility) {
        return inside_module(context.sources, scope, owner_module)
    }
    let has_parent = context.sources[owner_module].parent.is_present()
    let visibility = try super.super.declaration.declaration_syntax.item_visibility(
        def_source.bytes.as_slice(), def_parsed, first, has_parent, decl.span)
    visible_at(context.sources, owner_module, scope, visibility)
}

internal fn product_field_index<region r>(read context: Context<region r>, product: ProductId, field: SyntaxNode): usize throws CheckError {
    let parsed = read context.source.syntax
    let identifier = node(parsed, child(parsed, field, 1u32))
    let fields = read context.layouts[product.module_index][product.index].fields
    let bytes = context.source.bytes.as_slice()
    if context.declarations[product.module_index].products[product.index].members.kind.is(NodeKind.TypeTuple) ||
        context.declarations[product.module_index].products[product.index].members.kind.is(NodeKind.Tuple) {
        let spelling = read bytes[identifier.span.begin as usize..identifier.span.end as usize]
        for digit in spelling {
            if digit < b'0' || digit > b'9' {
                throw CheckError(CheckPhase.Type, identifier.span, "tuple field selector must be an unsuffixed decimal index")
            }
        }
        let (_, index) = try integer_magnitude(spelling, identifier.span)
        if index >= fields.len() as u128 {
            throw CheckError(CheckPhase.Type, identifier.span, "tuple field index is out of range")
        }
        return index as usize
    }
    let spelling = try name(bytes, parsed, identifier)
    let scope = if let present(definition) = macro_reference_scope(context.source, identifier.span.begin) {
        definition
    } else { context.owner.module_index }
    for index in 0usize..fields.len() {
        let member = read fields[index]
        if member.name != spelling { continue }
        if !(try product_field_visible(context, product, index, scope)) {
            throw CheckError(CheckPhase.Name, field.span, "private or restricted field")
        }
        return index
    }
    throw CheckError(CheckPhase.Name, Span(field.span.source, field.span.begin, identifier.span.end), "unknown field", CheckReason.UnknownField)
}

internal fn stored_view_field<region r>(read context: Context<region r>, owner: ProductId, index: usize): bool {
    let fields = read context.layouts[owner.module_index][owner.index].fields
    if index >= fields.len() { return false }
    let field = read fields[index]
    let source = source_file(context.sources, owner.module_index)
    let parsed = read source.syntax
    if field.declaration.index as usize >= parsed.nodes.len() { return false }
    let declaration = node(parsed, field.declaration)
    var annotation = if declaration.kind.is(NodeKind.FieldDeclaration) {
        if declaration.children.begin == declaration.children.end { return false }
        node(parsed, parsed.children[(declaration.children.end - 1u32) as usize])
    } else {
        declaration
    }
    while annotation.kind.is(NodeKind.TypeSources) || annotation.kind.is(NodeKind.TypeGroup) {
        if annotation.children.begin == annotation.children.end { return false }
        annotation = node(parsed, child(parsed, annotation, 0u32))
    }
    annotation.kind.is(NodeKind.TypeBorrow)
}

// Scalar references use the same storage representation as thin pointers.
// Only a declared borrow carries the safe dereference and lifetime rules.
internal fn stored_scalar_view<region r>(read context: Context<region r>, owner: ProductId,
    index: usize): DataType? {
    let fields = read context.layouts[owner.module_index][owner.index].fields
    if index >= fields.len() { return none }
    let field = read fields[index]
    let present(thin) = context.types.store.field_pointer_of(field.field_type) else { return none }
    let access = thin.access
    let Pointee.Scalar(scalar) = thin.pointee else { return none }
    if !stored_view_field(context, owner, index) { return none }
    present(context.types.store.place(Pointee.Scalar(scalar), access))
}

internal fn projected_scalar_view<region r>(read context: Context<region r>, read body: Body, id: NodeId): DataType? {
    let present(fact) = checked_fact(body, ungroup(context.source.syntax, id)) else { return none }
    let present(Binding.Project(owner, field) | Binding.ProjectPlace(owner, field) | Binding.LoadField(owner, field)) = fact.binding else { return none }
    stored_scalar_view(context, owner, field)
}

// Whether dereferencing this operand goes through a declared borrow, which
// shares the pointer representation but needs no unsafe block.
// The product a field place names, and whether any field on its path sits below its own alignment
// (a packed product's field), which cannot back an ordinary view.
fn aligned_place_product<region r>(read context: Context<region r>, read body: Body, id: NodeId): (ProductId?, bool) throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let item = node(parsed, super.super.ungroup(parsed, id))
    if item.kind.is(NodeKind.Name) {
        let present(binding) = context.resolve(body, try name(bytes, parsed, item)) else { return (none, false) }
        let product = match binding.scalar {
            present(ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.RegionProduct(p, _)) => present(p),
            present(ValueType.Store(tid)) => store_product_id(context, tid),
            _ => none
        }
        return (product, false)
    }
    if !item.kind.is(NodeKind.Field) || item.children.end - item.children.begin != 2u32 { return (none, false) }
    let (base, unaligned) = try aligned_place_product(context, body, child(parsed, item, 0u32))
    let present(product) = base else { return (none, unaligned) }
    let member = node(parsed, child(parsed, item, 1u32))
    if !member.kind.is(NodeKind.Name) { return (none, unaligned) }
    let fields = read context.layouts[product.module_index][product.index].fields
    let matched = if context.declarations[product.module_index].products[product.index].members.kind.is(NodeKind.TypeTuple) ||
        context.declarations[product.module_index].products[product.index].members.kind.is(NodeKind.Tuple) {
        let raw = read bytes[member.span.begin as usize..member.span.end as usize]
        var digits = !raw.is_empty()
        for digit in raw {
            if digit < b'0' || digit > b'9' { digits = false; break }
        }
        if digits, let success((_, idx)) = capture integer_magnitude(raw, member.span), idx < fields.len() as u128 {
            present(idx as usize)
        } else { none }
    } else if let present(spelling) = parsed.tokens[member.tokens.begin as usize].identifier(bytes) {
        var found: usize? = none
        for index in 0usize..fields.len() {
            if fields[index].name.as_slice() == spelling.as_slice() { found = present(index); break }
        }
        found
    } else { none }
    let present(index) = matched else { return (none, unaligned) }
    let field_type = DataType.Store(fields[index].field_type.id())
    let next = context.types.store.product_of(field_type)
    let alignment = if let present(scalar) = field_type.scalar() { scalar.hosted_layout().alignment }
        else if let present(target) = next, let present(layout) = context.layouts[target.module_index][target.index].layout { layout.alignment }
        else { 1u64 }
    let misplaced = alignment > 1u64 && fields[index].offset % alignment != 0u64
    (next, unaligned || misplaced)
}

// An ordinary `read` or `mut` view needs aligned storage; a packed field must use an explicit unaligned operation.
internal fn require_aligned_view<region r>(read context: Context<region r>, read body: Body, id: NodeId): Unit throws CheckError {
    let parsed = read context.source.syntax
    let item = node(parsed, super.super.ungroup(parsed, id))
    if !item.kind.is(NodeKind.Field) { return }
    let (_, unaligned) = try aligned_place_product(context, body, id)
    if unaligned {
        throw CheckError(CheckPhase.Alignment, item.span,
            "unaligned storage cannot form an ordinary view; use an explicit unaligned operation")
    }
}

internal fn safe_view_operand<region r>(read context: Context<region r>, read body: Body, id: NodeId): bool throws CheckError {
    let parsed = read context.source.syntax
    let unwrapped = ungroup(parsed, id)
    if body.safe_view_nodes.contains(unwrapped.index) { return true }
    if projected_scalar_view(context, body, unwrapped).is_present() { return true }
    if let present(fact) = checked_fact(body, unwrapped) {
        if let present(Binding.Project(owner, field) | Binding.ProjectPlace(owner, field) | Binding.LoadField(owner, field)) = fact.binding {
            if stored_view_field(context, owner, field) { return true }
            if context.declarations[owner.module_index].products[owner.index].tuple_fields.is_present() {
                let target = node(parsed, unwrapped)
                if target.kind.is(NodeKind.Field) && target.children.end > target.children.begin &&
                    (try safe_view_operand(context, body, child(parsed, target, 0u32))) {
                    return true
                }
            }
        }
        if let present(ValueType.ScalarView(_, _) | ValueType.ReadProduct(_) | ValueType.MutableBytes(_) | ValueType.TrackedSlice(_, _)) = fact.scalar {
            return true
        }
        if let present(ValueType.Store(tid)) = fact.scalar, context.types.store.is_view(tid) {
            return true
        }
    }
    let bytes = context.source.bytes.as_slice()
    let operand = node(parsed, unwrapped)
    if !operand.kind.is(NodeKind.Name) { return false }
    let spelling = try name(bytes, parsed, operand)
    let present(entry) = context.resolve(body, spelling) else { return false }
    if let Binding.Local(slot) = entry.binding {
        return body.safe_view_locals.contains(slot)
    }
    let present(Binding.Parameter(_)) = present(entry.binding) else { return false }
    if body.required_constant || context.owner.index >= context.declarations[context.owner.module_index].functions.len() {
        return false
    }
    let signature = read context.declarations[context.owner.module_index].functions[context.owner.index]
    let function = node(parsed, signature.declaration)
    for pos in function.children.begin..function.children.end {
        let list = node(parsed, parsed.children[pos as usize])
        if !list.kind.is(NodeKind.Parameters) { continue }
        for at in list.children.begin..list.children.end {
            let parameter = node(parsed, parsed.children[at as usize])
            let slot = super.super.declaration.declaration_syntax.parameter_annotation(parsed, parameter)
            if slot >= parameter.children.end - parameter.children.begin { continue }
            let binder = node(parsed, child(parsed, parameter, 0u32))
            if !binder.kind.is(NodeKind.Name) || (try name(bytes, parsed, binder)) != spelling { continue }
            var annotation = node(parsed, child(parsed, parameter, slot))
            while annotation.kind.is(NodeKind.TypeSources) || annotation.kind.is(NodeKind.TypeGroup) {
                if annotation.children.begin == annotation.children.end { return false }
                annotation = node(parsed, child(parsed, annotation, 0u32))
            }
            if annotation.kind.is(NodeKind.TypeBorrow) { return true }
            if let present(operation) = parameter.operation, !annotation.kind.is(NodeKind.TypePointer) {
                let word = parsed.tokens[operation as usize].span
                let mode_bytes = read bytes[word.begin as usize..word.end as usize]
                if mode_bytes == b"mut" || mode_bytes == b"read" { return true }
            }
            return false
        }
    }
    false
}

internal fn product_field<region r>(read context: Context<region r>, product: ProductId, field: SyntaxNode): (usize, ValueType) throws CheckError {
    let index = try product_field_index(context, product, field)
    let member = context.layouts[product.module_index][product.index].fields[index].field_type
    let kind = context.declarations[product.module_index].products[product.index].members.kind
    let is_tuple = kind.is(NodeKind.Tuple) || kind.is(NodeKind.TypeTuple)
    (index, try value_field_type(context.types.store, member, field.span, is_tuple))
}

internal fn constructor_field<region r>(read context: Context<region r>, read body: Body,
    item: SyntaxNode): (ProductId, usize, ValueType)? throws CheckError {
    if body.required_constant || !item.kind.is(NodeKind.Field) ||
        context.owner.index >= context.declarations[context.owner.module_index].functions.len() { return none }
    let signature = read context.declarations[context.owner.module_index].functions[context.owner.index]
    if signature.result_source.is_present() { return none }
    let present(product) = context.types.store.mut_product_place(signature.result) else { return none }
    let parsed = read context.source.syntax
    let base = node(parsed, ungroup(parsed, child(parsed, item, 0u32)))
    if !base.kind.is(NodeKind.Name) { return none }
    let spelling = try name(context.source.bytes.as_slice(), parsed, base)
    if spelling.as_slice() != b"self" || context.resolve(body, spelling).is_present() { return none }
    let (member, value) = try product_field(context, product, item)
    present((product, member, value))
}

internal fn static_aggregate_target<region r>(read context: Context<region r>, read body: Body, id: NodeId): bool? throws CheckError {
    let parsed = read context.source.syntax
    var cursor = id
    var projected = false
    loop {
        let item = node(parsed, cursor)
        if item.kind.is(NodeKind.Group) {
            cursor = child(parsed, item, 0u32)
        } else if item.kind.is(NodeKind.Field) || item.kind.is(NodeKind.Index) {
            projected = true
            cursor = child(parsed, item, 0u32)
        } else { break }
    }
    let item = node(parsed, cursor)
    if !item.kind.is(NodeKind.Name) { return none }
    let spelling = try name(context.source.bytes.as_slice(), parsed, item)
    if context.resolve(body, spelling).is_present() { return none }
    let present(index) = try constant_target(context, context.owner.module_index, spelling, item.span) else { return none }
    let constant = context.constants[index]
    if !constant.is_static { return none }
    if let ConstantType.StaticProduct(_, _, _) = constant.ty { return present(constant.mutable) }
    if let ConstantType.Deferred(annotation) = constant.ty, projected {
        let owner = constant.module_index
        let source = source_file(context.sources, owner)
        if node(source.syntax, annotation).kind.is(NodeKind.TypeArray) {
            return present(constant.mutable)
        }
    }
    none
}

internal fn checked_place<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    enum_place: bool = false): CheckedPlace? throws CheckError {
    let parsed = read context.source.syntax
    var steps = List<NodeId>()
    var cursor = id
    var item = node(parsed, cursor)
    while item.kind.is(NodeKind.Field) || item.kind.is(NodeKind.Group) {
        steps.push(cursor)
        cursor = child(parsed, item, 0u32)
        item = node(parsed, cursor)
    }
    if !item.kind.is(NodeKind.Name) { return none }
    let spelling = try name(context.source.bytes.as_slice(), parsed, item)
    let present(found) = context.resolve(body, spelling) else { return none }
    if let Binding.DirectCallbackParameter(_) | Binding.OptionalCellParameter(_, _) = found.binding { throw unsupported_reason(item.span, CheckReason.UnsupportedPlaceBinding) }
    if context.format_parameter(found.binding) {
        if steps.is_empty() { return none }
        throw CheckError(CheckPhase.Type, item.span, "a 'format' parameter can only be forwarded to another 'format' parameter or used as a method receiver")
    }
    let present(root) = place_key(found.binding) else { return none }
    let delayed = !root.parameter && body.delayed_locals.contains(root.index)
    var mut_byte_self = false
    var read_only = if !found.writable, let present(ValueType.ReadProduct(_)) = found.scalar { true }
    else if !found.writable, let present(ValueType.Store(tid)) = found.scalar,
        context.types.store.is_view(tid) && !mode_is_mut(context.types.store.view(tid).mode) { true }
    else if root.parameter {
        let decls = read context.declarations[context.owner.module_index]
        if body.required_constant || context.owner.index >= decls.functions.len() { return none }
        let fn_params = read decls.functions[context.owner.index].parameters
        if root.index >= fn_params.len() { return none }
        let parameter = fn_params[root.index]
        if let present(_) = context.types.store.mut_product_place(parameter) { false }
        else if root.index == 0usize && context.types.store.read_byte_product_of(parameter).is_present() &&
            context.owner.index < decls.parameter_owners.len() && {
                let hdr_idx = decls.parameter_owners[context.owner.index]
                hdr_idx < decls.function_headers.len() && (if let present(mr) = decls.function_headers[hdr_idx].method_receiver,
                    let super.super.interfaces.Receiver.Mut = mr.access { true } else { false })
            } {
            mut_byte_self = true
            false
        }
        else { context.types.store.is_read_place(parameter) || context.types.store.is_receiver_borrow(parameter) || (!found.writable && value_is_owned(context, found.scalar)) ||
            context.types.store.read_atomic_of(parameter).is_present() }
    } else if delayed { false }
    else if let present(ValueType.Product(id)) = found.scalar,
        !context.layouts[id.module_index][id.index].value_eligible &&
        !value_is_owned(context, present(ValueType.Product(id))) { false }
    else { !found.writable && value_is_owned(context, found.scalar) }
    var path = PlacePath(root, List<usize>())
    var target = if mut_byte_self { Local(found.scalar, found.binding, true) } else { found }
    var borrowed_field = false
    // The place is a stored read view field of an otherwise writable place: reading through it is
    // read-only, but the field itself may be assigned another view (`self.current = parent`).
    var view_field = false
    body.record(cursor, Fact(target.scalar, present(target.binding), none))
    while let present(step) = steps.pop() {
        let projection = node(parsed, step)
        if projection.kind.is(NodeKind.Group) {
            body.record(step, Fact(target.scalar, none, none))
            continue
        }
        view_field = false
        if let present(ValueType.ReadByteProduct(_) | ValueType.ExclusiveByteDescriptor(_, _)) = target.scalar {
            return none
        }
        if let present(sc) = target.scalar, sc.is_text() { return none }
        if let present(ValueType.Store(tid)) = target.scalar {
            let store = read context.types.store
            if store.is_pointer(tid) {
                let ptr_rec = read store.pointer(tid)
                if let present(owner) = store_product_id(context, ptr_rec.payload) {
                    let (index, value) = try product_field(context, owner, projection)
                    let field_type = context.layouts[owner.module_index][owner.index].fields[index].field_type
                    let mutable_field = if let present((_, _, PointerAccess.Mut)) = context.types.store.field_region_product_of(field_type) { true } else { false }
                    borrowed_field = borrowed_field || mutable_field
                    if mutable_field && !target.writable { read_only = true }
                    if let ValueType.ReadProduct(_) = value { read_only = true }
                    let member = index
                    path.fields.push(member)
                    let static_bytes = if let ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) = value { true } else { false }
                    let val_is_ptr = if let ValueType.Store(vtid) = value { store.is_pointer(vtid) } else { false }
                    let place_eligible = match value {
                        ValueType.Product(_) | ValueType.Array(_) | ValueType.Outcome(_) | ValueType.Store(_) => true,
                        ValueType.Enumeration(id) => (enum_place && read_only) || !context.declarations[id.module_index].enumerations[id.index].copyable,
                        ValueType.Concrete(scalar) => scalar.has_scalar_storage(),
                        _ => false
                    }
                    let binding = if (target.writable || delayed || read_only) &&
                        (if let ValueType.Callable(_) = value { true }
                         else if val_is_ptr { true }
                         else { !place_eligible && !value_is_owned(context, present(value)) }) {
                        Binding.LoadField(owner, index)
                    } else if (target.writable || delayed || read_only || (!context.layouts[owner.module_index][owner.index].value_eligible &&
                        !value_is_owned(context, present(ValueType.Product(owner))))) &&
                        place_eligible && !(read_only && static_bytes) {
                        Binding.ProjectPlace(owner, index)
                    } else { Binding.Project(owner, index) }
                    let selected = if read_only, let ValueType.Product(nested) = value,
                        mutable_field || context.layouts[nested.module_index][nested.index].region_field.is_present() {
                        ValueType.ReadProduct(nested)
                    } else { value }
                    let writable = if let ValueType.ReadProduct(_) = selected { false } else { target.writable }
                    target = Local(present(selected), binding, writable)
                    body.record(step, Fact(target.scalar, present(target.binding), none))
                    continue
                }
                let identifier = node(parsed, child(parsed, projection, 1u32))
                let member_bytes = read context.source.bytes.as_slice()[identifier.span.begin as usize..identifier.span.end as usize]
                let present((idx, field_tid, _)) = store_field_info(context, ptr_rec.payload, member_bytes) else {
                    throw CheckError(CheckPhase.Name, Span(projection.span.source, projection.span.begin, identifier.span.end), "unknown field", CheckReason.UnknownField)
                }
                if !mode_is_mut(ptr_rec.mode) { read_only = true }
                path.fields.push(idx)
                let field_vt = store_value_type(context, field_tid)
                target = Local(present(field_vt), target.binding, !read_only && target.writable)
                body.record(step, Fact(target.scalar, none, none))
                continue
            }
            let resolved_product = if let present(p) = store_product_id(context, tid) {
                present((p, false))
            } else if store.is_view(tid), let present(p) = store_product_id(context, store.view(tid).payload) {
                present((p, !mode_is_mut(store.view(tid).mode)))
            } else { none }
            if let present((owner, ro_view)) = resolved_product {
                if ro_view { read_only = true }
                let (index, value) = try product_field(context, owner, projection)
                let field_type = context.layouts[owner.module_index][owner.index].fields[index].field_type
                let mutable_field = if let present((_, _, PointerAccess.Mut)) = context.types.store.field_region_product_of(field_type) { true } else { false }
                borrowed_field = borrowed_field || mutable_field
                if mutable_field && !target.writable { read_only = true }
                if let ValueType.ReadProduct(_) = value { read_only = true }
                { let copied = index; path.fields.push(copied) }
                let selected = if read_only, let ValueType.Product(nested) = value,
                    mutable_field || context.layouts[nested.module_index][nested.index].region_field.is_present() {
                    ValueType.ReadProduct(nested)
                } else { value }
                let writable = if let ValueType.ReadProduct(_) = selected { false } else { !read_only && target.writable }
                target = Local(present(selected), Binding.Project(owner, index), writable)
                body.record(step, Fact(target.scalar, present(target.binding), none))
                continue
            }
            let identifier = node(parsed, child(parsed, projection, 1u32))
            let member_bytes = read context.source.bytes.as_slice()[identifier.span.begin as usize..identifier.span.end as usize]
            let present((idx, field_tid, field_writable)) = store_field_info(context, tid, member_bytes) else {
                throw CheckError(CheckPhase.Name, Span(projection.span.source, projection.span.begin, identifier.span.end), "unknown field", CheckReason.UnknownField)
            }
            if !field_writable { read_only = true }
            path.fields.push(idx)
            let field_vt = store_value_type(context, field_tid)
            let writable = !read_only && target.writable
            target = Local(present(field_vt), target.binding, writable)
            body.record(step, Fact(target.scalar, none, none))
            continue
        }
        let value = target.scalar
        let owner = match take value {
            present(ValueType.Product(owner)) => owner,
            present(ValueType.ReadProduct(owner)) => owner,
            present(ValueType.RegionProduct(owner, _)) => {
                let member = try product_field_index(context, owner, projection)
                let field = context.layouts[owner.module_index][owner.index].fields[member].field_type
                let ftid = field.id()
                let store = read context.types.store
                if let present((_, SliceBacking.Parameter(_))) = store.field_slice_of(field) { return none }
                if let present(SliceBacking.Parameter(_)) = store.text_backing_of(DataType.Store(ftid)) { return none }
                if let present((_, _, PointerAccess.Read)) = store.field_region_product_of(field) { return none }
                if let present(nested) = store.product_of(DataType.Store(ftid)),
                    context.layouts[nested.module_index][nested.index].region_field.is_present() { return none }
                owner
            },
            present(ValueType.VaList) => {
                throw CheckError(CheckPhase.Name, Span(projection.span.source, projection.span.begin, node(parsed, child(parsed, projection, 1u32)).span.end), "unknown field", CheckReason.UnknownField)
            },
            _ => throw unsupported_reason(projection.span, CheckReason.UnsupportedFieldProjection)
        }
        let (index, value) = try product_field(context, owner, projection)
        let field_type = context.layouts[owner.module_index][owner.index].fields[index].field_type
        let mutable_field = if let present((_, _, PointerAccess.Mut)) = context.types.store.field_region_product_of(field_type) { true } else { false }
        borrowed_field = borrowed_field || mutable_field
        let open_owner = !read_only && target.writable
        if mutable_field && !target.writable { read_only = true }
        if let ValueType.ReadProduct(_) = value {
            view_field = open_owner
            read_only = true
        }
        let member = index
        path.fields.push(member)
        let static_bytes = if let ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) = value { true } else { false }
        let val_is_ptr = if let ValueType.Store(vtid) = value { context.types.store.is_pointer(vtid) } else { false }
        let place_eligible = match value {
            ValueType.Product(_) | ValueType.Array(_) | ValueType.Outcome(_) | ValueType.Store(_) => true,
            ValueType.Enumeration(id) => (enum_place && read_only) || !context.declarations[id.module_index].enumerations[id.index].copyable,
            ValueType.Concrete(scalar) => scalar.has_scalar_storage(),
            _ => false
        }
        let binding = if (target.writable || delayed || read_only) &&
            (if let ValueType.Callable(_) = value { true }
             else if val_is_ptr { true }
             else { !place_eligible && !value_is_owned(context, present(value)) }) {
            Binding.LoadField(owner, index)
        } else if (target.writable || delayed || read_only || (!context.layouts[owner.module_index][owner.index].value_eligible &&
            !value_is_owned(context, present(ValueType.Product(owner))))) &&
            place_eligible && !(read_only && static_bytes) {
            Binding.ProjectPlace(owner, index)
        } else { Binding.Project(owner, index) }
        let selected = if read_only, let ValueType.Product(nested) = value,
            mutable_field || context.layouts[nested.module_index][nested.index].region_field.is_present() {
            ValueType.ReadProduct(nested)
        } else { value }
        let writable = if let ValueType.ReadProduct(_) = selected { false } else { target.writable }
        target = Local(present(selected), binding, writable)
        body.record(step, Fact(target.scalar, present(target.binding), none))
    }
    present(CheckedPlace(take path, target, read_only, borrowed_field, view_field))
}

internal fn field_value_base<region r>(read context: Context<region r>, read body: Body, base: SyntaxNode): bool throws CheckError {
    let parsed = read context.source.syntax
    var root = base
    while root.kind.is(NodeKind.Field) { root = node(parsed, child(parsed, root, 0u32)) }
    if root.kind.is(NodeKind.GenericApply) {
        let head = node(parsed, child(parsed, root, 0u32))
        var m_idx = context.owner.module_index
        var id_node = head
        var ok = true
        if head.kind.is(NodeKind.Field) {
            match capture module_target(context, body, node(parsed, child(parsed, head, 0u32)), head.span) {
                success(m) => { m_idx = m; id_node = node(parsed, child(parsed, head, 1u32)) },
                failure(_) => { ok = false }
            }
        } else if !head.kind.is(NodeKind.Name) { ok = false }
        if ok, let success(sp) = take capture name(context.source.bytes.as_slice(), parsed, id_node),
            let success(present(NominalType.Product(_) | NominalType.Enumeration(_))) = capture visible_nominal(context, m_idx, sp, head.span) {
            return false
        }
        return true
    }
    if !root.kind.is(NodeKind.Name) { return true }
    let spelling = try name(context.source.bytes.as_slice(), parsed, root)
    if context.resolve(body, spelling).is_present() { return true }
    if base.kind.is(NodeKind.Field) && primitive_scalar(spelling.as_slice()).is_present() { return true }
    if base.kind.is(NodeKind.Field) {
        if let success(present(_)) = capture super.super.resolution.name_lookup.associated_constant_target(context, body,
            node(parsed, child(parsed, base, 0u32)), node(parsed, child(parsed, base, 1u32)), base.span) {
            return true
        }
    }
    (try constant_target(context, context.owner.module_index, spelling, root.span)).is_present()
}

internal fn loan_place(mut body: Body, read found: CheckedPlace, id: NodeId, operand: NodeId,
    span: Span, reachable: bool, mode: LoanMode, address: bool = true, mutable_view: bool = false): Unit throws CheckError {
    let read_only = if let LoanMode.Shared = mode { true } else { false }
    // A mutable slice can be reborrowed through an immutable binding.
    let mutable_slice = match found.target.scalar {
        present(ValueType.MutableBytes(_) | ValueType.ByteSlicePointer(PointerAccess.Mut)) => true,
        _ => false
    }
    if !read_only && !found.target.writable && !mutable_slice && !mutable_view {
        if found.read_only { throw CheckError(CheckPhase.Ownership, span, "mutable place required for mutable borrow or receiver") }
        throw CheckError(CheckPhase.Ownership, span, "mut view requires a mutable place")
    }
    let root = found.path.root
    if !address {
        return
    }
    if !root.parameter {
        if !found.read_only && !body.receiver_loan_locals.contains(root.index) {
            let _ = body.addressed_locals.insert(root.index)
        }
    }
    else if read_only && !found.target.writable && !found.read_only { let _ = body.addressed_parameters.insert(root.index) }
    let argument = match found.target.binding {
        Binding.Local(index) => MutArgument.Local(index, span),
        Binding.Parameter(index) => MutArgument.Parameter(index),
        Binding.ProjectPlace(_, _) | Binding.Project(_, _) | Binding.LoadField(_, _) => MutArgument.Projected(operand),
        _ => { throw unsupported_reason(span, CheckReason.UnsupportedLoanBinding) }
    }
    let _ = body.mutable_arguments.insert(id.index, argument)
}

internal fn ungroup(read parsed: Parsed, id: NodeId): NodeId {
    var cursor = id
    while node(parsed, cursor).kind.is(NodeKind.Group) { cursor = child(parsed, node(parsed, cursor), 0u32) }
    cursor
}

internal fn cell_payload<region r>(read context: Context<region r>, owner: usize, id: NodeId): ProductId throws CheckError {
    let annotation = node(source_file(context.sources, owner).syntax, id)
    let mounts = read context.package_mounts[context.sources[owner].package_index]
    let present(payload) = context.types.store.product_of(try signature_type(context.types.store, context.sources, context.declarations, context.layouts,
        mounts, context.libraries, owner, annotation, true, false, false, true)) else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedCellPayload) }
    if context.declarations[payload.module_index].products[payload.index].copyable { throw unsupported_reason(annotation.span, CheckReason.UnsupportedCellPayload) }
    payload
}

internal fn optional_cell_source<region r>(read context: Context<region r>, read body: Body, item: SyntaxNode): (CellSource, ProductId)? throws CheckError {
    if !item.kind.is(NodeKind.Name) { return none }
    let identifier = try name(context.source.bytes.as_slice(), context.source.syntax, item)
    let owner = context.owner.module_index
    if let present(found) = context.resolve(body, identifier) {
        if let Binding.OptionalCellParameter(index, payload) = found.binding {
            return present((CellSource.Parameter(index), payload))
        }
        return none
    }
    let present(index) = try constant_target(context, owner, identifier, item.span) else { return none }
    let declaration = context.constants[index]
    let ConstantType.StaticOptionalCell(payload, storage) = declaration.ty else { return none }
    present((CellSource.Static(storage), try cell_payload(context, declaration.module_index, payload)))
}

internal fn optional_cell_access(read source: SourceFile, id: NodeId): (SyntaxNode, SyntaxNode)? throws CheckError {
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let deref = node(parsed, ungroup(parsed, id))
    if !deref.kind.is(NodeKind.Unary) { return none }
    let op = try operator_span(parsed, deref)
    if read bytes[op.begin as usize..op.end as usize] != b"*" { return none }
    let call = node(parsed, ungroup(parsed, child(parsed, deref, 0u32)))
    if !call.kind.is(NodeKind.Call) { return none }
    let callee = node(parsed, child(parsed, call, 0u32))
    if !callee.kind.is(NodeKind.Field) { return none }
    let receiver_node = node(parsed, ungroup(parsed, child(parsed, callee, 0u32)))
    if !receiver_node.kind.is(NodeKind.Name) { return none }
    let member = try name(bytes, parsed, node(parsed, child(parsed, callee, 1u32)))
    if member.as_slice() != b"get" { return none }
    let arguments = node(parsed, child(parsed, call, 1u32))
    present((receiver_node, arguments))
}

internal fn validate_cell_access(span: Span, arguments: SyntaxNode, unsafe_context: bool): Unit throws CheckError {
    try require_call_safety(true, unsafe_context, span)
    if arguments.children.begin != arguments.children.end {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
}

internal fn optional_cell_deref<region r>(read context: Context<region r>, read body: Body, id: NodeId,
    unsafe_context: bool): (CellSource, ProductId)? throws CheckError {
    let present((base, arguments)) = try optional_cell_access(context.source, id) else { return none }
    let present(place) = try optional_cell_source(context, body, base) else { return none }
    let parsed = read context.source.syntax
    try validate_cell_access(node(parsed, ungroup(parsed, id)).span, arguments, unsafe_context)
    present(place)
}

internal fn optional_cell_read(read source: SourceFile, id: NodeId, unsafe_access: bool): (NodeId, bool, bool)? throws CheckError {
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var expression = node(parsed, ungroup(parsed, id))
    var unsafe_context = unsafe_access
    var discarded = false
    if expression.kind.is(NodeKind.Unsafe) {
        let block = node(parsed, child(parsed, expression, 0u32))
        if block.children.end - block.children.begin != 1u32 { return none }
        let statement = child(parsed, block, 0u32)
        discarded = node(parsed, statement).semicolon
        expression = node(parsed, ungroup(parsed, statement))
        unsafe_context = true
    }
    if !expression.kind.is(NodeKind.Unary) { return none }
    let operator = try operator_span(parsed, expression)
    if read bytes[operator.begin as usize..operator.end as usize] != b"read" { return none }
    present((child(parsed, expression, 0u32), unsafe_context, discarded))
}

internal fn optional_cell_match<region r>(read context: Context<region r>, read body: Body,
    id: NodeId): (CellSource, ProductId)? throws CheckError {
    let present((operand, unsafe_context, discarded)) = try optional_cell_read(context.source, id, body.unsafe_context) else {
        return none
    }
    let result = try optional_cell_deref(context, body, operand, unsafe_context)
    if discarded && result.is_present() {
        throw CheckError(CheckPhase.Type, node(context.source.syntax, id).span, "optional patterns require an optional scrutinee")
    }
    result
}

internal fn place_is_borrowed<region r>(read context: Context<region r>, read body: Body,
    id: NodeId, read place: CheckedPlace): bool throws CheckError {
    if place.borrowed_field { return true }
    if place.path.root.parameter {
        if body.required_constant || context.owner.index >= context.declarations[context.owner.module_index].functions.len() {
            return body.default_argument
        }
        let parameter = context.declarations[context.owner.module_index].functions[context.owner.index].parameters[place.path.root.index]
        return body.default_argument || context.types.store.stored_type(parameter).is_present()
    }
    let parsed = read context.source.syntax
    var cursor = id
    while node(parsed, cursor).kind.is(NodeKind.Field) || node(parsed, cursor).kind.is(NodeKind.Group) {
        cursor = child(parsed, node(parsed, cursor), 0u32)
    }
    if node(parsed, cursor).kind.is(NodeKind.Name),
        let present(entry) = context.resolve(body, try name(context.source.bytes.as_slice(), parsed, node(parsed, cursor))) {
        if let present(ValueType.ReadProduct(_)) = entry.scalar { return true }
        if let present(ValueType.Store(tid)) = entry.scalar, context.types.store.is_view(tid) { return true }
    }
    false
}

internal fn owned_product_field_place<region r>(read context: Context<region r>, read body: Body,
    id: NodeId, read place: CheckedPlace, explicit: bool = false): (usize, bool)? throws CheckError {
    if place.path.fields.len() != 1usize { return none }
    let parsed = read context.source.syntax
    let item = node(parsed, ungroup(parsed, id))
    if !item.kind.is(NodeKind.Field) { return none }
    let base = node(parsed, ungroup(parsed, child(parsed, item, 0u32)))
    if !base.kind.is(NodeKind.Name) { return none }
    let spelling = try name(context.source.bytes.as_slice(), parsed, base)
    let present(entry) = context.resolve(body, spelling) else { return none }
    if let present(ValueType.Store(tid)) = entry.scalar {
        let store = read context.types.store
        if store.is_copy(tid) || !store.is_product(tid) { return none }
        if store.product(tid).has_destructor {
            if value_is_owned(context, place.target.scalar) {
                throw CheckError(CheckPhase.Ownership, item.span, "cannot partially move a value with a user destructor")
            }
            return none
        }
        return present((place.path.fields[0usize], store.is_tuple(tid)))
    }
    let present(ValueType.Product(product) | ValueType.RegionProduct(product, _)) = entry.scalar else { return none }
    let header = read context.declarations[product.module_index].products[product.index]
    if node(source_file(context.sources, product.module_index).syntax, header.declaration).kind.is(NodeKind.Union) { return none }
    if header.copyable { return none }
    if header.destructor.is_present() {
        if value_is_owned(context, place.target.scalar) {
            throw CheckError(CheckPhase.Ownership, item.span, "cannot partially move a value with a user destructor")
        }
        return none
    }
    let split_on_binding = header.members.kind.is(NodeKind.TypeTuple) || context.layouts[product.module_index][product.index].region_field.is_present()
    present((place.path.fields[0usize], split_on_binding))
}

// Whether the checked function declares this parameter `take`; none only if the slot cannot be resolved.
fn parameter_taken<region r>(read context: Context<region r>, slot: usize): bool? {
    super.calls.call_backing.declared_mode(context, context.owner, slot, b"take")
}

internal fn take_owned_place<region r>(read context: Context<region r>, mut body: Body,
    operand: NodeId, result: NodeId, reachable: bool, track_initialization: bool = false): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let source = node(parsed, ungroup(parsed, operand))
    if body.required_constant || (!source.kind.is(NodeKind.Name) && !source.kind.is(NodeKind.Field)) { return none }
    let present(place) = try checked_place(context, mut body, operand) else {
        if source.kind.is(NodeKind.Name) {
            let spelling = try name(context.source.bytes.as_slice(), parsed, source)
            if let present(index) = try constant_target(context, context.owner.module_index, spelling, source.span),
                let ConstantType.StaticAtomic(_, _) | ConstantType.StaticOptionalCell(_, _) = context.constants[index].ty {
                throw CheckError(CheckPhase.Ownership, source.span, "cannot move out of static storage")
            }
        }
        return none
    }
    if source.kind.is(NodeKind.Field) {
        let present((member, split_on_binding)) = try owned_product_field_place(context, body, operand, place, true) else { return none }
        let owned = value_is_owned(context, place.target.scalar)
        if !owned {
            let present(ValueType.Outcome(_)) = place.target.scalar else { return none }
        }
        let key = place.path.root
        if try place_is_borrowed(context, body, operand, place) {
            throw CheckError(CheckPhase.Ownership, source.span, "cannot move out of a viewed place")
        }
        let _ = body.taken_places.insert((key.parameter, key.index))
        body.record(result, Fact(place.target.scalar, present(Binding.TakeProductField(key.parameter, key.index, member, split_on_binding)), none))
        return place.target.scalar
    }
    if let present(ValueType.AtomicPlace(_)) = place.target.scalar {
        throw CheckError(CheckPhase.Ownership, source.span, "cannot move out of borrowed atomic storage")
    }
    if let present(ValueType.ReadProduct(_)) = place.target.scalar {
        throw CheckError(CheckPhase.Ownership, source.span, "cannot move out of a viewed place")
    }
    if let present(ValueType.Store(tid)) = place.target.scalar, context.types.store.is_view(tid) {
        throw CheckError(CheckPhase.Ownership, source.span, "cannot move out of a viewed place")
    }
    let key = place.path.root
    let owned = value_is_owned(context, place.target.scalar)
    if owned {
        if !key.parameter && body.read_enum_bindings.contains(key.index) {
            throw CheckError(CheckPhase.Ownership, source.span, "cannot move out of a viewed place")
        }
        if key.parameter {
            if context.owner.index >= context.declarations[context.owner.module_index].functions.len() {
                throw CheckError(CheckPhase.Ownership, source.span, "cannot move out of a viewed place")
            }
            let parameter = context.declarations[context.owner.module_index].functions[context.owner.index].parameters[key.index]
            if body.default_argument || context.types.store.stored_type(parameter).is_present() {
                throw CheckError(CheckPhase.Ownership, source.span, "cannot move out of a viewed place")
            }
            // Only a `take` parameter owns its argument; any other mode (or unresolved slot) views the caller's value.
            if !body.checking_closure && parameter_taken(context, key.index) != present(true) {
                throw CheckError(CheckPhase.Ownership, source.span, "cannot move out of a viewed place")
            }
        }
    } else {
        let present(ValueType.Outcome(_)) = place.target.scalar else { return none }
        if place.read_only {
            throw CheckError(CheckPhase.Ownership, source.span, "cannot move from a readonly place")
        }
    }
    if track_initialization || !owned {
        let _ = body.taken_places.insert((key.parameter, key.index))
    }
    body.record(result, Fact(place.target.scalar, present(Binding.TakeOwned(key.parameter, key.index)), none))
    place.target.scalar
}

internal fn checked_fact(read body: Body, id: NodeId): Fact? {
    let index = id.index as usize - body.first
    body.expressions[index]
}

internal fn has_destructor<region r>(read context: Context<region r>, value: ValueType?): bool {
    let present(ValueType.Product(product)) = value else { return true }
    context.declarations[product.module_index].products[product.index].destructor_function.is_present()
}

internal fn consuming_operand<region r>(read context: Context<region r>, mut body: Body, operand: NodeId,
    reachable: bool, expected: ValueType?): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let item = node(parsed, ungroup(parsed, operand))
    if item.kind.is(NodeKind.Name),
        let present(place) = context.resolve(body, try name(context.source.bytes.as_slice(), parsed, item)),
        value_is_owned(context, place.scalar) {
        return try take_owned_place(context, mut body, operand, operand, reachable, true)
    }
    try expression(context, mut body, operand, reachable, false, false, expected)
}

internal fn receiver_loan_initializer(read bytes: [u8], read parsed: Parsed, statement: SyntaxNode): NodeId? throws CheckError {
    if !statement.kind.is(NodeKind.Binding) || statement.children.end - statement.children.begin < 2u32 ||
        !node(parsed, child(parsed, statement, 0u32)).kind.is(NodeKind.Name) { return none }
    let operand = ungroup(parsed, parsed.children[(statement.children.end - 1u32) as usize])
    let call = node(parsed, operand)
    if call.kind.is(NodeKind.Closure) { return present(operand) }
    if call.kind.is(NodeKind.Unary) {
        let operator = try operator_span(parsed, call)
        let mode = read bytes[operator.begin as usize..operator.end as usize]
        if mode == b"mut" || mode == b"read" { return present(operand) }
    }
    if call.kind.is(NodeKind.Call) || call.kind.is(NodeKind.If) || call.kind.is(NodeKind.Match) ||
        call.kind.is(NodeKind.Present) { present(operand) } else { none }
}

internal fn indexed_loan_base(read parsed: Parsed, id: NodeId): NodeId {
    var cursor = id
    var base = id
    while node(parsed, cursor).kind.is(NodeKind.Field) || node(parsed, cursor).kind.is(NodeKind.Index) {
        let item = node(parsed, cursor)
        cursor = ungroup(parsed, child(parsed, item, 0u32))
        if item.kind.is(NodeKind.Index) { base = cursor }
    }
    base
}

internal fn cell_result_match(read parsed: Parsed, id: NodeId): NodeId? {
    var cursor = id
    loop {
        let item = node(parsed, cursor)
        if item.semicolon { return none }
        if item.kind.is(NodeKind.Match) { return present(cursor) }
        if item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.Unsafe) {
            cursor = child(parsed, item, 0u32)
        } else if item.kind.is(NodeKind.Block) && item.children.begin != item.children.end {
            cursor = parsed.children[(item.children.end - 1u32) as usize]
        } else { return none }
    }
}

internal fn require_cell_result_source(read parsed: Parsed, read body: Body, id: NodeId, source: usize): Unit throws CheckError {
    var cursor = id
    loop {
        let item = node(parsed, cursor)
        if item.kind.is(NodeKind.Match), let present(tail) = body.cell_return_match, tail.index == cursor.index,
            let present(scrutinee) = checked_fact(body, child(parsed, item, 0u32)),
            let present(Binding.ReadOptionalCell(CellSource.Parameter(index), _)) = scrutinee.binding, index == source {
            return
        }
        if let present(fact) = checked_fact(body, cursor) {
            if let present(Binding.Local(index)) = fact.binding,
                let present(origin) = body.cell_arm_sources.get(index), *origin == source { return }
            if let present(Binding.BorrowReceiver(operand)) = fact.binding {
                cursor = operand
                continue
            }
        }
        if item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.Unsafe) {
            cursor = child(parsed, item, 0u32)
        } else if item.kind.is(NodeKind.Block) && item.children.begin != item.children.end {
            cursor = parsed.children[(item.children.end - 1u32) as usize]
        } else { break }
    }
    throw CheckError(CheckPhase.Region, node(parsed, id).span, "returned cell payload must come from the declared input source")
}
