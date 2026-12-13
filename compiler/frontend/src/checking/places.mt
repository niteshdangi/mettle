import alloc.hash_map.{ Map, Set };
import alloc.vec.List;
import core.iter.Iterator;
import mettle_foundation.Span;
import mettle_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode };
import mettle_types.{ DataType, FieldType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement, TypeIdentity };
import super.loans.{ LoanMode, PlacePath, PlaceRoot, ViewWrite };
import super.super.{ Binding, Body, CellSource, CheckError, CheckPhase, CheckedPlace, ConstantType, Context, Fact, Local, MutArgument,
    NominalType, SourceFile, ValueType, child, integer_magnitude, name, node, place_key, primitive_scalar, source_file, unsupported, value_field_type };
import super.super.types.nominal_types.signature_type;
import super.super.generics.generic_bodies.require_call_safety;
import super.super.resolution.name_lookup.{ constant_target, inside_module, module_target, visible_nominal };
import super.super.resolution.intrinsics.{ macro_reference_scope, operator_span };
import super.body_checking.expression;
import super.store_support.{ mode_is_mut, store_field_info, store_product_id, store_scalar, store_value_type, value_is_owned };

internal fn require_borrow_field(value: ValueType, span: Span): Unit throws CheckError {
    match value {
        ValueType.Concrete(scalar) => { if !scalar.has_scalar_storage() { throw unsupported(span) } },
        ValueType.Product(_) | ValueType.ReadProduct(_) | ValueType.ReadByteProduct(_) | ValueType.RegionProduct(_, _) => {},
        ValueType.Enumeration(_) | ValueType.Optional(_) | ValueType.Outcome(_) | ValueType.Array(_) => {},
        ValueType.Callable(_) | ValueType.DoublePointer(_, _) | ValueType.ByteSlicePointer(_) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) => {},
        ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | ValueType.Text(_) => {},
        ValueType.TrackedSlice(SliceElement.Product(_), SliceBacking.Anonymous) | ValueType.TrackedSlice(_, _) | ValueType.MutableBytes(_) => {},
        ValueType.Store(tid) => {
            if let present(scalar) = store_scalar(tid), !scalar.has_scalar_storage() { throw unsupported(span) }
        },
        _ => { throw unsupported(span) }
    }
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
        if !member.exported && !inside_module(context.sources, scope, product.module_index) {
            throw CheckError(CheckPhase.Name, identifier.span, "private or restricted field")
        }
        return index
    }
    throw CheckError(CheckPhase.Name, identifier.span, "unknown field")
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
    let source = source_file(context.sources, owner.module_index)
    let parsed = read source.syntax
    if field.declaration.index as usize >= parsed.nodes.len() { return none }
    let declaration = node(parsed, field.declaration)
    if !declaration.kind.is(NodeKind.FieldDeclaration) || declaration.children.begin == declaration.children.end { return none }
    var annotation = node(parsed, parsed.children[(declaration.children.end - 1u32) as usize])
    while annotation.kind.is(NodeKind.TypeSources) || annotation.kind.is(NodeKind.TypeGroup) {
        annotation = node(parsed, child(parsed, annotation, 0u32))
    }
    if !annotation.kind.is(NodeKind.TypeBorrow) { return none }
    let payload = node(parsed, child(parsed, annotation, 0u32))
    if !payload.kind.is(NodeKind.TypeName) { return none }
    let present(actual) = primitive_scalar(read source.bytes.as_slice()[payload.span.begin as usize..payload.span.end as usize]) else { return none }
    if !actual.is(scalar) { return none }
    present(context.types.store.place(Pointee.Scalar(scalar), access))
}

internal fn projected_scalar_view<region r>(read context: Context<region r>, read body: Body, id: NodeId): DataType? {
    let present(fact) = checked_fact(body, ungroup(context.source.syntax, id)) else { return none }
    let present(Binding.Project(owner, field) | Binding.ProjectPlace(owner, field) | Binding.LoadField(owner, field)) = fact.binding else { return none }
    stored_scalar_view(context, owner, field)
}

// Whether dereferencing this operand goes through a declared borrow, which
// shares the pointer representation but needs no unsafe block.
internal fn safe_view_operand<region r>(read context: Context<region r>, read body: Body, id: NodeId): bool throws CheckError {
    if projected_scalar_view(context, body, id).is_present() { return true }
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let operand = node(parsed, ungroup(parsed, id))
    if !operand.kind.is(NodeKind.Name) { return false }
    let spelling = try name(bytes, parsed, operand)
    let present(entry) = context.resolve(body, spelling) else { return false }
    let present(Binding.Parameter(_)) = present(entry.binding) else { return false }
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
            if !annotation.kind.is(NodeKind.TypeGroup) { return false }
            while annotation.kind.is(NodeKind.TypeGroup) { annotation = node(parsed, child(parsed, annotation, 0u32)) }
            return annotation.kind.is(NodeKind.TypeBorrow)
        }
    }
    false
}

internal fn product_field<region r>(read context: Context<region r>, product: ProductId, field: SyntaxNode): (usize, ValueType) throws CheckError {
    let index = try product_field_index(context, product, field)
    let member = context.layouts[product.module_index][product.index].fields[index].field_type
    (index, try value_field_type(context.types.store, member, field.span))
}

internal fn constructor_field<region r>(read context: Context<region r>, read body: Body,
    item: SyntaxNode): (ProductId, usize, ValueType)? throws CheckError {
    if body.required_constant || !item.kind.is(NodeKind.Field) { return none }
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
    if let Binding.DirectCallbackParameter(_) | Binding.OptionalCellParameter(_, _) = found.binding { throw unsupported(item.span) }
    if context.format_parameter(found.binding) {
        if steps.is_empty() { return none }
        throw CheckError(CheckPhase.Type, item.span, "a 'format' parameter can only be forwarded to another 'format' parameter or used as a method receiver")
    }
    let present(root) = place_key(found.binding) else { return none }
    var read_only = if !found.writable, let present(ValueType.ReadProduct(_)) = found.scalar { true }
    else if !found.writable, let present(ValueType.Store(tid)) = found.scalar,
        context.types.store.is_view(tid) && !mode_is_mut(context.types.store.view(tid).mode) { true }
    else if root.parameter {
        let fn_params = read context.declarations[context.owner.module_index].functions[context.owner.index].parameters
        if root.index >= fn_params.len() { return none }
        let parameter = fn_params[root.index]
        if let present(_) = context.types.store.mut_product_place(parameter) { false }
        else { context.types.store.is_read_place(parameter) || context.types.store.is_receiver_borrow(parameter) || value_is_owned(context, found.scalar) ||
            context.types.store.read_atomic_of(parameter).is_present() }
    } else if let present(ValueType.Product(id)) = found.scalar,
        !context.layouts[id.module_index][id.index].value_eligible &&
        !value_is_owned(context, present(ValueType.Product(id))) { false }
    else { !found.writable && value_is_owned(context, found.scalar) }
    var path = PlacePath(root, List<usize>())
    var target = found
    var borrowed_field = false
    body.record(cursor, Fact(target.scalar, present(target.binding), none))
    while let present(step) = steps.pop() {
        let projection = node(parsed, step)
        if projection.kind.is(NodeKind.Group) {
            body.record(step, Fact(target.scalar, none, none))
            continue
        }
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
                    let binding = if (target.writable || read_only) &&
                        (if let ValueType.Callable(_) = value { true }
                         else if val_is_ptr { true }
                         else { !place_eligible && !value_is_owned(context, present(value)) }) {
                        Binding.LoadField(owner, index)
                    } else if (target.writable || read_only || (!context.layouts[owner.module_index][owner.index].value_eligible &&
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
                    throw CheckError(CheckPhase.Name, identifier.span, "unknown field")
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
                throw CheckError(CheckPhase.Name, identifier.span, "unknown field")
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
                throw CheckError(CheckPhase.Name, node(parsed, child(parsed, projection, 1u32)).span, "unknown field")
            },
            _ => throw unsupported(projection.span)
        }
        let (index, value) = try product_field(context, owner, projection)
        let field_type = context.layouts[owner.module_index][owner.index].fields[index].field_type
        let mutable_field = if let present((_, _, PointerAccess.Mut)) = context.types.store.field_region_product_of(field_type) { true } else { false }
        borrowed_field = borrowed_field || mutable_field
        if mutable_field && !target.writable { read_only = true }
        if let ValueType.ReadProduct(_) = value { read_only = true }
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
        let binding = if (target.writable || read_only) &&
            (if let ValueType.Callable(_) = value { true }
             else if val_is_ptr { true }
             else { !place_eligible && !value_is_owned(context, present(value)) }) {
            Binding.LoadField(owner, index)
        } else if (target.writable || read_only || (!context.layouts[owner.module_index][owner.index].value_eligible &&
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
    present(CheckedPlace(take path, target, read_only, borrowed_field))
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
    span: Span, reachable: bool, mode: LoanMode, address: bool = true): Unit throws CheckError {
    let read_only = if let LoanMode.Shared = mode { true } else { false }
    // A mutable slice can be reborrowed through an immutable binding.
    let mutable_slice = if let present(ValueType.MutableBytes(_)) = found.target.scalar { true } else { false }
    if !read_only && !found.target.writable && !mutable_slice {
        if found.read_only { throw CheckError(CheckPhase.Ownership, span, "mutable place required for mutable borrow or receiver") }
        throw CheckError(CheckPhase.Ownership, span, "mut view requires a mutable place")
    }
    let root = found.path.root
    try body.check_unloaned(root, found.path.fields.as_slice(), span, reachable, mode)
    if !address {
        if reachable { body.exclusive_loans.acquire(found.path, mode) }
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
        _ => { throw unsupported(span) }
    }
    if reachable { body.exclusive_loans.acquire(found.path, mode) }
    let _ = body.mutable_arguments.insert(id.index, argument)
}

// A definite write to a single-view holder replaces its previous loan.
// Never release the old loan on a path that might bypass the write.
internal fn write_view(mut body: Body, target: PlaceRoot, field: usize, read source: PlacePath, mode: LoanMode,
    definite: bool, span: Span, check_conflict: bool = true): Unit throws CheckError {
    // A view taken through an alias keeps its original backing place
    // alive, including when the alias itself goes out of scope here.
    if check_conflict && !source.root.parameter {
        let origins = body.exclusive_loans.projected(source.root.index, source.fields.as_slice())
        var first = definite
        for loan in origins.as_slice() {
            let path = body.exclusive_loans.source_path(loan)
            try write_view(mut body, target, field, path, mode, first, span, false)
            first = false
        }
        if !origins.is_empty() { return }
    }
    if target.parameter {
        if !source.root.parameter {
            throw CheckError(CheckPhase.Ownership, span, "stored view escapes its local source")
        }
        return
    }
    let present(end) = body.exclusive_loans.holder_end(target.index) else { return }
    if target.index < body.exclusive_loans.block_start {
        if !source.root.parameter && source.root.index >= body.exclusive_loans.block_start &&
            end > body.exclusive_loans.block_end {
            throw CheckError(CheckPhase.Ownership, span, match mode {
                LoanMode.Shared => "access or storage conflicts with a live read loan",
                _ => "access or storage conflicts with a live exclusive loan"
            })
        }
        if source.root.parameter || source.root.index < body.exclusive_loans.block_start {
            if check_conflict {
                try body.check_unloaned(source.root, source.fields.as_slice(), span, true, mode)
            }
            let mark = body.exclusive_loans.mark()
            body.exclusive_loans.acquire(source, mode)
            body.exclusive_loans.set_path(mark, field)
            body.exclusive_loans.attach_holder(target.index, mark)
            let path = PlacePath(source.root, source.fields.as_slice().to_vec())
            body.exclusive_loans.writes.push(ViewWrite(target, field, take path, mode, definite, span))
        }
        return
    }
    if definite { body.exclusive_loans.replace_field(target.index, field) }
    if check_conflict { try body.check_unloaned(source.root, source.fields.as_slice(), span, true, mode) }
    let mark = body.exclusive_loans.mark()
    body.exclusive_loans.acquire(source, mode)
    body.exclusive_loans.set_path(mark, field)
    body.exclusive_loans.attach_holder(target.index, mark)
    body.exclusive_loans.refresh_holder(target.index)
    body.expire_loan_at(end, mark)
}

internal fn drain_view_writes(mut body: Body, mark: usize): List<ViewWrite> {
    var writes = List<ViewWrite>()
    while body.exclusive_loans.writes.len() > mark {
        writes.push(body.exclusive_loans.writes.pop().or_panic())
    }
    writes.reverse()
    take writes
}

// Normalize each path independently. A later definite store supersedes
// both definite and possible stores, but never stores in a sibling arm.
fn live_writes(read path: List<ViewWrite>): List<ViewWrite> {
    var result = List<ViewWrite>()
    var killed = Set<(usize, usize)>()
    var pos = path.len()
    while pos > 0usize {
        pos -= 1usize
        let effect = read path[pos]
        let key = (effect.target.index, effect.field)
        if killed.contains(key) { continue }
        if effect.definite { let _ = killed.insert(key) }
        let source = PlacePath(effect.source.root, effect.source.fields.as_slice().to_vec())
        result.push(ViewWrite(effect.target, effect.field, take source, effect.mode, effect.definite, effect.span))
    }
    result.reverse()
    take result
}

internal fn join_view_writes(mut body: Body, read left: List<ViewWrite>, read right: List<ViewWrite>,
    left_live: bool, right_live: bool): Unit throws CheckError {
    var paths = List<List<ViewWrite>>()
    if left_live { paths.push(live_writes(left)) }
    if right_live { paths.push(live_writes(right)) }
    try merge_exits(mut body, paths)
}

// A previous source dies only when every continuing path replaces it.
// Apply the kill once, then retain the union of incoming sources.
internal fn merge_exits(mut body: Body, read paths: List<List<ViewWrite>>): Unit throws CheckError {
    var seen = Set<(usize, usize)>()
    for path in paths.as_slice() {
        for effect in path.as_slice() {
            let key = (effect.target.index, effect.field)
            var replaces = seen.insert(key)
            if replaces {
                for other in paths.as_slice() {
                    var written = false
                    for candidate in other.as_slice() {
                        if candidate.definite && candidate.target.index == effect.target.index &&
                            candidate.field == effect.field { written = true; break }
                    }
                    if !written { replaces = false; break }
                }
            }
            try write_view(mut body, effect.target, effect.field, effect.source, effect.mode, replaces, effect.span, false)
        }
    }
}

// Solve loop-carried aggregate copies over the finite set of source
// places. A copy can acquire new origins after more than one backedge.
fn extend_origins(read body: Body, read path: List<ViewWrite>, read incoming: List<List<ViewWrite>>): List<ViewWrite> {
    var additions = List<ViewWrite>()
    for effect in path.as_slice() {
        let present(from_key) = body.exclusive_loans.transfers.get((effect.span.begin, effect.target.index, effect.field)) else { continue }
        for edge in incoming.as_slice() {
            for candidate in edge.as_slice() {
                if candidate.target.index != from_key.0 || candidate.field != from_key.1 { continue }
                if contains_origin(path, effect, candidate.source) ||
                    contains_origin(additions, effect, candidate.source) { continue }
                let source = PlacePath(candidate.source.root, candidate.source.fields.as_slice().to_vec())
                additions.push(ViewWrite(effect.target, effect.field, take source, effect.mode, false, effect.span))
            }
        }
    }
    take additions
}

fn contains_origin(read path: List<ViewWrite>, read effect: ViewWrite, read source: PlacePath): bool {
    for current in path.as_slice() {
        if current.target.index == effect.target.index && current.field == effect.field &&
            current.source.root.parameter == source.root.parameter && current.source.root.index == source.root.index &&
            current.source.fields.as_slice() == source.fields.as_slice() { return true }
    }
    false
}

internal fn finish_loop(mut body: Body, id: u32, mark: usize, may_skip: bool, falls_through: bool): Unit throws CheckError {
    let writes = drain_view_writes(mut body, mark)
    var paths = body.exclusive_loans.exits.remove((id, false)).or(List<List<ViewWrite>>())
    var backedges = body.exclusive_loans.exits.remove((id, true)).or(List<List<ViewWrite>>())
    if let present(saved) = body.exclusive_loans.loop_results.remove(id) {
        body.exclusive_loans.resume(saved)
    }
    if may_skip { paths.push(List<ViewWrite>()) }
    if falls_through { backedges.push(take writes) }
    for pos in 0usize..backedges.len() {
        let live = live_writes(backedges[pos])
        backedges[pos] = take live
    }
    if !body.exclusive_loans.transfers.is_empty() {
        var changed = true
        while changed {
            changed = false
            for pos in 0usize..backedges.len() {
                var additions = extend_origins(body, backedges[pos], backedges)
                while !additions.is_empty() {
                    backedges[pos].push(additions.pop().or_panic())
                    changed = true
                }
            }
        }
    }
    let retained = !backedges.is_empty()
    if retained {
        let edge = body.exclusive_loans.pin_edge(id)
        backedges.push(take edge)
    }
    try body.exclusive_loans.check_backedges(id, backedges)
    if retained { let _ = backedges.pop() }
    if paths.is_empty() { return }
    for pos in 0usize..paths.len() {
        var live = live_writes(paths[pos])
        var additions = extend_origins(body, live, backedges)
        while !additions.is_empty() { live.push(additions.pop().or_panic()) }
        paths[pos] = take live
    }
    // A source carried into another iteration reaches the exit unless
    // every exit overwrites that field before leaving the loop.
    for edge in backedges.as_slice() {
        for effect in edge.as_slice() {
            var survives = false
            for path in paths.as_slice() {
                var replaced = false
                for candidate in path.as_slice() {
                    if candidate.definite && candidate.target.index == effect.target.index &&
                        candidate.field == effect.field { replaced = true; break }
                }
                if !replaced { survives = true; break }
            }
            if survives {
                try write_view(mut body, effect.target, effect.field, effect.source, effect.mode, false, effect.span, false)
            }
        }
    }
    try merge_exits(mut body, paths)
}

internal fn finish_match(read parsed: Parsed, mut body: Body, item: SyntaxNode): Unit throws CheckError {
    var paths = List<List<ViewWrite>>()
    for pos in (item.children.begin + 1u32)..item.children.end {
        let arm = node(parsed, parsed.children[pos as usize])
        if arm.children.begin == arm.children.end { continue }
        let branch = parsed.children[(arm.children.end - 1u32) as usize]
        if let present((path, saved)) = body.exclusive_loans.arms.remove(branch.index) {
            paths.push(live_writes(path))
            body.exclusive_loans.resume(saved)
            if let present(pins) = body.exclusive_loans.arm_pins.remove(branch.index) {
                body.exclusive_loans.attach_pins(pins)
            }
        } else if let present(fact) = checked_fact(body, branch), fact.scalar.is_none() { continue }
        else { paths.push(List<ViewWrite>()) }
    }
    try merge_exits(mut body, paths)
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
        mounts, context.libraries, owner, annotation, true, false, false, true)) else { throw unsupported(annotation.span) }
    if context.declarations[payload.module_index].products[payload.index].copyable { throw unsupported(annotation.span) }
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
                throw CheckError(CheckPhase.Ownership, item.span, "cannot move a field out of a type with a destructor")
            }
            return none
        }
        return present((place.path.fields[0usize], store.is_tuple(tid)))
    }
    let present(ValueType.Product(product) | ValueType.RegionProduct(product, _)) = entry.scalar else { return none }
    let header = read context.declarations[product.module_index].products[product.index]
    if header.copyable { return none }
    if header.destructor.is_present() {
        if value_is_owned(context, place.target.scalar) {
            throw CheckError(CheckPhase.Ownership, item.span, "cannot move a field out of a type with a destructor")
        }
        return none
    }
    let split_on_binding = header.members.kind.is(NodeKind.TypeTuple) || context.layouts[product.module_index][product.index].region_field.is_present()
    present((place.path.fields[0usize], split_on_binding))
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
        try body.check_unloaned(key, place.path.fields.as_slice(), source.span, reachable, LoanMode.Exclusive)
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
            let parameter = context.declarations[context.owner.module_index].functions[context.owner.index].parameters[key.index]
            if body.default_argument || context.types.store.stored_type(parameter).is_present() {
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
    try body.check_unloaned(key, place.path.fields.as_slice(), source.span, reachable, LoanMode.Exclusive)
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

// Resolve last uses by declaration. The initializer still sees the previous
// binding, and a nested block restores any names it shadowed on exit.
fn collect_loan_uses(read source: SourceFile, id: NodeId, statement: u32,
    mut visible: Map<List<u8>, u32>, mut uses: Map<u32, u32>): Unit {
    let parsed = read source.syntax
    let item = node(parsed, id)
    if item.kind.is(NodeKind.Name) {
        if let present(word) = parsed.tokens[item.tokens.begin as usize].identifier(source.bytes.as_slice()),
            let present(declaration) = visible.get(word), *declaration != 0u32 {
            let _ = uses.insert(*declaration, statement)
        }
        return
    }
    if item.kind.is(NodeKind.If) && item.children.end - item.children.begin >= 2u32 {
        let condition = child(parsed, item, 0u32)
        collect_loan_uses(source, condition, statement, mut visible, mut uses)
        let literal = super.body_checking.literal_condition(source, condition)
        if literal != present(false) {
            collect_loan_uses(source, child(parsed, item, 1u32), statement, mut visible, mut uses)
        }
        if literal != present(true) && item.children.end - item.children.begin == 3u32 {
            collect_loan_uses(source, child(parsed, item, 2u32), statement, mut visible, mut uses)
        }
        return
    }
    if item.kind.is(NodeKind.Block) {
        var shadows = List<(List<u8>, u32)>()
        for pos in item.children.begin..item.children.end {
            let nested = parsed.children[pos as usize]
            let part = node(parsed, nested)
            collect_loan_uses(source, nested, statement, mut visible, mut uses)
            if part.kind.is(NodeKind.Binding) {
                let pattern = node(parsed, child(parsed, part, 0u32))
                if pattern.kind.is(NodeKind.Name),
                    let present(word) = parsed.tokens[pattern.tokens.begin as usize].identifier(source.bytes.as_slice()),
                    let present(previous) = visible.get(word) {
                    let old = *previous
                    let _ = visible.insert(word.as_slice().to_vec(), 0u32)
                    shadows.push((word.as_slice().to_vec(), old))
                }
            }
            if part.kind.is(NodeKind.Return) || part.kind.is(NodeKind.Throw) ||
                part.kind.is(NodeKind.Break) || part.kind.is(NodeKind.Continue) { break }
        }
        while let present((word, old)) = shadows.pop() {
            let _ = visible.insert(word.as_slice().to_vec(), old)
        }
        return
    }
    // Replacing a binding does not read the value it held.
    if item.kind.is(NodeKind.Assign) && item.children.end - item.children.begin == 2u32 &&
        node(parsed, child(parsed, item, 0u32)).kind.is(NodeKind.Name),
        let present(operation) = item.operation {
        let at = parsed.tokens[operation as usize].span
        if read source.bytes.as_slice()[at.begin as usize..at.end as usize] == b"=" {
            collect_loan_uses(source, child(parsed, item, 1u32), statement, mut visible, mut uses)
            return
        }
    }
    if item.kind.is(NodeKind.Field) {
        collect_loan_uses(source, child(parsed, item, 0u32), statement, mut visible, mut uses)
        return
    }
    let skip = if item.kind.is(NodeKind.Binding) || item.kind.is(NodeKind.NamedArgument) { 1u32 } else { 0u32 }
    for pos in (item.children.begin + skip)..item.children.end {
        collect_loan_uses(source, parsed.children[pos as usize], statement, mut visible, mut uses)
    }
}

internal fn receiver_loan_uses(read source: SourceFile, block: SyntaxNode): Map<u32, u32> {
    let parsed = read source.syntax
    var visible = Map<List<u8>, u32>()
    var uses = Map<u32, u32>()
    for pos in block.children.begin..block.children.end {
        let id = parsed.children[pos as usize]
        let item = node(parsed, id)
        collect_loan_uses(source, id, id.index, mut visible, mut uses)
        if item.kind.is(NodeKind.Binding) {
            let pattern = node(parsed, child(parsed, item, 0u32))
            if pattern.kind.is(NodeKind.Name),
                let present(word) = parsed.tokens[pattern.tokens.begin as usize].identifier(source.bytes.as_slice()) {
                let _ = visible.insert(word.as_slice().to_vec(), id.index + 0u32)
            }
        }
        if item.kind.is(NodeKind.Return) || item.kind.is(NodeKind.Throw) ||
            item.kind.is(NodeKind.Break) || item.kind.is(NodeKind.Continue) { break }
    }
    take uses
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

// Follow recorded bindings instead of looking up names again after shadowing.
// A call can return any one of its declared inputs. Retain all possibilities.
internal fn scalar_view_paths<region r>(read context: Context<region r>, read body: Body,
    id: NodeId): List<PlacePath> throws CheckError {
    let parsed = read context.source.syntax
    var pending = alloc.vec.from_array([id])
    var seen = Set<u32>()
    var paths = List<PlacePath>()
    while let present(next) = pending.pop() {
        let key = next.index
        if !seen.insert(key) { continue }
        var cursor = next
        var fields = List<usize>()
        loop {
            let item = node(parsed, cursor)
            let fact = checked_fact(body, cursor)
            let binding = if let present(value) = fact { value.binding } else { none }
            if let present(bound) = binding, let present(root) = place_key(bound) {
                if !root.parameter, let present(initializer) = body.scalar_view_initializers.get(root.index) {
                    pending.push(*initializer)
                } else {
                    var ordered = List<usize>()
                    while let present(field) = fields.pop() { ordered.push(field) }
                    if !root.parameter {
                        let carried = body.exclusive_loans.projected(root.index, ordered.as_slice())
                        if !carried.is_empty() {
                            for loan in carried.as_slice() { paths.push(body.exclusive_loans.source_path(loan)) }
                            break
                        }
                    }
                    paths.push(PlacePath(root, take ordered))
                }
                break
            }
            if let present(sources) = body.exclusive_loans.call_sources.get(cursor.index) {
                if sources.is_empty() { throw CheckError(CheckPhase.Ownership, item.span, "returned view has no input source") }
                for actual in sources.as_slice() {
                    let copied = actual
                    pending.push(copied)
                }
                break
            }
            match binding {
                present(Binding.ErasedCall(_, owner, slot)) => {
                    let method = read context.declarations[0usize].erased_shapes[owner].methods[slot]
                    let callee = node(parsed, child(parsed, item, 0u32))
                    let args = node(parsed, child(parsed, item, 1u32))
                    let extra = (args.children.end - args.children.begin) as usize > method.parameters.len()
                    let base = if extra { child(parsed, args, 0u32) } else { child(parsed, callee, 0u32) }
                    pending.push(base)
                    for pos in 0usize..method.parameters.len() {
                        if context.types.store.is_place(method.parameters[pos]) || context.types.store.erased_of(method.parameters[pos]).is_present() {
                            pending.push(child(parsed, args, (pos + (extra as usize)) as u32))
                        }
                    }
                    break
                },
                present(Binding.IndirectCall(_)) => {
                    let args = node(parsed, child(parsed, item, 1u32))
                    var found = false
                    for pos in args.children.begin..args.children.end {
                        let actual = parsed.children[pos as usize]
                        if body.mutable_arguments.contains_key(actual.index) || body.erasures.contains_key(actual.index) {
                            pending.push(actual)
                            found = true
                        }
                    }
                    if !found { throw CheckError(CheckPhase.Ownership, item.span, "returned view has no input source") }
                    break
                },
                present(Binding.Function(target) | Binding.ValueReceiverCall(target) | Binding.ThrowingCall(target, _, _)) => {
                    let scope = read context.declarations[target.module_index]
                    let signature = read scope.functions[target.index]
                    let callee = node(parsed, child(parsed, item, 0u32))
                    let args = node(parsed, child(parsed, item, 1u32))
                    let count = (args.children.end - args.children.begin) as usize
                    let method = callee.kind.is(NodeKind.Field) && signature.parameters.len() == count + 1usize
                    let origins = scope.view_sources.get(signature.declaration.index)
                    let single = if signature.result_source.is_present() { signature.result_source }
                        else { context.types.store.region_parameter_of(signature.result) }
                    var matched = false
                    for slot in 0usize..signature.parameters.len() {
                        let selected = if let present(set) = origins { set.contains(slot) }
                            else if let present(source) = single { slot == source }
                            else { method && slot == 0usize }
                        if !selected { continue }
                        if let present(actual) = body.view_arguments.get((cursor.index, slot)) { pending.push(*actual) }
                        else if method && slot == 0usize { pending.push(child(parsed, callee, 0u32)) }
                        else if slot - (method as usize) < count {
                            pending.push(child(parsed, args, (slot - (method as usize)) as u32))
                        } else { throw CheckError(CheckPhase.Ownership, item.span, "returned view escapes a temporary argument") }
                        matched = true
                    }
                    if !matched { throw CheckError(CheckPhase.Ownership, item.span, "returned view has no input source") }
                    break
                },
                present(Binding.BorrowReceiver(operand)) => { cursor = operand; continue },
                present(Binding.Project(_, field) | Binding.ProjectPlace(_, field) | Binding.LoadField(_, field)) => {
                    fields.push(field)
                    cursor = child(parsed, item, 0u32)
                    continue
                },
                _ => {}
            }
            if item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.Unary) || item.kind.is(NodeKind.Unsafe) ||
                item.kind.is(NodeKind.Index) || item.kind.is(NodeKind.Field) {
                if item.kind.is(NodeKind.Index) { fields = List<usize>() }
                cursor = child(parsed, item, 0u32)
            } else if item.kind.is(NodeKind.Block) && item.children.begin < item.children.end {
                cursor = parsed.children[(item.children.end - 1u32) as usize]
            } else if item.kind.is(NodeKind.If) || item.kind.is(NodeKind.Match) {
                for pos in (item.children.begin + 1u32)..item.children.end {
                    let part = parsed.children[pos as usize]
                    let branch = if item.kind.is(NodeKind.Match) {
                        let arm = node(parsed, part)
                        parsed.children[(arm.children.end - 1u32) as usize]
                    } else { part }
                    if let present(value) = checked_fact(body, branch), value.scalar.is_present() { pending.push(branch) }
                }
                break
            } else { throw CheckError(CheckPhase.Ownership, item.span, "returned view escapes temporary storage") }
        }
    }
    take paths
}

internal fn require_view_result_source<region r>(read context: Context<region r>, read body: Body, id: NodeId,
    source: usize?, scalar_view: bool = false): Unit throws CheckError {
    let parsed = read context.source.syntax
    let resolved_source = if source.is_present() { source } else {
        context.types.store.region_parameter_of(context.declarations[context.owner.module_index].functions[context.owner.index].result)
    }
    let from_self = resolved_source.is_none()
    let expected = resolved_source.or(0usize)
    var cursor = id
    loop {
        let item = node(parsed, cursor)
        if scalar_view && !item.kind.is(NodeKind.Block) && !item.kind.is(NodeKind.If) && !item.kind.is(NodeKind.Match) {
            let scope = read context.declarations[context.owner.module_index]
            let paths = try scalar_view_paths(context, body, cursor)
            for path in paths.as_slice() {
                if !path.root.parameter {
                    throw CheckError(CheckPhase.Ownership, item.span, "returned view escapes its local source")
                }
                if path.root.index == expected { continue }
                if let present(origins) = scope.view_sources.get(scope.functions[context.owner.index].declaration.index),
                    origins.contains(path.root.index) { continue }
                throw CheckError(CheckPhase.Ownership, item.span, "returned view must come from the declared input sources")
            }
            return
        }
        if let present(fact) = checked_fact(body, cursor) {
            if let present(ValueType.Text(SliceBacking.Static) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)) = fact.scalar { return }
            match fact.binding {
                present(Binding.ByteReborrow(_, _, source)) => {
                    if !from_self && source == present(expected) { return }
                    break
                },
                present(Binding.BorrowReceiver(operand)) => {
                    cursor = operand
                    continue
                },
                present(Binding.Function(target) | Binding.ValueReceiverCall(target)) => {
                    let signature = read context.declarations[target.module_index].functions[target.index]
                    let callee = node(parsed, child(parsed, item, 0u32))
                    let arguments = node(parsed, child(parsed, item, 1u32))
                    let arg_count = (arguments.children.end - arguments.children.begin) as usize
                    let is_method = callee.kind.is(NodeKind.Field) && signature.parameters.len() == arg_count + 1usize
                    let origin = if signature.result_source.is_present() { signature.result_source }
                        else { context.types.store.region_parameter_of(signature.result) }
                    if let present(source) = origin {
                        if let present(actual) = body.view_arguments.get((cursor.index, source)) {
                            cursor = *actual
                        } else if is_method && source == 0usize {
                            cursor = child(parsed, callee, 0u32)
                        } else if is_method && source - 1usize < arg_count {
                            cursor = child(parsed, arguments, (source - 1usize) as u32)
                        } else if !is_method && source < arg_count {
                            cursor = child(parsed, arguments, source as u32)
                        } else { break }
                    } else if is_method {
                        cursor = child(parsed, callee, 0u32)
                    } else if arg_count > 0usize {
                        cursor = child(parsed, arguments, 0u32)
                    } else { break }
                    continue
                },
                present(Binding.Local(_)) => { return },
                present(Binding.Ext(_, _, a, _, _)) => {
                    if a.index != 0u32 {
                        cursor = a
                        continue
                    }
                },
                present(Binding.TextBytes(operand)) => {
                    cursor = operand
                    continue
                },
                present(Binding.Project(_, _)) | present(Binding.SliceRange(_, _, _)) => {
                    cursor = child(parsed, item, 0u32)
                    continue
                },
                present(Binding.Parameter(index)) => {
                    if index == expected { return }
                    break
                },
                _ => {}
            }
        }
        if item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.Unsafe) {
            cursor = child(parsed, item, 0u32)
        } else if item.kind.is(NodeKind.Block) && item.children.begin != item.children.end {
            cursor = parsed.children[(item.children.end - 1u32) as usize]
        } else if item.kind.is(NodeKind.Match) {
            for pos in (item.children.begin + 1u32)..item.children.end {
                let arm = node(parsed, parsed.children[pos as usize])
                if arm.children.end - arm.children.begin >= 2u32 {
                    let branch = child(parsed, arm, arm.children.end - arm.children.begin - 1u32)
                    if let present(fact) = checked_fact(body, branch), fact.scalar.is_present() {
                        try require_view_result_source(context, body, branch, source, scalar_view)
                    }
                }
            }
            return
        } else if item.kind.is(NodeKind.If) {
            let cons = child(parsed, item, 1u32)
            if let present(fact) = checked_fact(body, cons), fact.scalar.is_present() {
                try require_view_result_source(context, body, cons, source, scalar_view)
            }
            if item.children.end - item.children.begin == 3u32 {
                let alt = child(parsed, item, 2u32)
                if let present(fact) = checked_fact(body, alt), fact.scalar.is_present() {
                    try require_view_result_source(context, body, alt, source, scalar_view)
                }
            }
            return
        } else if item.kind.is(NodeKind.Unary) {
            cursor = child(parsed, item, 0u32)
        } else if item.kind.is(NodeKind.Field) || item.kind.is(NodeKind.Index) {
            cursor = child(parsed, item, 0u32)
        } else if item.kind.is(NodeKind.Call) {
            let c = node(parsed, child(parsed, item, 0u32))
            if c.kind.is(NodeKind.Field) { cursor = child(parsed, c, 0u32) }
            else if item.children.end - item.children.begin >= 2u32 {
                let args = node(parsed, child(parsed, item, 1u32))
                if args.children.begin != args.children.end { cursor = child(parsed, args, 0u32) } else { break }
            } else { break }
        } else { break }
    }
    if scalar_view {
        throw CheckError(CheckPhase.Ownership, node(parsed, cursor).span, "returned view must come from the declared input sources")
    }
    if from_self {
        throw CheckError(CheckPhase.Ownership, node(parsed, cursor).span, "returned byte view must come from the receiver")
    }
    throw CheckError(CheckPhase.Region, node(parsed, cursor).span, "returned byte-tail view must come from the declared source")
}
