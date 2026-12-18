import alloc.vec.List
import nylon_foundation.Span
import nylon_frontend.{ Binding, BodyFacts, SourceFile }
import nylon_ir.borrow_ir.{ BorrowExit, BorrowOp, BorrowValue, Place, Projection, ValueAccess }
import nylon_syntax.{ NodeId, NodeKind }
import nylon_types.{ DataType }
import nylon_types.store.records.{ ParameterMode, TypeId }
import super.super.{ Operator, child, optional_operator, value_type }
import super.{ Context, Lowering, Unsupported }
import super.dispatch_lowering.{ expression }
import super.signature_building.{ arity, canonical, node, raw_byte_product, text, type_id }
import super.view_tracking.{ static_binding, static_item_name }

pub parent fn fact_type(mut types: nylon_types.TypeStore, read facts: BodyFacts, id: NodeId): TypeId? {
    let present(fact) = facts.expression(id) else { return none }
    let present(ty) = value_type(mut types, fact) else { return none }
    present(canonical(types, ty))
}

pub parent fn binding_of(read facts: BodyFacts, id: NodeId): Binding? {
    let present(fact) = facts.expression(id) else { return none }
    fact.binding
}

// The place an expression names, materializing a temporary for other values.
pub parent fn lower_place(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context,
    mut types: nylon_types.TypeStore, id: NodeId): Place throws Unsupported {
    let item = node(source, id)
    if item.kind.is(NodeKind.Name) {
        let name = text(source, item.span)
        if let present(found) = state.lookup(name) { return found.duplicate() }
        if let present(binding) = binding_of(facts, id) {
            match binding {
                Binding.StaticScalar(sid) | Binding.StaticAtomic(sid) | Binding.StaticAggregate(sid) => {
                    if let present(ty) = fact_type(mut types, facts, id) {
                        let loc = state.static_local(sid, ty, state.exclusive, item.span)
                        return Place.of_local(loc)
                    }
                },
                _ => {}
            }
        }
        // A static item the facts leave unbound and untyped (a static cell passed by reference,
        // such as `stream_state(STDIN_STATE, ...)`) is static storage: a view of it is a static loan.
        if static_binding(facts, id) && static_item_name(name.as_slice()) {
            let ty = fact_type(mut types, facts, id).or(TypeId.unknown())
            return Place.of_local(state.unchecked_local(context.literal_static + 1usize, ty, item.span))
        }
    }
    if item.kind.is(NodeKind.Group) && arity(item) == 1usize {
        return try lower_place(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
    }
    if item.kind.is(NodeKind.Unary), let present(Operator.Dereference) = optional_operator(source, item) {
        var place = try lower_place(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
        // Memory behind a raw pointer is unchecked, as in the seed: reading the pointer is the
        // only tracked use, and what it points at lives outside any local's storage.
        // A byte view's pointer form (`<read_bytes>`, `<raw_bytes>`) is the same raw pointer and length.
        if let present(base) = state.place_type(types, place),
            (types.is_pointer(base) && !types.is_view(base) && !types.byte_slice_pointer_of(DataType.Store(base)).is_present()) ||
            raw_byte_product(types, base) {
            let _ = state.emit(BorrowOp.Load, base, ValueAccess.Owned, List<BorrowValue>(), present(take place), item.span)
            var pointee = if types.is_pointer(base) { types.pointer(base).payload } else { base }
            // A generic callee's `*mut T` leaves the pointee as its own parameter or Unit; the facts know it.
            let unit_index = type_id(DataType.from_scalar(nylon_types.Scalar.Unit)).index
            if pointee.is_unknown() || pointee.index == unit_index || types.is_parameter(pointee) {
                if let present(found) = fact_type(mut types, facts, id), !found.is_unknown(), found.index != unit_index {
                    pointee = found
                } else if let present(found) = fact_type(mut types, facts, child(source.syntax, item, 0usize)),
                    types.is_pointer(found) && !types.is_view(found) {
                    pointee = types.pointer(found).payload
                }
            }
            // Dereferencing an unchecked raw pointer leaves the target unresolved so it neither
            // aliases a shared static local nor falsely marks raw-pointer-backed returns as static.
            let raw_ty = types.pointer_type(pointee, ParameterMode.Mut)
            let slot = state.declare(b"<raw>".to_vec(), raw_ty, false, item.span)
            var raw_place = Place.of_local(slot)
            raw_place.project(Projection.dereference())
            return raw_place
        }
        // A pattern binding of a view's referent already holds the value: `*found` names it as is.
        let derefs = if let present(base) = state.place_type(types, place) { types.is_view(base) || types.is_pointer(base) } else { true }
        if derefs { place.project(Projection.dereference()) }
        return place
    }
    if item.kind.is(NodeKind.Index) && arity(item) == 2usize {
        return try index_place(mut state, source, facts, context, mut types, id)
    }
    // `Shape.Dot`, `Type.CONSTANT`: a member the facts bind to a value names no place of this body.
    let value_member = if item.kind.is(NodeKind.Field) {
        match binding_of(facts, id) {
            present(Binding.ConstructVariant(_) | Binding.EnumVariant(_) | Binding.Constant(_) | Binding.ConstantText(_, _) |
                Binding.AtomicOrder(_) | Binding.TypeIdentity(_) | Binding.TypeName(_) | Binding.FunctionAddress(_) | Binding.Function(_)) => true,
            _ => false
        }
    } else { false }
    if item.kind.is(NodeKind.Field) && arity(item) == 2usize && !value_member {
        var place = try lower_place(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
        let present(base) = state.place_type(types, place) else { throw Unsupported(item.span, 369u32) }
        var owner = base
        while types.is_view(owner) || types.is_pointer(owner) {
            place.project(Projection.dereference())
            owner = if types.is_view(owner) { types.view(owner).payload } else { types.pointer(owner).payload }
        }
        if !types.is_product(owner) { throw Unsupported(item.span, 375u32) }
        if let present(binding) = binding_of(facts, id) {
            let bound_idx: usize? = match binding {
                Binding.Project(_, idx) | Binding.ProjectPlace(_, idx) | Binding.LoadField(_, idx) | Binding.ReadResultField(_, idx) | Binding.InitializeResultField(_, idx) => present(idx),
                Binding.TakeProductField(_, _, idx, _) => present(idx),
                _ => none
            }
            if let present(idx) = bound_idx, idx < types.product(owner).fields.len(),
                !types.product(owner).fields[idx].ty.is_unknown() {
                place.project(Projection.field(idx as u32))
                return place
            }
        }
        let member = text(source, node(source, child(source.syntax, item, 1usize)).span)
        for field in 0usize..types.product(owner).fields.len() {
            if types.product(owner).fields[field].name.as_slice() == member.as_slice() {
                if !types.product(owner).fields[field].ty.is_unknown() {
                    place.project(Projection.field(field as u32))
                    return place
                }
                break
            }
        }
        // Numeric tuple field projection (e.g. pair.0, pair.1).
        let field_count = types.product(owner).fields.len()
        if !member.is_empty() && field_count > 0usize {
            let max_idx = field_count - 1usize
            var parsed_idx = 0usize
            var all_digits = true
            for pos in 0usize..member.len() {
                let b = member[pos]
                if b >= b'0' && b <= b'9' {
                    let digit = (b - b'0') as usize
                    if parsed_idx > max_idx / 10usize || (parsed_idx == max_idx / 10usize && digit > max_idx % 10usize) {
                        all_digits = false
                        break
                    }
                    parsed_idx = parsed_idx * 10usize + digit
                } else { all_digits = false; break }
            }
            if all_digits && parsed_idx < field_count,
                !types.product(owner).fields[parsed_idx].ty.is_unknown() {
                place.project(Projection.field(parsed_idx as u32))
                return place
            }
        }
        // A member the borrow types do not spell (such as a builtin's field) stays an opaque part of its owner.
        if let present(member_ty) = fact_type(mut types, facts, id) {
            place.project(Projection.opaque(member_ty))
            return place
        }
        throw Unsupported(item.span, 408u32)
    }
    // Byte text is a static array, as in the seed: a borrow of it is a borrow of static
    // storage and outlives the scope that spelled it.
    if item.kind.is(NodeKind.Text), let present(spelled) = fact_type(mut types, facts, id) {
        let ty = if types.is_view(spelled) { types.view(spelled).payload } else { spelled }
        let local_id = state.literal_local(context.literal_static, ty, item.span)
        return Place.of_local(local_id)
    }
    // The temporary itself is what an exclusive borrow takes; its expression is evaluated as usual.
    let exclusive = state.exclusive
    state.exclusive = false
    let value = try expression(mut state, source, facts, context, mut types, id)
    state.exclusive = exclusive
    let local_id = state.declare(b"<temporary>".to_vec(), value.ty, true, item.span)
    state.store(Place.of_local(local_id), value, item.span)
    Place.of_local(local_id)
}

pub parent fn variant_index(read types: nylon_types.TypeStore, ty: TypeId, read name: List<u8>): usize? {
    if !types.is_product(ty) { return none }
    for index in 0usize..types.product(ty).variants.len() {
        if types.product(ty).variants[index].name.as_slice() == name.as_slice() { return present(index + 0usize) }
    }
    none
}

pub parent fn field_index(read types: nylon_types.TypeStore, ty: TypeId, read name: List<u8>): usize? {
    if !types.is_product(ty) { return none }
    for index in 0usize..types.product(ty).fields.len() {
        if types.product(ty).fields[index].name.as_slice() == name.as_slice() { return present(index + 0usize) }
    }
    none
}

pub parent fn variant_field_index(read types: nylon_types.TypeStore, ty: TypeId, variant: usize, read name: List<u8>): usize? {
    if !types.is_product(ty) || variant >= types.product(ty).variants.len() { return none }
    let record = read types.product(ty)
    var qualified = record.variants[variant].name.as_slice().to_vec()
    qualified.push(b'.')
    for byte in name.as_slice() { qualified.push(byte) }
    for field in record.variants[variant].fields.as_slice() {
        let index = field as usize
        if index < record.fields.len() &&
            (record.fields[index].name.as_slice() == name.as_slice() || record.fields[index].name.as_slice() == qualified.as_slice()) {
            return present(index)
        }
    }
    none
}

// The element type of a slice, array or indexable container, or unknown.
pub parent fn element_of(read types: nylon_types.TypeStore, ty: TypeId): TypeId {
    if types.is_slice(ty) { return types.slice(ty).element }
    if !types.is_product(ty) { return TypeId.unknown() }
    if !types.product(ty).components.is_empty() { return types.product(ty).components[0usize] }
    if !types.product(ty).generic_arguments.is_empty() { return types.product(ty).generic_arguments[0usize] }
    TypeId.unknown()
}

// Follows views from a matched place to the value it denotes.
pub parent fn through_views(read state: Lowering, read types: nylon_types.TypeStore, mut place: Place, span: Span): TypeId throws Unsupported {
    var present_type = state.place_type(types, place)
    // An optional cell's view stands for the optional itself: `present` binds the view as is.
    if place.fields.is_empty() && place.root >= 0i64, (place.root as usize) < state.function.locals.len(),
        state.function.locals[place.root as usize].name.as_slice() == b"<cell>", let present(ty) = present_type {
        return ty
    }
    loop {
        let present(ty) = present_type else { throw Unsupported(span, 445u32) }
        if !types.is_view(ty) { return ty }
        place.project(Projection.dereference())
        present_type = present(types.view(ty).payload)
    }
}

pub parent fn index_place(mut state: Lowering, read source: SourceFile, read facts: BodyFacts, read context: Context, mut types: nylon_types.TypeStore, id: NodeId): Place throws Unsupported {
    let item = node(source, id)
    let exclusive = state.exclusive
    state.exclusive = false
    // An element of a static array, whose name the facts type only as a constant array (no data type), lives in static storage.
    let base_node = node(source, child(source.syntax, item, 0usize))
    // An element of a constant or static array (`TABLE[at]`) is read out of static storage, as the IR builder does.
    if let present(Binding.ConstantArrayIndex(_)) = binding_of(facts, id), !exclusive, let present(found) = fact_type(mut types, facts, id) {
        let _ = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 1usize))
        let element = if types.is_view(found) { types.view(found).payload } else { found }
        return Place.of_local(state.unchecked_local(context.literal_static + 1usize, element, item.span))
    }
    if base_node.kind.is(NodeKind.Name) && !exclusive && state.lookup(text(source, base_node.span)).is_none() &&
        fact_type(mut types, facts, child(source.syntax, item, 0usize)).is_none(), let present(found) = fact_type(mut types, facts, id) {
        let _ = try expression(mut state, source, facts, context, mut types, child(source.syntax, item, 1usize))
        let element = if types.is_view(found) { types.view(found).payload } else { found }
        return Place.of_local(state.unchecked_local(context.literal_static + 1usize, element, item.span))
    }
    var place = try lower_place(mut state, source, facts, context, mut types, child(source.syntax, item, 0usize))
    let base = try through_views(state, types, mut place, item.span)
    let index_id = child(source.syntax, item, 1usize)
    let index = node(source, index_id)
    var element = element_of(types, base)
    let mode = if exclusive { ParameterMode.Mut } else { ParameterMode.Read }
    let access = if exclusive { ValueAccess.Mut } else { ValueAccess.Read }
    var operands = List<BorrowValue>()
    var view = TypeId.unknown()
    var op = if exclusive { BorrowOp.ArrayBorrowMut } else { BorrowOp.ArrayBorrowRead }
    var constant: i64 = -1i64
    if index.kind.is(NodeKind.Range) {
        for bound in 0usize..arity(index) {
            let value = try expression(mut state, source, facts, context, mut types, child(source.syntax, index, bound))
            { let copied0 = value; operands.push(copied0) }
        }
        // A range of an array or slice whose fact names a raw byte view (`mut bytes[..]` for a byte parameter)
        // is the slice of the base's elements.
        let found = if let present(f) = fact_type(mut types, facts, id) { f }
            else if !element.is_unknown() { types.slice_type(element) }
            else { throw Unsupported(item.span, 472u32) }
        view = if types.is_view(found) {
            if exclusive && (if let ParameterMode.Mut = types.view(found).mode { false } else { true }) {
                types.view_type(types.view(found).payload, ParameterMode.Mut, types.view(found).lifetime)
            } else { found }
        } else { types.view_type(found, mode) }
        op = if exclusive { BorrowOp.SliceBorrowMut } else { BorrowOp.SliceBorrowRead }
    } else {
        let value = try expression(mut state, source, facts, context, mut types, index_id)
        { let copied0 = value; operands.push(copied0) }
        if element.is_unknown() {
            let present(found) = fact_type(mut types, facts, id) else { throw Unsupported(item.span, 479u32) }
            element = if types.is_view(found) { types.view(found).payload } else { found }
        }
        view = types.view_type(element, mode)
        if types.is_slice(base) { op = if exclusive { BorrowOp.SliceBorrowMut } else { BorrowOp.SliceBorrowRead } }
        if let present(fact) = facts.expression(index_id), let present(bits) = fact.integer, bits < 65536u128 {
            constant = bits as i64
        }
    }
    let selected = state.emit(op, view, access, take operands, present(take place), item.span)
    if state.live {
        let at = state.last()
        state.function.blocks[state.current].instructions[at].number = constant
    }
    let held = state.declare(b"<element>".to_vec(), view, true, item.span)
    state.store(Place.of_local(held), selected, item.span)
    var result = Place.of_local(held)
    result.project(Projection.dereference())
    result
}

// The path name of a variant pattern, and where its operands begin.
pub parent fn pattern_parts(read source: SourceFile, id: NodeId): (List<u8>, usize) {
    let item = node(source, id)
    var opening = item.span.end
    var at = item.span.begin as usize
    while at < item.span.end as usize {
        let byte = source.bytes[at]
        if byte == b'(' || byte == b'{' {
            opening = at as u32
            break
        }
        at += 1usize
    }
    var name = List<u8>()
    var first = 0usize
    while first < arity(item) {
        let part = node(source, child(source.syntax, item, first))
        if part.span.begin >= opening { break }
        name = text(source, part.span)
        first += 1usize
    }
    if arity(item) == 0usize { name = text(source, item.span) }
    (take name, first)
}

pub parent fn literal_value(mut state: Lowering, read source: SourceFile, ty: TypeId, id: NodeId): BorrowValue {
    let item = node(source, id)
    let value = state.emit(BorrowOp.Constant, ty, ValueAccess.Owned, List<BorrowValue>(), none, item.span)
    let spelled = text(source, item.span)
    if state.live && spelled.as_slice() == b"0" {
        let at = state.last()
        state.function.blocks[state.current].instructions[at].zero_constant = true
    }
    value
}

pub parent fn compare(mut state: Lowering, left: BorrowValue, right: BorrowValue, span: Span): BorrowValue {
    var operands = List<BorrowValue>()
    { let copied0 = left; operands.push(copied0) }
    { let copied0 = right; operands.push(copied0) }
    state.emit(BorrowOp.Binary, type_id(DataType.from_scalar(nylon_types.Scalar.Bool)), ValueAccess.Owned, take operands, none, span)
}

pub parent fn variant_branch(mut state: Lowering, read place: Place, variant: usize, yes: usize, no: usize, span: Span): Unit {
    let test = state.emit(BorrowOp.VariantTest, type_id(DataType.from_scalar(nylon_types.Scalar.Bool)), ValueAccess.Owned, List<BorrowValue>(), present(place.duplicate()), span)
    if state.live {
        let at = state.last()
        state.function.blocks[state.current].instructions[at].number = variant as i64
    }
    state.terminate(BorrowExit.Branch, present(test), yes, no, span)
}

// Whether `name` is `present` or `none` matched against a nullable thin pointer (an optional pointer stored as the pointer).
pub parent fn nullable_pointer_variant(read types: nylon_types.TypeStore, ty: TypeId, read name: List<u8>): bool {
    // A view is never optional itself, so `present`/`none` against one is an optional cell's view.
    if !types.is_pointer(ty) && !types.is_view(ty) { return false }
    name.as_slice() == b"present".as_slice() || name.as_slice() == b"none".as_slice()
}

// Branches on whether a nullable pointer is set; the borrow check treats both ways as possible.
pub parent fn pointer_branch(mut state: Lowering, read place: Place, ty: TypeId, yes: usize, no: usize, span: Span): Unit {
    let value = state.emit(BorrowOp.Load, ty, ValueAccess.Owned, List<BorrowValue>(), present(place.duplicate()), span)
    state.terminate(BorrowExit.Branch, present(value), yes, no, span)
}

// The scalar a primitive type annotation spells.
pub parent fn primitive_annotation(read spelling: [u8]): nylon_types.Scalar? {
    let scalar = if read spelling == b"i8" { nylon_types.Scalar.I8 } else if read spelling == b"i16" { nylon_types.Scalar.I16 }
        else if read spelling == b"i32" { nylon_types.Scalar.I32 } else if read spelling == b"i64" { nylon_types.Scalar.I64 }
        else if read spelling == b"i128" { nylon_types.Scalar.I128 } else if read spelling == b"isize" { nylon_types.Scalar.Isize }
        else if read spelling == b"u8" { nylon_types.Scalar.U8 } else if read spelling == b"u16" { nylon_types.Scalar.U16 }
        else if read spelling == b"u32" { nylon_types.Scalar.U32 } else if read spelling == b"u64" { nylon_types.Scalar.U64 }
        else if read spelling == b"u128" { nylon_types.Scalar.U128 } else if read spelling == b"usize" { nylon_types.Scalar.Usize }
        else if read spelling == b"bool" { nylon_types.Scalar.Bool } else if read spelling == b"char" { nylon_types.Scalar.Char }
        else if read spelling == b"f32" { nylon_types.Scalar.F32 } else if read spelling == b"f64" { nylon_types.Scalar.F64 }
        else { return none }
    present(scalar)
}
