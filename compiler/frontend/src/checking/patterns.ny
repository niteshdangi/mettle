import alloc.hash_map.{ Map, Set }
import alloc.vec.List
import nylon_foundation.{ Diagnostics, Span }
import nylon_syntax.{ Kind, NodeId, NodeKind, Parsed, SyntaxNode, character_value }
import nylon_types.{ DataType, EffectPayload, EnumId, FieldType, Pointee, PointerAccess, ProductId, Scalar, ScalarArray, SliceBacking, SliceElement, TypeId }
import super.super.{ Binding, Body, CellSource, CheckError, CheckPhase, Context, Fact, Local, ModuleVisibility, NominalType, ProductDemand, ValueType, checked_fact, checked_place, child, enumeration, expression, integer, macro_reference_scope, module_path_target, module_target, name, node, operator_span, optional_cell_match, owned_product_value, require_cell_result_source, require_type, source_file, take_owned_place, ungroup, unsupported, visible_at }
import super.super.types.type_resolution.tuple_key_from_values
import super.loans.LoanMode
import super.places.loan_place
import super.store_support.{ require_value_type, store_enum_id, store_enum_variant, store_index_info, store_product_id, store_scalar, store_to_data_type, store_tuple_components, store_types_compatible, store_unify, store_unwrap_view, store_value_type, value_is_non_scalar, value_is_owned, value_scalar }

// The binding in a match arm's pattern spelled like this name, if any.
internal fn arm_pattern_binding(read bytes: [u8], read parsed: Parsed, arm: SyntaxNode, read wanted: [u8]): SyntaxNode? {
    if arm.children.end == arm.children.begin { return none }
    var pending = List<NodeId>()
    pending.push(child(parsed, arm, 0u32))
    while let present(id) = pending.pop() {
        let item = node(parsed, id)
        if item.kind.is(NodeKind.Name) {
            if read bytes[item.span.begin as usize..item.span.end as usize] == wanted { return present(item) }
            continue
        }
        for position in item.children.begin..item.children.end {
            let next = parsed.children[position as usize]
            pending.push(next)
        }
    }
    none
}

// A payload bound by a match without `take` is a view; moving it out is diagnosed at its binding.
internal fn borrowed_payload_move(mut body: Body, binding: SyntaxNode, read spelling: [u8]): CheckError {
    body.detail = alloc.string.from_text("pattern binding '")
    body.detail.push_str(alloc.string.String.from_utf8_lossy(spelling).as_text())
    body.detail.push_str("' moves a non-copyable payload out of a viewed scrutinee")
    CheckError(CheckPhase.Ownership, binding.span, "pattern binding moves a non-copyable payload out of a viewed scrutinee")
}

// The pattern binding of the innermost enclosing match arm that this name refers to.
internal fn enclosing_arm_binding<region r>(read context: Context<region r>, id: NodeId): SyntaxNode? {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let value = node(parsed, id)
    if !value.kind.is(NodeKind.Name) { return none }
    let spelling = read bytes[value.span.begin as usize..value.span.end as usize]
    var cursor = id.index as usize
    var index = cursor + 1usize
    while index < parsed.nodes.len() {
        let item = parsed.nodes[index]
        var parent = false
        for position in item.children.begin..item.children.end {
            if parsed.children[position as usize].index as usize == cursor { parent = true; break }
        }
        if parent {
            if item.kind.is(NodeKind.Arm) {
                if let present(binding) = arm_pattern_binding(bytes, parsed, item, spelling) { return present(binding) }
            }
            if item.kind.is(NodeKind.Function) || item.kind.is(NodeKind.Closure) { return none }
            cursor = index
        }
        index += 1usize
    }
    none
}

// Whether a branch value names a payload bound by this arm's pattern.
fn escaping_arm_binding<region r>(read context: Context<region r>, arm: SyntaxNode, branch: NodeId): SyntaxNode? {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let value = node(parsed, ungroup(parsed, branch))
    if !value.kind.is(NodeKind.Name) { return none }
    arm_pattern_binding(bytes, parsed, arm, read bytes[value.span.begin as usize..value.span.end as usize])
}

internal fn enum_owner<region r>(read context: Context<region r>, read body: Body, owner: SyntaxNode,
    expected: EnumId? = none, generic_origin: bool = false): EnumId? throws CheckError {
    let parsed = read context.source.syntax
    let owner = if owner.kind.is(NodeKind.GenericApply) { node(parsed, child(parsed, owner, 0u32)) } else { owner }
    let (scope, identifier) = if owner.kind.is(NodeKind.Field) {
        (try module_target(context, body, node(parsed, child(parsed, owner, 0u32)), owner.span),
            node(parsed, child(parsed, owner, 1u32)))
    } else { (context.owner.module_index, owner) }
    try enum_type(context, scope, identifier, expected, generic_origin)
}

// `generic_origin` asks for the unapplied generic enum itself instead of rejecting it when no
// expected application names its type arguments.
internal fn enum_type<region r>(read context: Context<region r>, scope: usize, identifier: SyntaxNode,
    expected: EnumId? = none, generic_origin: bool = false): EnumId? throws CheckError {
    let spelling = try name(context.source.bytes.as_slice(), context.source.syntax, identifier)
    let declarations = read context.declarations[scope]
    let (target, visibility) = if let present(target) = declarations.type_names.get(spelling) {
        (present(*target), target.visibility(context.declarations))
    } else if let present(imported) = declarations.imports.get(spelling) {
        (imported.nominal, if imported.nominal_exported { ModuleVisibility.Public } else { ModuleVisibility.Private })
    } else { (none, ModuleVisibility.Private) }
    if let present(target) = target {
        if !visible_at(context.sources, scope, context.owner.module_index, visibility) {
            throw CheckError(CheckPhase.Name, identifier.span, "enum type is private")
        }
        let resolved_id: EnumId? = match target {
            NominalType.Enumeration(id) => present(id),
            NominalType.Alias(aid) => {
                if let super.super.AliasState.Resolved(nylon_types.Pointee.Enumeration(id)) = context.declarations[aid.module_index].aliases[aid.index].state {
                    present(id)
                } else { none }
            },
            _ => none
        }
        if let present(id) = resolved_id {
            if !context.declarations[id.module_index].enumerations[id.index].parameters.is_empty() {
                if let present(concrete) = expected {
                    let target_enum = read context.declarations[concrete.module_index].enumerations[concrete.index]
                    if let present(application) = target_enum.application.as_view(), application.origin.is(id) {
                        return present(concrete)
                    }
                    if target_enum.name.as_slice() == context.declarations[id.module_index].enumerations[id.index].name.as_slice() &&
                        target_enum.variants.len() == context.declarations[id.module_index].enumerations[id.index].variants.len() {
                        return present(concrete)
                    }
                }
                if generic_origin { return present(id) }
                throw unsupported(identifier.span)
            }
            return present(id)
        }
    }
    none
}

internal fn pattern_enum(value: ValueType?, span: Span): EnumId throws CheckError {
    let present(ValueType.Enumeration(owner)) = value else { throw unsupported(span) }
    owner
}

internal fn pattern_enum_in_context<region r>(read context: Context<region r>, value: ValueType?, span: Span): EnumId throws CheckError {
    if let present(ValueType.Enumeration(owner)) = value { return owner }
    if let present(ValueType.Store(tid)) = value, let present(owner) = store_enum_id(context, tid) {
        return owner
    }
    throw unsupported(span)
}

internal fn check_store_sum_pattern<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    sum_tid: TypeId, bind_payload: bool = true, read_payload: bool = false, register_bindings: bool = true,
    writable: bool = false): usize? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let item = node(parsed, id)
    if item.kind.is(NodeKind.PatternWildcard) { return none }
    if item.kind.is(NodeKind.PatternAt) {
        let name_id = child(parsed, item, 0u32)
        let sub_id = child(parsed, item, 1u32)
        if bind_payload && !read_payload && !context.types.store.is_copy(sum_tid) &&
            !node(parsed, sub_id).kind.is(NodeKind.PatternWildcard) {
            throw CheckError(CheckPhase.Ownership, item.span, "non-Copy at-pattern cannot move both whole value and payload")
        }
        let vt = store_value_type(context, sum_tid)
        let sp = try name(bytes, parsed, node(parsed, name_id))
        let slot = if register_bindings {
            let b = Binding.Local(body.local_count)
            body.local_count += 1usize
            body.bind_local(take sp, Local(present(vt), b, writable))
            b
        } else {
            let present(existing) = context.resolve(body, sp) else {
                throw CheckError(CheckPhase.Name, node(parsed, name_id).span, "or-pattern alternatives must bind identical names")
            }
            existing.binding
        }
        body.record(name_id, Fact(present(vt), present(slot), none))
        return try check_store_sum_pattern(context, mut body, sub_id, sum_tid, bind_payload, read_payload, register_bindings, writable)
    }
    if item.kind.is(NodeKind.Name) {
        if register_bindings {
            let sp = try name(bytes, parsed, item)
            let vt = store_value_type(context, sum_tid)
            let slot = Binding.Local(body.local_count)
            body.local_count += 1usize
            body.bind_local(take sp, Local(present(vt), slot, writable))
            body.record(id, Fact(present(vt), present(slot), none))
        }
        return none
    }
    if !item.kind.is(NodeKind.PatternVariant) { throw unsupported(item.span) }
    var path = List<SyntaxNode>()
    var delimiter = item.tokens.end
    for index in item.tokens.begin..item.tokens.end {
        let token = parsed.tokens[index as usize]
        if token.kind.is(Kind.Symbol) && read bytes[token.span.begin as usize..token.span.end as usize] == b"(" {
            delimiter = index
            break
        }
    }
    var position = item.children.begin
    while position < item.children.end {
        let component = node(parsed, parsed.children[position as usize])
        if component.tokens.begin >= delimiter { break }
        path.push(component)
        position += 1u32
    }
    let present(member) = path.pop() else { throw unsupported(item.span) }
    let variant_name = try name(bytes, parsed, member)
    let present((ordinal, payload_tids)) = store_enum_variant(context, sum_tid, variant_name.as_slice()) else {
        throw CheckError(CheckPhase.Name, member.span, "unknown enum variant")
    }
    let actual_arity = (item.children.end - position) as usize
    if payload_tids.len() != actual_arity {
        if payload_tids.is_empty() { throw CheckError(CheckPhase.Type, item.span, "fieldless enum pattern cannot have payloads") }
        throw CheckError(CheckPhase.Type, item.span, "pattern payload count does not match variant")
    }
    for i in 0usize..payload_tids.len() {
        let child_id = parsed.children[position as usize + i]
        let elem_vt = store_value_type(context, payload_tids[i])
        let _ = try check_subpattern(context, mut body, child_id, elem_vt, bind_payload && !read_payload, register_bindings, writable)
    }
    let binding = if payload_tids.is_empty() && !read_payload && context.types.store.is_copy(sum_tid) {
        Binding.PatternVariant(ordinal as u128)
    } else {
        Binding.PayloadPattern(ordinal, position)
    }
    body.record(id, Fact(present(store_value_type(context, sum_tid)), present(binding), none))
    present(ordinal)
}

internal fn bind_store_tuple_pattern<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    tid: TypeId, read elems: [TypeId], register_bindings: bool = true): Unit throws CheckError {
    let parsed = read context.source.syntax
    let pattern = node(parsed, id)
    if !pattern.kind.is(NodeKind.PatternTuple) { throw unsupported(pattern.span) }
    if (pattern.children.end - pattern.children.begin) as usize != elems.len() {
        throw CheckError(CheckPhase.Type, pattern.span, "pattern length does not match")
    }
    for i in 0usize..elems.len() {
        let elem_id = child(parsed, pattern, i as u32)
        let elem_vt = store_value_type(context, elems[i])
        let _ = try check_subpattern(context, mut body, elem_id, elem_vt, false, register_bindings)
    }
    body.record(id, Fact(present(store_value_type(context, tid)), present(Binding.TuplePattern), none))
}

internal fn pattern_variant<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    owner: EnumId, bind_payload: bool = false, read_payload: bool = false, register_bindings: bool = true,
    writable: bool = false): usize? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let item = node(parsed, id)
    if item.kind.is(NodeKind.PatternWildcard) { return none }
    if item.kind.is(NodeKind.PatternAt) {
        let name_id = child(parsed, item, 0u32)
        let sub_id = child(parsed, item, 1u32)
        if bind_payload && !read_payload && !context.declarations[owner.module_index].enumerations[owner.index].copyable &&
            !node(parsed, sub_id).kind.is(NodeKind.PatternWildcard) {
            throw CheckError(CheckPhase.Ownership, item.span, "non-Copy at-pattern cannot move both whole value and payload")
        }
        let vt = ValueType.Enumeration(owner)
        let sp = try name(bytes, parsed, node(parsed, name_id))
        let slot = if register_bindings {
            let b = Binding.Local(body.local_count)
            body.local_count += 1usize
            body.bind_local(take sp, Local(present(vt), b, writable))
            if read_payload && value_is_owned(context, present(vt)) {
                let _ = body.read_enum_bindings.insert(body.local_count - 1usize)
            }
            b
        } else {
            let present(existing) = context.resolve(body, sp) else {
                throw CheckError(CheckPhase.Name, node(parsed, name_id).span, "or-pattern alternatives must bind identical names")
            }
            existing.binding
        }
        body.record(name_id, Fact(present(vt), present(slot), none))
        return try pattern_variant(context, mut body, sub_id, owner, bind_payload, read_payload, register_bindings, writable)
    }
    if item.kind.is(NodeKind.Name) {
        if register_bindings {
            let sp = try name(bytes, parsed, item)
            let slot = Binding.Local(body.local_count)
            body.local_count += 1usize
            body.bind_local(take sp, Local(present(ValueType.Enumeration(owner)), slot, writable))
            if read_payload && !context.declarations[owner.module_index].enumerations[owner.index].copyable {
                let _ = body.read_enum_bindings.insert(body.local_count - 1usize)
            }
            body.record(id, Fact(present(ValueType.Enumeration(owner)), present(slot), none))
        }
        return none
    }
    if !item.kind.is(NodeKind.PatternVariant) && !item.kind.is(NodeKind.PatternProduct) { throw unsupported(item.span) }
    var path = List<SyntaxNode>()
    var delimiter = item.tokens.end
    for index in item.tokens.begin..item.tokens.end {
        let token = parsed.tokens[index as usize]
        if token.kind.is(Kind.Symbol) &&
            (read bytes[token.span.begin as usize..token.span.end as usize] == b"(" ||
             read bytes[token.span.begin as usize..token.span.end as usize] == b"{") {
            delimiter = index
            break
        }
    }
    var position = item.children.begin
    while position < item.children.end {
        let component = node(parsed, parsed.children[position as usize])
        if component.tokens.begin >= delimiter { break }
        if let present(scope) = macro_reference_scope(context.source, component.span.begin), scope != context.owner.module_index {
            throw unsupported(component.span)
        }
        path.push(component)
        position += 1u32
    }
    let present(member) = path.pop() else { throw unsupported(item.span) }
    let present(identifier) = path.pop() else { throw unsupported(item.span) }
    let scope = if path.is_empty() { context.owner.module_index }
        else { try module_path_target(context, path.as_slice(), item.span) }
    let present(actual) = try enum_type(context, scope, identifier, present(owner)) else {
        throw CheckError(CheckPhase.Name, identifier.span, "unknown enum type in pattern")
    }
    let enumeration = read context.declarations[actual.module_index].enumerations[actual.index]
    let spelling = try name(bytes, parsed, member)
    let present(index) = enumeration.variant_indices.get(spelling) else {
        throw CheckError(CheckPhase.Name, member.span, "unknown enum variant")
    }
    if !actual.is(owner) {
        throw CheckError(CheckPhase.Type, item.span, "enum pattern does not match the scrutinee type")
    }
    let ordinal = *index
    let variant = read enumeration.variants[ordinal]
    let fields = read variant.types
    if item.kind.is(NodeKind.PatternProduct) {
        let esrc = source_file(context.sources, actual.module_index)
        let eparsed = read esrc.syntax
        let ebytes = esrc.bytes.as_slice()
        var field_names = List<List<u8>>()
        for fpos in variant.fields.begin..variant.fields.end {
            let entry = node(eparsed, eparsed.children[fpos as usize])
            if entry.kind.is(NodeKind.Members) {
                for mpos in entry.children.begin..entry.children.end {
                    let member = node(eparsed, eparsed.children[mpos as usize])
                    let fname_node = node(eparsed, child(eparsed, member, 0u32))
                    field_names.push(try name(ebytes, eparsed, fname_node))
                }
            }
        }
        var bound = Set<List<u8>>()
        var ppos = position
        while ppos < item.children.end {
            let fchild_id = parsed.children[ppos as usize]
            let fchild = node(parsed, fchild_id)
            ppos += 1u32
            if fchild.kind.is(NodeKind.PatternRest) { continue }
            if !fchild.kind.is(NodeKind.PatternField) { throw unsupported(fchild.span) }
            let fname_id = child(parsed, fchild, 0u32)
            let fname = try name(bytes, parsed, node(parsed, fname_id))
            var found_idx: usize? = none
            for fi in 0usize..field_names.len() {
                if field_names[fi].as_slice() == fname.as_slice() {
                    found_idx = present(fi)
                    break
                }
            }
            let present(fi) = found_idx else {
                throw CheckError(CheckPhase.Name, node(parsed, fname_id).span, "unknown field in struct variant pattern")
            }
            let ty = fields[fi]
            let value = present(ValueType.from_data(context.types.store, ty))
            let has_sub = fchild.children.end - fchild.children.begin == 2u32
            let sub_id = if has_sub { child(parsed, fchild, 1u32) } else { fname_id }
            let sub_node = node(parsed, sub_id)
            if sub_node.kind.is(NodeKind.PatternWildcard) { continue }
            if !sub_node.kind.is(NodeKind.Name) {
                let _ = try check_subpattern(context, mut body, sub_id, ValueType.from_data(context.types.store, ty), bind_payload && !read_payload, register_bindings)
                continue
            }
            let spelling_b = try name(bytes, parsed, sub_node)
            if !bound.insert(spelling_b.as_slice().to_vec()) {
                throw CheckError(CheckPhase.Name, sub_node.span, "duplicate pattern binding")
            }
            let slot = if register_bindings {
                let b = Binding.Local(body.local_count)
                body.local_count += 1usize
                body.bind_local(take spelling_b, Local(value, b, false))
                b
            } else {
                let present(existing) = context.resolve(body, spelling_b) else {
                    throw CheckError(CheckPhase.Name, sub_node.span, "or-pattern alternatives must bind identical names")
                }
                existing.binding
            }
            body.record(sub_id, Fact(value, present(slot), none))
        }
        body.record(id, Fact(present(ValueType.Enumeration(owner)), present(Binding.PayloadPattern(ordinal, position)), none))
        return present(ordinal)
    }
    if fields.len() != (item.children.end - position) as usize {
        if fields.is_empty() { throw CheckError(CheckPhase.Type, item.span, "fieldless enum pattern cannot have payloads") }
        throw CheckError(CheckPhase.Type, item.span, "pattern payload count does not match variant")
    }
    let binding = if fields.is_empty() && !read_payload && enumeration.copyable { Binding.PatternVariant(variant.discriminant_bits) } else {
        if !fields.is_empty() && !bind_payload && !read_payload { throw unsupported(item.span) }
        var bound = Set<List<u8>>()
        for index in 0usize..fields.len() {
            let child_id = parsed.children[position as usize + index]
            let subpattern = node(parsed, child_id)
            let ty = fields[index]
            let ty_scalar = ty.scalar()
            if let present(scalar) = ty_scalar,
                subpattern.kind.is(NodeKind.PatternLiteral) || subpattern.kind.is(NodeKind.PatternRange) ||
                subpattern.kind.is(NodeKind.PatternAt) || subpattern.kind.is(NodeKind.PatternOr) {
                try check_scalar_pattern(context, mut body, child_id, scalar, register_bindings)
                continue
            }
            let value = present(if context.types.store.array_of(ty).is_present() || context.types.store.optional_payload_of(ty).is_present() || context.types.store.outcome_of(ty).is_present() ||
                context.types.store.text_backing_of(ty).is_present() || context.types.store.tracked_slice_of(ty).is_present() ||
                context.types.store.mutable_bytes_of(ty).is_present() || context.types.store.region_product_of(ty).is_present() ||
                context.types.store.exclusive_byte_descriptor_of(ty).is_present() {
                ValueType.from_data(context.types.store, ty)
            } else {
                let tid = ty.id()
                if read_payload && !context.types.store.is_copy(tid), let present(product) = store_product_id(context, tid) {
                    ValueType.ReadProduct(product)
                } else { store_value_type(context, tid) }
            })
            let slot = if subpattern.kind.is(NodeKind.PatternWildcard) { none }
            else if subpattern.kind.is(NodeKind.PatternArray) {
                let present(vt) = value else { throw unsupported(subpattern.span) }
                let _ = try check_array_pattern(context, mut body, child_id, vt, bind_payload && !read_payload, register_bindings)
                none
            } else if subpattern.kind.is(NodeKind.PatternAt) {
                let present(vt) = value else { throw unsupported(subpattern.span) }
                let _ = try check_subpattern(context, mut body, child_id, vt, bind_payload && !read_payload, register_bindings)
                none
            } else if subpattern.kind.is(NodeKind.PatternVariant) {
                if let present(opt_payload) = context.types.store.optional_payload_of(ty) {
                    let sub_arity = subpattern.children.end - subpattern.children.begin
                    if sub_arity == 0u32 { throw unsupported(subpattern.span) }
                    let sub_tag = node(parsed, child(parsed, subpattern, 0u32)).span
                    let sub_alt = try optional_pattern(read bytes[sub_tag.begin as usize..sub_tag.end as usize], sub_arity, subpattern.span)
                    if !sub_alt {
                        let _ = try bind_variant_payload(context, mut body, subpattern, context.types.store.copy_value_type(opt_payload), true, false, register_bindings)
                    }
                } else if let DataType.Store(tid) = ty {
                    if let present(nested) = store_enum_id(context, tid) {
                        let _ = try pattern_variant(context, mut body, child_id, nested, bind_payload, read_payload, register_bindings)
                    } else if let present(opt_tid) = context.types.store.optional_payload(tid) {
                        let sub_arity = subpattern.children.end - subpattern.children.begin
                        if sub_arity == 0u32 { throw unsupported(subpattern.span) }
                        let sub_tag = node(parsed, child(parsed, subpattern, 0u32)).span
                        let sub_alt = try optional_pattern(read bytes[sub_tag.begin as usize..sub_tag.end as usize], sub_arity, subpattern.span)
                        if !sub_alt {
                            let _ = try bind_variant_payload(context, mut body, subpattern, store_to_data_type(context, opt_tid), true, false, register_bindings)
                        }
                    } else if context.types.store.is_sum(tid) {
                        let _ = try check_store_sum_pattern(context, mut body, child_id, tid, bind_payload, read_payload, register_bindings)
                    } else { throw unsupported(subpattern.span) }
                } else { throw unsupported(subpattern.span) }
                none
            } else if subpattern.kind.is(NodeKind.PatternOr) {
                if let DataType.Store(tid) = ty {
                    if let present(nested) = store_enum_id(context, tid) {
                        for oi in subpattern.children.begin..subpattern.children.end {
                            let _ = try pattern_variant(context, mut body, parsed.children[oi as usize], nested, bind_payload, read_payload, register_bindings && oi == subpattern.children.begin)
                        }
                    } else {
                        let present(vt) = value else { throw unsupported(subpattern.span) }
                        let _ = try check_subpattern(context, mut body, child_id, vt, bind_payload && !read_payload, register_bindings)
                    }
                }
                none
            } else if subpattern.kind.is(NodeKind.PatternTuple) {
                if let DataType.Store(tid) = ty {
                    if let present(tuple_prod) = store_product_id(context, tid) {
                        try bind_copy_tuple_pattern(context, mut body, child_id, tuple_prod, register_bindings)
                    } else if let present(elems) = store_tuple_components(context, tid) {
                        try bind_store_tuple_pattern(context, mut body, child_id, tid, elems.as_slice(), register_bindings)
                    } else { throw unsupported(subpattern.span) }
                } else { throw unsupported(subpattern.span) }
                none
            } else if subpattern.kind.is(NodeKind.PatternLiteral) || subpattern.kind.is(NodeKind.Boolean) ||
                subpattern.kind.is(NodeKind.Integer) || subpattern.kind.is(NodeKind.Character) ||
                subpattern.kind.is(NodeKind.Byte) || subpattern.kind.is(NodeKind.Text) || subpattern.kind.is(NodeKind.Unary) {
                none
            } else {
                if !bind_payload || !subpattern.kind.is(NodeKind.Name) { throw unsupported(subpattern.span) }
                let spelling = try name(bytes, parsed, subpattern)
                if !bound.insert(spelling.as_slice().to_vec()) {
                    throw CheckError(CheckPhase.Name, subpattern.span, "duplicate enum payload binding")
                }
                if register_bindings {
                    let binding = Binding.Local(body.local_count)
                    body.local_count += 1usize
                    body.bind_local(take spelling, Local(value, binding, writable))
                    if read_payload, let present(ValueType.Enumeration(nested)) = value,
                        !context.declarations[nested.module_index].enumerations[nested.index].copyable {
                        let _ = body.read_enum_bindings.insert(body.local_count - 1usize)
                    }
                    present(binding)
                } else if let present(existing) = context.resolve(body, spelling) {
                    present(existing.binding)
                } else { none }
            }
            if !subpattern.kind.is(NodeKind.PatternVariant) && !subpattern.kind.is(NodeKind.PatternTuple) &&
                !subpattern.kind.is(NodeKind.PatternOr) && !subpattern.kind.is(NodeKind.PatternArray) &&
                !subpattern.kind.is(NodeKind.PatternAt) {
                body.record(child_id, Fact(value, slot, none))
            }
        }
        Binding.PayloadPattern(ordinal, position)
    }
    body.record(id, Fact(present(ValueType.Enumeration(owner)), present(binding), none))
    present(ordinal)
}

internal fn collect_tuple_pattern<region r>(read context: Context<region r>, id: NodeId, ty: ValueType,
    mut entries: List<(NodeId, ValueType)>, mut names: Set<List<u8>>): Unit throws CheckError {
    let parsed = read context.source.syntax
    let pattern = node(parsed, id)
    if pattern.kind.is(NodeKind.PatternWildcard) { return }
    if pattern.kind.is(NodeKind.PatternVariant) || pattern.kind.is(NodeKind.PatternLiteral) ||
        pattern.kind.is(NodeKind.PatternRange) || pattern.kind.is(NodeKind.PatternArray) {
        entries.push((id, ty))
        return
    }
    if pattern.kind.is(NodeKind.PatternAt) {
        let name_id = child(parsed, pattern, 0u32)
        let sub_id = child(parsed, pattern, 1u32)
        let spelling = try name(context.source.bytes.as_slice(), parsed, node(parsed, name_id))
        if !names.insert(take spelling) {
            throw CheckError(CheckPhase.Name, node(parsed, name_id).span, "duplicate tuple pattern binding")
        }
        entries.push((name_id, ty))
        try collect_tuple_pattern(context, sub_id, ty, mut entries, mut names)
        return
    }
    if pattern.kind.is(NodeKind.Name) {
        let spelling = try name(context.source.bytes.as_slice(), parsed, pattern)
        if !names.insert(take spelling) {
            throw CheckError(CheckPhase.Name, pattern.span, "duplicate tuple pattern binding")
        }
        entries.push((id, ty))
        return
    }
    if !pattern.kind.is(NodeKind.PatternTuple) { throw unsupported(pattern.span) }
    if let ValueType.Store(tid) = ty {
        if let present(elems) = store_tuple_components(context, tid) {
            if (pattern.children.end - pattern.children.begin) as usize != elems.len() {
                throw CheckError(CheckPhase.Type, pattern.span, "pattern length does not match")
            }
            entries.push((id, ty))
            for index in 0usize..elems.len() {
                let element = child(parsed, pattern, index as u32)
                if node(parsed, element).kind.is(NodeKind.PatternWildcard) { continue }
                try collect_tuple_pattern(context, element, ValueType.Store(elems[index]), mut entries, mut names)
            }
            return
        }
    }
    let product = match ty {
        ValueType.Product(p) => p,
        ValueType.Store(tid) => {
            if let present(p) = store_product_id(context, tid) { p }
            else { throw CheckError(CheckPhase.Type, pattern.span, "tuple pattern requires a tuple value") }
        },
        _ => { throw CheckError(CheckPhase.Type, pattern.span, "tuple pattern requires a tuple value") }
    }
    let header = read context.declarations[product.module_index].products[product.index]
    if !header.members.kind.is(NodeKind.TypeTuple) && !header.members.kind.is(NodeKind.Tuple) {
        throw CheckError(CheckPhase.Type, pattern.span, "tuple pattern requires a tuple value")
    }
    let layout = read context.layouts[product.module_index][product.index]
    if !layout.value_eligible && layout.layout.is_none() && !owned_product_value(context.types.store, context.declarations, context.layouts, product) {
        throw unsupported(pattern.span)
    }
    if (pattern.children.end - pattern.children.begin) as usize != layout.fields.len() {
        throw CheckError(CheckPhase.Type, pattern.span, "pattern length does not match")
    }
    entries.push((id, ty))
    for index in 0usize..layout.fields.len() {
        let element = child(parsed, pattern, index as u32)
        if node(parsed, element).kind.is(NodeKind.PatternWildcard) { continue }
        let ftid = layout.fields[index].field_type.id()
        let store = read context.types.store
        let dt = DataType.Store(ftid)
        let value = if let present(scalar) = dt.scalar() {
            ValueType.Concrete(scalar)
        } else if let present(prod) = store.product_of(dt) {
            ValueType.Product(prod)
        } else if let present(en) = store.enumeration_of(dt) {
            ValueType.Enumeration(en)
        } else if let present(oc) = store.outcome_of(dt) {
            ValueType.Outcome(oc)
        } else if let present(cp) = store.optional_payload_of(dt) {
            ValueType.Optional(cp)
        } else if store.is_text_data(dt) {
            match store.text_backing_of(dt) {
                present(SliceBacking.Static) => ValueType.Text(SliceBacking.Static),
                present(SliceBacking.Anonymous) => ValueType.Text(SliceBacking.Anonymous),
                _ => throw unsupported(node(parsed, element).span)
            }
        } else if static_bytes_field(store, layout.fields[index].field_type) {
            ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)
        } else if let present(PointerAccess.Mut) = store.byte_slice_pointer_of(dt) {
            ValueType.ByteSlicePointer(PointerAccess.Mut)
        } else if let present(PointerAccess.Read) = store.byte_slice_pointer_of(dt) {
            ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous)
        } else if !store.is_byte_tail_field(layout.fields[index].field_type) &&
            !store.is_mutable_region_bytes_field(layout.fields[index].field_type) &&
            store.field_region_product_of(layout.fields[index].field_type).is_none() &&
            store.field_erased_mut_write_of(layout.fields[index].field_type).is_none() &&
            store.field_erased_pointer_of(layout.fields[index].field_type).is_none() &&
            store.field_slice_of(layout.fields[index].field_type).is_none() &&
            store.array_of(dt).is_none() && !store.is_callable(ftid) {
            ValueType.Store(ftid)
        } else { throw unsupported(node(parsed, element).span) }
        try collect_tuple_pattern(context, element, value, mut entries, mut names)
    }
}

internal fn bind_copy_tuple_pattern<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    product: ProductId, register_bindings: bool = true): Unit throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    var entries = List<(NodeId, ValueType)>()
    var names = Set<List<u8>>()
    try collect_tuple_pattern(context, id, ValueType.Product(product), mut entries, mut names)
    for (element, ty) in entries.as_slice() {
        let pattern = node(parsed, element)
        if pattern.kind.is(NodeKind.PatternLiteral) || pattern.kind.is(NodeKind.PatternRange) {
            let entry_sc = match ty {
                ValueType.Concrete(scalar) => present(scalar),
                ValueType.Store(tid) => store_scalar(tid),
                _ => none
            }
            if let present(scalar) = entry_sc {
                try check_scalar_pattern(context, mut body, element, scalar, register_bindings)
                continue
            }
        }
        if pattern.kind.is(NodeKind.PatternArray) {
            let _ = try check_array_pattern(context, mut body, element, ty, false, register_bindings)
            continue
        }
        if pattern.kind.is(NodeKind.PatternVariant) {
            if let ValueType.Enumeration(owner) = ty {
                let _ = try pattern_variant(context, mut body, element, owner, true, false, register_bindings)
            } else if let ValueType.Optional(payload) = ty {
                let arity = pattern.children.end - pattern.children.begin
                if arity > 0u32 {
                    let tag = node(parsed, child(parsed, pattern, 0u32)).span
                    let alt = try optional_pattern(read bytes[tag.begin as usize..tag.end as usize], arity, pattern.span)
                    if !alt {
                        let _ = try bind_variant_payload(context, mut body, pattern, context.types.store.copy_value_type(payload), true, false, register_bindings)
                    }
                }
            } else if let ValueType.Store(tid) = ty {
                if let present(owner) = store_enum_id(context, tid) {
                    let _ = try pattern_variant(context, mut body, element, owner, true, false, register_bindings)
                } else if let present(opt_tid) = context.types.store.optional_payload(tid) {
                    let arity = pattern.children.end - pattern.children.begin
                    if arity > 0u32 {
                        let tag = node(parsed, child(parsed, pattern, 0u32)).span
                        let alt = try optional_pattern(read bytes[tag.begin as usize..tag.end as usize], arity, pattern.span)
                        if !alt {
                            let _ = try bind_variant_payload(context, mut body, pattern, store_to_data_type(context, opt_tid), true, false, register_bindings)
                        }
                    }
                } else if context.types.store.is_sum(tid) {
                    let _ = try check_store_sum_pattern(context, mut body, element, tid, true, false, register_bindings)
                }
            }
            continue
        }
        let value = present(ty)
        let binding = if pattern.kind.is(NodeKind.Name) {
            let spelling = try name(bytes, parsed, pattern)
            if register_bindings {
                let slot = Binding.Local(body.local_count)
                body.local_count += 1usize
                body.bind_local(take spelling, Local(value, slot, false))
                slot
            } else {
                let present(existing) = context.resolve(body, spelling) else { throw unsupported(pattern.span) }
                existing.binding
            }
        } else { Binding.TuplePattern }
        body.record(element, Fact(value, present(binding), none))
    }
}

internal fn is_mut_borrow_expr(read bytes: [u8], read parsed: Parsed, id: NodeId): bool {
    var cursor = id
    loop {
        let n = node(parsed, cursor)
        if n.kind.is(NodeKind.Group) || n.kind.is(NodeKind.Unsafe) {
            if n.children.end > n.children.begin { cursor = child(parsed, n, 0u32); continue }
        } else if n.kind.is(NodeKind.Block) && n.children.end - n.children.begin == 1u32 {
            cursor = child(parsed, n, 0u32)
            continue
        } else if n.kind.is(NodeKind.Call) {
            let c = node(parsed, child(parsed, n, 0u32))
            if c.kind.is(NodeKind.Field) {
                let m = node(parsed, child(parsed, c, 1u32)).span
                let ms = read bytes[m.begin as usize..m.end as usize]
                if ms == b"as_mut" || ms == b"get_mut" || ms == b"get_unchecked_mut" || ms == b"borrow_mut" || ms == b"or_insert" { return true }
                if ms == b"or_panic" { cursor = child(parsed, c, 0u32); continue }
            }
        }
        break
    }
    false
}

internal fn bind_variant_payload<region r>(read context: Context<region r>, mut body: Body, pattern: SyntaxNode,
    payload: DataType, tuple: bool = false, writable: bool = false, register_bindings: bool = true,
    read_payload: bool = false): usize? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let id = child(parsed, pattern, 1u32)
    let subpattern = node(parsed, id)
    if subpattern.kind.is(NodeKind.PatternWildcard) { return none }
    let payload_scalar = payload.scalar()
    if let present(scalar) = payload_scalar,
        subpattern.kind.is(NodeKind.PatternLiteral) || subpattern.kind.is(NodeKind.PatternRange) ||
        subpattern.kind.is(NodeKind.PatternAt) || subpattern.kind.is(NodeKind.PatternOr) {
        try check_scalar_pattern(context, mut body, id, scalar, register_bindings)
        return none
    }
    if subpattern.kind.is(NodeKind.PatternArray) {
        let _ = try check_array_pattern(context, mut body, id, ValueType.from_data(context.types.store, payload), false, register_bindings)
        return none
    }
    if subpattern.kind.is(NodeKind.PatternAt) {
        let _ = try check_subpattern(context, mut body, id, ValueType.from_data(context.types.store, payload), !read_payload, register_bindings)
        return none
    }
    if tuple && subpattern.kind.is(NodeKind.PatternTuple) {
        if let present(_) = context.types.store.read_product_place(payload) { throw unsupported(subpattern.span) }
        if let DataType.Store(tid) = payload {
            if let present(product) = store_product_id(context, tid) {
                try bind_copy_tuple_pattern(context, mut body, id, product, register_bindings)
                return none
            }
            if let present(elems) = store_tuple_components(context, tid) {
                try bind_store_tuple_pattern(context, mut body, id, tid, elems.as_slice(), register_bindings)
                return none
            }
        }
        throw CheckError(CheckPhase.Type, subpattern.span, "tuple pattern requires a tuple value")
    }
    if subpattern.kind.is(NodeKind.PatternVariant) || subpattern.kind.is(NodeKind.PatternProduct) {
        if let present(nested) = context.types.store.enumeration_of(payload) {
            let _ = try pattern_variant(context, mut body, id, nested, true, read_payload, register_bindings)
            return none
        }
        if let present(opt_payload) = context.types.store.optional_payload_of(payload) {
            let sub_arity = subpattern.children.end - subpattern.children.begin
            if sub_arity == 0u32 { throw unsupported(subpattern.span) }
            let sub_tag = node(parsed, child(parsed, subpattern, 0u32)).span
            let sub_alt = try optional_pattern(read bytes[sub_tag.begin as usize..sub_tag.end as usize], sub_arity, subpattern.span)
            if !sub_alt {
                let _ = try bind_variant_payload(context, mut body, subpattern, context.types.store.copy_value_type(opt_payload), true, false,
                    register_bindings, read_payload)
            }
            return none
        }
        if let present(outcome) = context.types.store.outcome_of(payload) {
            let sub_arity = subpattern.children.end - subpattern.children.begin
            if sub_arity != 2u32 { throw unsupported(subpattern.span) }
            let sub_tag = node(parsed, child(parsed, subpattern, 0u32)).span
            let sp = read bytes[sub_tag.begin as usize..sub_tag.end as usize]
            if sp != b"success" && sp != b"failure" { throw unsupported(subpattern.span) }
            let branch_payload = if sp == b"failure" { outcome.err } else { outcome.ok }
            let _ = try bind_variant_payload(context, mut body, subpattern, context.types.store.effect_value_type(branch_payload), true, false,
                register_bindings, read_payload)
            return none
        }
        if let DataType.Store(tid) = payload {
            if let present(nested) = store_enum_id(context, tid) {
                let _ = try pattern_variant(context, mut body, id, nested, true, read_payload, register_bindings)
                return none
            }
            if let present(opt_tid) = context.types.store.optional_payload(tid) {
                let sub_arity = subpattern.children.end - subpattern.children.begin
                if sub_arity == 0u32 { throw unsupported(subpattern.span) }
                let sub_tag = node(parsed, child(parsed, subpattern, 0u32)).span
                let sub_alt = try optional_pattern(read bytes[sub_tag.begin as usize..sub_tag.end as usize], sub_arity, subpattern.span)
                if !sub_alt {
                    let _ = try bind_variant_payload(context, mut body, subpattern, store_to_data_type(context, opt_tid), true, false,
                        register_bindings, read_payload)
                }
                return none
            }
            if let present((ok_tid, err_tid)) = context.types.store.outcome_parts(tid) {
                let sub_arity = subpattern.children.end - subpattern.children.begin
                if sub_arity != 2u32 { throw unsupported(subpattern.span) }
                let sub_tag = node(parsed, child(parsed, subpattern, 0u32)).span
                let sp = read bytes[sub_tag.begin as usize..sub_tag.end as usize]
                if sp != b"success" && sp != b"failure" { throw unsupported(subpattern.span) }
                let pay_tid = if sp == b"failure" { err_tid } else { ok_tid }
                let _ = try bind_variant_payload(context, mut body, subpattern, store_to_data_type(context, pay_tid), true, false,
                    register_bindings, read_payload)
                return none
            }
            if context.types.store.is_sum(tid) {
                let _ = try check_store_sum_pattern(context, mut body, id, tid, true, read_payload, register_bindings)
                return none
            }
        }
    }
    if subpattern.kind.is(NodeKind.PatternOr) {
        if let DataType.Store(tid) = payload, let present(nested) = store_enum_id(context, tid) {
            for oi in subpattern.children.begin..subpattern.children.end {
                let _ = try pattern_variant(context, mut body, parsed.children[oi as usize], nested, true, read_payload,
                        register_bindings && oi == subpattern.children.begin)
            }
            return none
        }
    }
    if subpattern.kind.is(NodeKind.PatternLiteral) || subpattern.kind.is(NodeKind.Boolean) ||
        subpattern.kind.is(NodeKind.Integer) || subpattern.kind.is(NodeKind.Character) || subpattern.kind.is(NodeKind.Byte) {
        return none
    }
    if !subpattern.kind.is(NodeKind.Name) { throw unsupported(subpattern.span) }
    if !register_bindings {
        let spelling = try name(bytes, parsed, subpattern)
        if let present(existing) = context.resolve(body, spelling), let Binding.Local(index) = existing.binding { return present(index) }
        throw unsupported(subpattern.span)
    }
    let index = body.local_count
    body.local_count += 1usize
    let is_bridge_store = context.types.store.array_of(payload).is_present() || context.types.store.optional_payload_of(payload).is_present() || context.types.store.outcome_of(payload).is_present() ||
        context.types.store.text_backing_of(payload).is_present() || context.types.store.tracked_slice_of(payload).is_present() ||
        context.types.store.mutable_bytes_of(payload).is_present() || context.types.store.region_product_of(payload).is_present() ||
        context.types.store.exclusive_byte_descriptor_of(payload).is_present()
    let local_val = if is_bridge_store {
        ValueType.from_result(context.types.store, payload)
    } else if read_payload, let DataType.Store(tid) = payload, !context.types.store.is_copy(tid),
        let present(product) = store_product_id(context, tid) {
        ValueType.ReadProduct(product)
    } else if writable {
        if let present((p, _)) = context.types.store.product_place(payload) { ValueType.Product(p) }
        else {
            let tid = payload.id()
            store_value_type(context, tid)
        }
    } else {
        let tid = payload.id()
        store_value_type(context, tid)
    }
    let sp = try name(bytes, parsed, subpattern)
    if !register_bindings {
        let present(existing) = context.resolve(body, sp) else {
            throw CheckError(CheckPhase.Type, subpattern.span, "or-pattern alternatives must bind identical names")
        }
        return if let Binding.Local(idx) = existing.binding { present(idx) } else { none }
    }
    body.bind_local(take sp,
        Local(present(local_val), Binding.Local(index), writable))
    if read_payload, let present(enumeration) = context.types.store.enumeration_of(payload),
        !context.declarations[enumeration.module_index].enumerations[enumeration.index].copyable {
        let key = index
        let _ = body.read_enum_bindings.insert(key)
    }
    present(index)
}

fn match_branch<region r>(read context: Context<region r>, mut body: Body, branch: NodeId,
    reachable: bool, byte_view: bool, expected: ValueType?): ValueType? throws CheckError {
    try expression(context, mut body, branch, reachable, byte_view, false, expected)
}

fn check_tagged_match<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    positive: DataType, negative: DataType?, reachable: bool, byte_view: bool, expected: ValueType?,
    source: usize? = none, returning: bool = false, scrutinee: ValueType? = none,
    read_payload: bool = false, writable: bool = false, never_failure: bool = false): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let (has_source, source_index) = match source {
        present(index) => (true, index),
        none => (false, 0usize)
    }
    var succeeded = false
    var failed = never_failure
    var nested_ok = 0usize
    var nested_err = 0usize
    var covered_errors = Set<usize>()
    let owned_error = if let present(DataType.Store(tid)) = negative, !context.types.store.is_copy(tid),
            let present(owner) = store_enum_id(context, tid) { present(owner) }
        else { none }
    var result: ValueType? = none
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm = node(parsed, parsed.children[position as usize])
        let id = child(parsed, arm, 0u32)
        let pattern = node(parsed, id)
        let arm_count = arm.children.end - arm.children.begin
        if arm_count != 2u32 && arm_count != 3u32 { throw unsupported(pattern.span) }
        if pattern.kind.is(NodeKind.PatternWildcard) {
            succeeded = true
            failed = true
            let branch = child(parsed, arm, arm_count - 1u32)
            let arm_expected = if expected.is_present() { expected }
                else if tuple_has_placeholder(context, result) { none }
                else { result }
            let skip_none = arm_expected.is_none() && node(parsed, branch).kind.is(NodeKind.None)
            if !skip_none {
                let value = try match_branch(context, mut body, branch, reachable, byte_view, arm_expected)
                result = try join_branch_values(context, mut body, result, value, node(parsed, branch).span)
            }
            continue
        }
        if pattern.kind.is(NodeKind.Name) {
            succeeded = true
            failed = true
            let mark = body.shadows.len()
            let sp = try name(bytes, parsed, pattern)
            let slot = Binding.Local(body.local_count)
            body.local_count += 1usize
            body.bind_local(take sp, Local(scrutinee, slot, writable))
            body.record(id, Fact(scrutinee, present(slot), none))
            let branch = child(parsed, arm, arm_count - 1u32)
            let arm_expected = if expected.is_present() { expected }
                else if tuple_has_placeholder(context, result) { none }
                else { result }
            let skip_none = arm_expected.is_none() && node(parsed, branch).kind.is(NodeKind.None)
            if !skip_none {
                let value = try match_branch(context, mut body, branch, reachable, byte_view, arm_expected)
                result = try join_branch_values(context, mut body, result, value, node(parsed, branch).span)
            }
            body.restore_scope(mark)
            continue
        }
        if pattern.kind.is(NodeKind.PatternAt) {
            let mark = body.shadows.len()
            let name_id = child(parsed, pattern, 0u32)
            let sub_id = child(parsed, pattern, 1u32)
            let sp = try name(bytes, parsed, node(parsed, name_id))
            let slot = Binding.Local(body.local_count)
            body.local_count += 1usize
            body.bind_local(take sp, Local(scrutinee, slot, writable))
            body.record(name_id, Fact(scrutinee, present(slot), none))
            let sub_pat = node(parsed, sub_id)
            if sub_pat.kind.is(NodeKind.PatternWildcard) {
                succeeded = true
                failed = true
            } else {
                let sub_arity = sub_pat.children.end - sub_pat.children.begin
                if !sub_pat.kind.is(NodeKind.PatternVariant) || sub_arity == 0u32 { throw unsupported(sub_pat.span) }
                let sub_tag = node(parsed, child(parsed, sub_pat, 0u32)).span
                let sub_sp = read bytes[sub_tag.begin as usize..sub_tag.end as usize]
                let alternate = if negative.is_present() {
                    if sub_arity != 2u32 || (sub_sp != b"success" && sub_sp != b"failure") { throw unsupported(sub_pat.span) }
                    sub_sp == b"failure"
                } else { try optional_pattern(sub_sp, sub_arity, sub_pat.span) }
                if alternate { nested_err += 1usize } else { nested_ok += 1usize }
                let payload = if alternate { negative } else { present(positive) }
                let index = if let present(ty) = payload {
                    try bind_variant_payload(context, mut body, sub_pat, ty, true, writable, true, read_payload)
                } else { none }
                body.record(sub_id, Fact(none, present(Binding.TaggedPattern(alternate, index)), none))
            }
            if arm_count == 3u32 {
                let raw_guard = child(parsed, arm, 1u32)
                let guard_expr = if node(parsed, raw_guard).kind.is(NodeKind.Guard) {
                    child(parsed, node(parsed, raw_guard), 0u32)
                } else { raw_guard }
                let guard_val = try expression(context, mut body, guard_expr, reachable)
                try require_value_type(context, mut body, guard_val, ValueType.Concrete(Scalar.Bool), node(parsed, guard_expr).span)
            }
            let branch = child(parsed, arm, arm_count - 1u32)
            let arm_expected = if expected.is_present() { expected }
                else if tuple_has_placeholder(context, result) { none }
                else { result }
            let skip_none = arm_expected.is_none() && node(parsed, branch).kind.is(NodeKind.None)
            if !skip_none {
                let value = try match_branch(context, mut body, branch, reachable, byte_view, arm_expected)
                result = try join_branch_values(context, mut body, result, value, node(parsed, branch).span)
            }
            body.restore_scope(mark)
            continue
        }
        if pattern.kind.is(NodeKind.PatternOr) {
            let mark = body.shadows.len()
            let alt_count = pattern.children.end - pattern.children.begin
            for ai in 0u32..alt_count {
                let sub_id = child(parsed, pattern, ai)
                let sub = node(parsed, sub_id)
                let sub_arity = sub.children.end - sub.children.begin
                if !sub.kind.is(NodeKind.PatternVariant) || sub_arity == 0u32 { throw unsupported(sub.span) }
                let sub_tag = node(parsed, child(parsed, sub, 0u32)).span
                let sub_sp = read bytes[sub_tag.begin as usize..sub_tag.end as usize]
                let sub_alt = if negative.is_present() { sub_sp == b"failure" } else { try optional_pattern(sub_sp, sub_arity, sub.span) }
                if sub_alt { nested_err += 1usize } else { nested_ok += 1usize }
                let payload = if sub_alt { negative } else { present(positive) }
                if sub_arity > 1u32, let present(ty) = payload {
                    let _ = try bind_variant_payload(context, mut body, sub, ty, true, writable, ai == 0u32, read_payload)
                }
            }
            let branch = child(parsed, arm, arm_count - 1u32)
            let arm_expected = if expected.is_present() { expected }
                else if tuple_has_placeholder(context, result) { none }
                else { result }
            let skip_none = arm_expected.is_none() && node(parsed, branch).kind.is(NodeKind.None)
            if !skip_none {
                let value = try match_branch(context, mut body, branch, reachable, byte_view, arm_expected)
                result = try join_branch_values(context, mut body, result, value, node(parsed, branch).span)
            }
            body.restore_scope(mark)
            continue
        }
        let arity = pattern.children.end - pattern.children.begin
        if !pattern.kind.is(NodeKind.PatternVariant) || arity == 0u32 { throw unsupported(pattern.span) }
        let tag = node(parsed, child(parsed, pattern, 0u32)).span
        let spelling = read bytes[tag.begin as usize..tag.end as usize]
        let alternate = if negative.is_present() {
            if arity != 2u32 || (spelling != b"success" && spelling != b"failure") { throw unsupported(pattern.span) }
            spelling == b"failure"
        } else { try optional_pattern(spelling, arity, pattern.span) }
        let nested_sub = arm_count == 3u32 || (arity == 2u32 && {
            let sub = node(parsed, child(parsed, pattern, 1u32))
            sub.kind.is(NodeKind.PatternVariant) || sub.kind.is(NodeKind.PatternProduct) || sub.kind.is(NodeKind.PatternOr) || sub.kind.is(NodeKind.PatternLiteral) ||
                sub.kind.is(NodeKind.PatternRange) || sub.kind.is(NodeKind.PatternAt) || sub.kind.is(NodeKind.PatternArray) ||
                sub.kind.is(NodeKind.Boolean) || sub.kind.is(NodeKind.Integer) || sub.kind.is(NodeKind.Character) || sub.kind.is(NodeKind.Byte)
        })
        if !nested_sub && ((alternate && failed) || (!alternate && succeeded)) {
            throw CheckError(CheckPhase.Type, arm.span, "unreachable match arm")
        }
        if !nested_sub { if alternate { failed = true } else { succeeded = true } }
        else { if alternate { nested_err += 1usize } else { nested_ok += 1usize } }
        let mark = body.shadows.len()
        let payload = if alternate { negative } else { present(positive) }
        let index = if let present(ty) = payload {
            try bind_variant_payload(context, mut body, pattern, ty, true, writable, true, read_payload)
        } else { none }
        if alternate && arm_count == 2u32, let present(owner) = owned_error, nested_sub {
            let sub = child(parsed, pattern, 1u32)
            if let present(fact) = checked_fact(body, sub), let present(Binding.PayloadPattern(ordinal, first)) = fact.binding {
                var irrefutable = true
                for position in first..node(parsed, sub).children.end {
                    let kind = node(parsed, parsed.children[position as usize]).kind
                    if !kind.is(NodeKind.Name) && !kind.is(NodeKind.PatternWildcard) { irrefutable = false; break }
                }
                if irrefutable { let _ = covered_errors.insert(ordinal) }
            }
            if covered_errors.len() == context.declarations[owner.module_index].enumerations[owner.index].variants.len() {
                failed = true
            }
        }
        if has_source, let present(index) = index {
            let origin = source_index
            let _ = body.cell_arm_sources.insert(index, origin)
        }
        body.record(id, Fact(none, present(Binding.TaggedPattern(alternate, index)), none))
        if arm_count == 3u32 {
            let raw_guard = child(parsed, arm, 1u32)
            let guard_expr = if node(parsed, raw_guard).kind.is(NodeKind.Guard) {
                child(parsed, node(parsed, raw_guard), 0u32)
            } else { raw_guard }
            let guard_val = try expression(context, mut body, guard_expr, reachable)
            try require_value_type(context, mut body, guard_val, ValueType.Concrete(Scalar.Bool), node(parsed, guard_expr).span)
        }
        let branch = child(parsed, arm, arm_count - 1u32)
        let arm_expected = if expected.is_present() { expected }
            else if tuple_has_placeholder(context, result) { none }
            else { result }
        let skip_none = arm_expected.is_none() && node(parsed, branch).kind.is(NodeKind.None)
        if !skip_none {
            let value = try match_branch(context, mut body, branch, reachable, byte_view, arm_expected)
            let escaping_read = if let present(ValueType.ReadProduct(_)) = value { true }
                else if let present(ValueType.Enumeration(_)) = value,
                    let present(fact) = checked_fact(body, branch),
                    let present(Binding.Local(slot)) = fact.binding {
                    body.read_enum_bindings.contains(slot)
                } else { false }
            if escaping_read && (read_payload || if let present(_) = context.types.store.read_product_place(positive) { true } else { false }) {
                if let present(wanted) = expected, value_is_owned(context, present(wanted)) {
                    if let present(binding) = escaping_arm_binding(context, arm, branch) {
                        let bytes = context.source.bytes.as_slice()
                        throw borrowed_payload_move(mut body, binding, read bytes[binding.span.begin as usize..binding.span.end as usize])
                    }
                    throw CheckError(CheckPhase.Ownership, node(parsed, branch).span, "a readonly match payload cannot escape its arm")
                }
                if has_source && !body.required_constant &&
                    context.owner.index < context.declarations[context.owner.module_index].functions.len() {
                    let fn_sig = read context.declarations[context.owner.module_index].functions[context.owner.index]
                    if fn_sig.result_source != present(source_index) {
                        if returning || fn_sig.result_source.is_none() {
                            throw CheckError(CheckPhase.Region, node(parsed, branch).span, "returned cell payload must come from the declared input source")
                        }
                    } else {
                        let origin = source_index
                        try require_cell_result_source(parsed, body, branch, origin)
                    }
                }
            }
            result = try join_branch_values(context, mut body, result, value, node(parsed, branch).span)
        }
        if has_source, let present(index) = index {
            let _ = body.cell_arm_sources.remove(index)
        }
        body.restore_scope(mark)
    }
    if (!succeeded && nested_ok < 2usize) || (!failed && (owned_error.is_present() || nested_err < 2usize)) {
        throw CheckError(CheckPhase.Type, item.span, "non-exhaustive match")
    }
    if let present(final_val) = result {
        for position in (item.children.begin + 1u32)..item.children.end {
            let arm = node(parsed, parsed.children[position as usize])
            let arm_count = arm.children.end - arm.children.begin
            if arm_count >= 2u32 {
                rewrite_branch_result(context, mut body, child(parsed, arm, arm_count - 1u32), final_val)
            }
        }
    }
    result
}

internal fn optional_pattern(read spelling: [u8], arity: u32, span: Span): bool throws CheckError {
    if read spelling == b"present" && arity == 2u32 { false }
    else if read spelling == b"none" && arity == 1u32 { true }
    else { throw unsupported(span) }
}

internal fn tuple_has_placeholder<region r>(read context: Context<region r>, value: ValueType?): bool {
    let present(val) = value else { return false }
    let id = match val {
        ValueType.Product(p) => p,
        ValueType.Optional(nylon_types.CopyPayload.Product(p)) => p,
        _ => { return false }
    }
    let kind = context.declarations[id.module_index].products[id.index].members.kind
    if !kind.is(NodeKind.Tuple) { return false }
    for field in context.layouts[id.module_index][id.index].fields.as_slice() {
        if context.types.store.is_unresolved_none(field.field_type.id()) {
            return true
        }
    }
    false
}

fn join_branch_values<region r>(read context: Context<region r>, mut body: Body, left: ValueType?, right: ValueType?,
    span: Span): ValueType? throws CheckError {
    if let present(ValueType.Product(p1)) = left, let present(ValueType.Product(p2)) = right, !p1.is(p2),
        let present(joined) = try join_tuple_or_demand(context, mut body, p1, p2, span) {
        return present(joined)
    }
    if let present(ValueType.Optional(nylon_types.CopyPayload.Product(p1))) = left,
        let present(ValueType.Optional(nylon_types.CopyPayload.Product(p2))) = right, !p1.is(p2),
        let present(ValueType.Product(p)) = try join_tuple_or_demand(context, mut body, p1, p2, span) {
        return present(ValueType.Optional(nylon_types.CopyPayload.Product(p)))
    }
    try join_match(context, mut body, left, right, span)
}

fn rewrite_tuple_product<region r>(read context: Context<region r>, mut body: Body, id: NodeId, target: ProductId): Unit {
    let parsed = read context.source.syntax
    let item = node(parsed, id)
    let target_kind = context.declarations[target.module_index].products[target.index].members.kind
    if !target_kind.is(NodeKind.Tuple) && !target_kind.is(NodeKind.TypeTuple) { return }
    let present(fact) = checked_fact(body, id) else { return }
    let present(ValueType.Product(old)) = fact.scalar else { return }
    if old.is(target) { return }
    let old_kind = context.declarations[old.module_index].products[old.index].members.kind
    if !old_kind.is(NodeKind.Tuple) && !old_kind.is(NodeKind.TypeTuple) { return }
    match item.kind {
        NodeKind.Tuple => {
            let fields = read context.layouts[target.module_index][target.index].fields
            if (item.children.end - item.children.begin) as usize != fields.len() { return }
            body.record(id, Fact(present(ValueType.Product(target)), present(Binding.Construct(target)), none))
            for i in 0usize..fields.len() {
                let elem_id = child(parsed, item, i as u32)
                let ftid = fields[i].field_type.id()
                if let present(cp) = context.types.store.optional_payload_of(DataType.Store(ftid)) {
                    rewrite_optional_branch(context, mut body, elem_id, cp)
                } else if context.types.store.is_optional(ftid) {
                    rewrite_store_optional_branch(context, mut body, elem_id, ftid)
                } else if let present(sub_p) = context.types.store.product_of(DataType.Store(ftid)) {
                    rewrite_tuple_product(context, mut body, elem_id, sub_p)
                }
            }
        },
        NodeKind.Group | NodeKind.Unsafe => {
            body.record(id, Fact(present(ValueType.Product(target)), fact.binding, fact.integer))
            if item.children.end > item.children.begin {
                rewrite_tuple_product(context, mut body, child(parsed, item, 0u32), target)
            }
        },
        NodeKind.Block => {
            body.record(id, Fact(present(ValueType.Product(target)), fact.binding, fact.integer))
            if item.children.end > item.children.begin {
                rewrite_tuple_product(context, mut body, parsed.children[(item.children.end - 1u32) as usize], target)
            }
        },
        NodeKind.If => {
            body.record(id, Fact(present(ValueType.Product(target)), fact.binding, fact.integer))
            let count = item.children.end - item.children.begin
            if count >= 2u32 { rewrite_tuple_product(context, mut body, child(parsed, item, 1u32), target) }
            if count >= 3u32 { rewrite_tuple_product(context, mut body, child(parsed, item, 2u32), target) }
        },
        NodeKind.Match => {
            body.record(id, Fact(present(ValueType.Product(target)), fact.binding, fact.integer))
            for pos in (item.children.begin + 1u32)..item.children.end {
                let arm = node(parsed, parsed.children[pos as usize])
                let ac = arm.children.end - arm.children.begin
                if ac >= 2u32 { rewrite_tuple_product(context, mut body, child(parsed, arm, ac - 1u32), target) }
            }
        },
        _ => {}
    }
}

fn rewrite_optional_branch<region r>(read context: Context<region r>, mut body: Body, id: NodeId, cp: nylon_types.CopyPayload): Unit {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let item = node(parsed, id)
    let target_val = present(ValueType.Optional(cp))
    let fact_opt = checked_fact(body, id)
    if item.kind.is(NodeKind.None) {
        body.record(id, Fact(target_val, none, none))
        return
    }
    let (binding, integer) = if let present(fact) = fact_opt {
        let ok_scalar = match fact.scalar {
            present(ValueType.Optional(_)) => true,
            present(ValueType.Store(tid)) => context.types.store.is_unresolved_none(tid) || context.types.store.is_optional(tid),
            _ => false
        }
        if !ok_scalar { return }
        (fact.binding, fact.integer)
    } else {
        if !item.kind.is(NodeKind.Block) && !item.kind.is(NodeKind.Group) && !item.kind.is(NodeKind.Unsafe) { return }
        (none, none)
    }
    match item.kind {
        NodeKind.Group | NodeKind.Unsafe => {
            body.record(id, Fact(target_val, binding, integer))
            if item.children.end > item.children.begin {
                rewrite_optional_branch(context, mut body, child(parsed, item, 0u32), cp)
            }
        },
        NodeKind.Block => {
            body.record(id, Fact(target_val, binding, integer))
            if item.children.end > item.children.begin {
                rewrite_optional_branch(context, mut body, parsed.children[(item.children.end - 1u32) as usize], cp)
            }
        },
        NodeKind.If => {
            body.record(id, Fact(target_val, binding, integer))
            let count = item.children.end - item.children.begin
            if count >= 2u32 { rewrite_optional_branch(context, mut body, child(parsed, item, 1u32), cp) }
            if count >= 3u32 { rewrite_optional_branch(context, mut body, child(parsed, item, 2u32), cp) }
        },
        NodeKind.Match => {
            body.record(id, Fact(target_val, binding, integer))
            for pos in (item.children.begin + 1u32)..item.children.end {
                let arm = node(parsed, parsed.children[pos as usize])
                let ac = arm.children.end - arm.children.begin
                if ac >= 2u32 { rewrite_optional_branch(context, mut body, child(parsed, arm, ac - 1u32), cp) }
            }
        },
        NodeKind.Present => {
            body.record(id, Fact(target_val, binding, integer))
            if let nylon_types.CopyPayload.Product(sub_p) = cp {
                if item.children.end > item.children.begin {
                    rewrite_tuple_product(context, mut body, child(parsed, item, 0u32), sub_p)
                }
            }
        },
        NodeKind.Call => {
            let callee = node(parsed, child(parsed, item, 0u32))
            if callee.kind.is(NodeKind.Name) && read bytes[callee.span.begin as usize..callee.span.end as usize] == b"present" {
                body.record(id, Fact(target_val, binding, integer))
                if let nylon_types.CopyPayload.Product(sub_p) = cp {
                    let args = node(parsed, child(parsed, item, 1u32))
                    if args.children.end - args.children.begin == 1u32 {
                        rewrite_tuple_product(context, mut body, child(parsed, args, 0u32), sub_p)
                    }
                }
            }
        },
        _ => {}
    }
}

fn rewrite_store_optional_branch<region r>(read context: Context<region r>, mut body: Body, id: NodeId, target_tid: TypeId): Unit {
    let parsed = read context.source.syntax
    let item = node(parsed, id)
    let target_val = present(ValueType.Store(target_tid))
    if item.kind.is(NodeKind.None) {
        body.record(id, Fact(target_val, none, none))
        return
    }
    let (binding, integer) = if let present(fact) = checked_fact(body, id) {
        let ok_scalar = match fact.scalar {
            present(ValueType.Store(tid)) => context.types.store.is_unresolved_none(tid) || context.types.store.is_optional(tid),
            _ => false
        }
        if !ok_scalar { return }
        (fact.binding, fact.integer)
    } else {
        if !item.kind.is(NodeKind.Block) && !item.kind.is(NodeKind.Group) && !item.kind.is(NodeKind.Unsafe) { return }
        (none, none)
    }
    match item.kind {
        NodeKind.Group | NodeKind.Unsafe => {
            body.record(id, Fact(target_val, binding, integer))
            if item.children.end > item.children.begin {
                rewrite_store_optional_branch(context, mut body, child(parsed, item, 0u32), target_tid)
            }
        },
        NodeKind.Block => {
            body.record(id, Fact(target_val, binding, integer))
            if item.children.end > item.children.begin {
                rewrite_store_optional_branch(context, mut body, parsed.children[(item.children.end - 1u32) as usize], target_tid)
            }
        },
        NodeKind.If => {
            body.record(id, Fact(target_val, binding, integer))
            let count = item.children.end - item.children.begin
            if count >= 2u32 { rewrite_store_optional_branch(context, mut body, child(parsed, item, 1u32), target_tid) }
            if count >= 3u32 { rewrite_store_optional_branch(context, mut body, child(parsed, item, 2u32), target_tid) }
        },
        NodeKind.Match => {
            body.record(id, Fact(target_val, binding, integer))
            for pos in (item.children.begin + 1u32)..item.children.end {
                let arm = node(parsed, parsed.children[pos as usize])
                let ac = arm.children.end - arm.children.begin
                if ac >= 2u32 { rewrite_store_optional_branch(context, mut body, child(parsed, arm, ac - 1u32), target_tid) }
            }
        },
        _ => {}
    }
}

fn expression_is_unresolved_none(read parsed: Parsed, id: NodeId): bool {
    let item = node(parsed, id)
    match item.kind {
        NodeKind.None => true,
        NodeKind.Group | NodeKind.Unsafe =>
            item.children.end > item.children.begin && expression_is_unresolved_none(parsed, child(parsed, item, 0u32)),
        NodeKind.Block =>
            item.children.end > item.children.begin &&
            expression_is_unresolved_none(parsed, parsed.children[(item.children.end - 1u32) as usize]),
        NodeKind.If => {
            let count = item.children.end - item.children.begin
            count >= 3u32 &&
                expression_is_unresolved_none(parsed, child(parsed, item, 1u32)) &&
                expression_is_unresolved_none(parsed, child(parsed, item, 2u32))
        },
        NodeKind.Match => {
            var any_arm = false
            for pos in (item.children.begin + 1u32)..item.children.end {
                let arm = node(parsed, parsed.children[pos as usize])
                let ac = arm.children.end - arm.children.begin
                if ac < 2u32 || !expression_is_unresolved_none(parsed, child(parsed, arm, ac - 1u32)) { return false }
                any_arm = true
            }
            any_arm
        },
        _ => false
    }
}

internal fn rewrite_branch_result<region r>(read context: Context<region r>, mut body: Body, id: NodeId, target: ValueType): Unit {
    match target {
        ValueType.Product(p) => { rewrite_tuple_product(context, mut body, id, p) },
        ValueType.Optional(cp) => { rewrite_optional_branch(context, mut body, id, cp) },
        ValueType.Store(tid) => {
            if context.types.store.is_optional(tid) {
                rewrite_store_optional_branch(context, mut body, id, tid)
            }
        },
        _ => {}
    }
}

internal fn coerce_placeholder_value<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    actual: ValueType?, expected: ValueType): bool {
    let present(val) = actual else { return false }
    let store = read context.types.store
    match (val, expected) {
        (ValueType.Store(tid), ValueType.Optional(cp2)) => {
            if store.is_unresolved_none(tid) && expression_is_unresolved_none(context.source.syntax, id) {
                rewrite_optional_branch(context, mut body, id, cp2)
                return true
            }
            false
        },
        (ValueType.Store(tid), ValueType.Store(exp_tid)) => {
            if store.is_unresolved_none(tid) && store.is_optional(exp_tid) &&
                expression_is_unresolved_none(context.source.syntax, id) {
                rewrite_store_optional_branch(context, mut body, id, exp_tid)
                return true
            }
            false
        },
        (ValueType.Product(p1), ValueType.Product(p2)) => {
            if !p1.is(p2) && tuple_has_placeholder(context, actual) && join_tuple_products(context, p1, p2).is_present() {
                rewrite_tuple_product(context, mut body, id, p2)
                return true
            }
            false
        },
        (ValueType.Optional(cp1), ValueType.Optional(cp2)) => {
            if store.copy_value_type(cp1).is(store.copy_value_type(cp2)) { return false }
            let ok = match (cp1, cp2) {
                (nylon_types.CopyPayload.Product(p1), nylon_types.CopyPayload.Product(p2)) =>
                    tuple_has_placeholder(context, present(ValueType.Product(p1))) &&
                    join_tuple_products(context, p1, p2).is_present(),
                _ => false
            }
            if ok {
                rewrite_optional_branch(context, mut body, id, cp2)
                return true
            }
            false
        },
        _ => false
    }
}

fn field_to_tuple_value(read store: nylon_types.TypeStore, field: FieldType): ValueType? {
    let tid = field.id()
    let dt = DataType.Store(tid)
    if store.is_unresolved_none(tid) { return present(ValueType.Store(tid)) }
    if let present(s) = dt.scalar() { return present(ValueType.Concrete(s)) }
    if let present(p) = store.product_of(dt) { return present(ValueType.Product(p)) }
    if let present(p) = store.read_product_place(dt) { return present(ValueType.ReadProduct(p)) }
    if let present(p) = store.read_byte_product_of(dt) { return present(ValueType.ReadByteProduct(p)) }
    if let present((p, backing)) = store.region_product_of(dt) { return present(ValueType.RegionProduct(p, backing)) }
    if let present((p, backing)) = store.exclusive_byte_descriptor_of(dt) { return present(ValueType.ExclusiveByteDescriptor(p, backing)) }
    if let present(e) = store.enumeration_of(dt) { return present(ValueType.Enumeration(e)) }
    if let present(o) = store.outcome_of(dt) { return present(ValueType.Outcome(o)) }
    if let present(cp) = store.optional_payload_of(dt) { return present(ValueType.Optional(cp)) }
    if let present(backing) = store.text_backing_of(dt) { return present(ValueType.Text(backing)) }
    if let present((element, backing)) = store.tracked_slice_of(dt) { return present(ValueType.TrackedSlice(element, backing)) }
    if let present(backing) = store.mutable_bytes_of(dt) { return present(ValueType.MutableBytes(backing)) }
    if let present(access) = store.byte_slice_pointer_of(dt) { return present(ValueType.ByteSlicePointer(access)) }
    if static_bytes_field(store, field) { return present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static)) }
    if !store.is_byte_tail_field(field) && !store.is_mutable_region_bytes_field(field) &&
        store.field_region_product_of(field).is_none() && store.field_erased_mut_write_of(field).is_none() &&
        store.field_erased_pointer_of(field).is_none() && store.field_slice_of(field).is_none() &&
        store.array_of(dt).is_none() && !store.is_callable(tid) {
        return present(ValueType.Store(tid))
    }
    none
}

internal fn join_tuple_products<region r>(read context: Context<region r>, left: ProductId, right: ProductId): ValueType? {
    let lk = context.declarations[left.module_index].products[left.index].members.kind
    let rk = context.declarations[right.module_index].products[right.index].members.kind
    if (!lk.is(NodeKind.Tuple) && !lk.is(NodeKind.TypeTuple)) || (!rk.is(NodeKind.Tuple) && !rk.is(NodeKind.TypeTuple)) {
        return none
    }
    let lf = read context.layouts[left.module_index][left.index].fields
    let rf = read context.layouts[right.module_index][right.index].fields
    if lf.len() != rf.len() { return none }
    let store = read context.types.store
    var l_ph = 0usize
    var r_ph = 0usize
    var l_only = false
    var r_only = false
    var merged = List<ValueType>()
    var can_merge = true
    for i in 0usize..lf.len() {
        let a = lf[i].field_type
        let b = rf[i].field_type
        let ax = a.id()
        let ay = b.id()
        let dtx = DataType.Store(ax)
        let dty = DataType.Store(ay)
        let a_ph = store.is_unresolved_none(ax)
        let b_ph = store.is_unresolved_none(ay)
        if a_ph { l_ph += 1usize }
        if b_ph { r_ph += 1usize }
        if a_ph && !b_ph { r_only = true }
        if b_ph && !a_ph { l_only = true }
        let ok = if a_ph && b_ph {
            true
        } else if a_ph {
            store.optional_payload_of(dty).is_present() || store.is_optional(ay)
        } else if b_ph {
            store.optional_payload_of(dtx).is_present() || store.is_optional(ax)
        } else if let present(ox) = store.optional_payload_of(dtx), let present(oy) = store.optional_payload_of(dty) {
            ox.same_value_type(oy)
        } else if let present(sx) = dtx.scalar(), let present(sy) = dty.scalar() {
            sx.is(sy)
        } else if let present(px) = store.product_of(dtx), let present(py) = store.product_of(dty) {
            px.is(py)
        } else if let present((px, acc_x)) = store.product_place(dtx), let present((py, acc_y)) = store.product_place(dty) {
            px.is(py) && (acc_x as u32) == (acc_y as u32)
        } else if let present(px) = store.read_byte_product_of(dtx), let present(py) = store.read_byte_product_of(dty) {
            px.is(py)
        } else if let present((px, bx)) = store.region_product_of(dtx), let present((py, by)) = store.region_product_of(dty) {
            px.is(py) && bx.is(by)
        } else if let present((px, bx)) = store.exclusive_byte_descriptor_of(dtx), let present((py, by)) = store.exclusive_byte_descriptor_of(dty) {
            px.is(py) && bx.is(by)
        } else if let present(ex) = store.enumeration_of(dtx), let present(ey) = store.enumeration_of(dty) {
            ex.is(ey)
        } else if let present(ocx) = store.outcome_of(dtx), let present(ocy) = store.outcome_of(dty) {
            ocx.is(ocy)
        } else if let present(bx) = store.text_backing_of(dtx), let present(by) = store.text_backing_of(dty) {
            bx.is(by) || (
                (if let SliceBacking.Static | SliceBacking.Anonymous = bx { true } else { false }) &&
                (if let SliceBacking.Static | SliceBacking.Anonymous = by { true } else { false })
            )
        } else if let present((ex, bx)) = store.tracked_slice_of(dtx), let present((ey, by)) = store.tracked_slice_of(dty) {
            ex.is(ey) && bx.is(by)
        } else if let present(bx) = store.mutable_bytes_of(dtx), let present(by) = store.mutable_bytes_of(dty) {
            bx.is(by)
        } else if store.field_slice_of(a).is_present() && store.field_slice_of(b).is_present() {
            static_bytes_field(store, a) && static_bytes_field(store, b)
        } else if let present(bax) = store.byte_slice_pointer_of(dtx), let present(bay) = store.byte_slice_pointer_of(dty) {
            (bax as u32) == (bay as u32)
        } else {
            store_types_compatible(store, ax, ay)
        }
        if !ok { return none }
        let a_static_text = if let present(SliceBacking.Static) = store.text_backing_of(dtx) { true } else { false }
        let b_anon_text = if let present(SliceBacking.Anonymous) = store.text_backing_of(dty) { true } else { false }
        let chosen = if a_ph { b }
            else if a_static_text && b_anon_text { b }
            else { a }
        if let present(c) = field_to_tuple_value(store, chosen) { merged.push(c) } else { can_merge = false }
    }
    if l_only && r_only && can_merge, let present(key) = tuple_key_from_values(store, merged.as_slice()) {
        if let present(found) = context.tuples.get(key) { return present(ValueType.Product(*found)) }
    }
    present(ValueType.Product(if r_ph < l_ph { right } else { left }))
}

internal fn join_tuple_or_demand<region r>(read context: Context<region r>, mut body: Body, left: ProductId, right: ProductId,
    span: Span): ValueType? throws CheckError {
    let joined = join_tuple_products(context, left, right)
    if let present(ValueType.Product(_)) = joined, tuple_has_placeholder(context, joined) {
        let lf = read context.layouts[left.module_index][left.index].fields
        let rf = read context.layouts[right.module_index][right.index].fields
        if lf.len() == rf.len() {
            let store = read context.types.store
            var l_only = false
            var r_only = false
            var merged = List<ValueType>()
            var ok = true
            for i in 0usize..lf.len() {
                let a = lf[i].field_type
                let b = rf[i].field_type
                let ax = a.id()
                let ay = b.id()
                let a_ph = store.is_unresolved_none(ax)
                let b_ph = store.is_unresolved_none(ay)
                if a_ph && !b_ph { r_only = true }
                if b_ph && !a_ph { l_only = true }
                if let present(c) = field_to_tuple_value(store, if a_ph { b } else { a }) { merged.push(c) } else { ok = false }
            }
            if l_only && r_only && ok {
                let missing = if let present(key) = tuple_key_from_values(store, merged.as_slice()) {
                    context.tuples.get(key).is_none()
                } else { true }
                if missing {
                    let parsed = read context.source.syntax
                    let left_decl = context.declarations[left.module_index].products[left.index].declaration
                    let right_decl = context.declarations[right.module_index].products[right.index].declaration
                    let (target_mod, target_decl) = if left.module_index == context.owner.module_index &&
                        (node(parsed, left_decl).kind.is(NodeKind.Tuple) || node(parsed, left_decl).kind.is(NodeKind.TypeTuple)) {
                        (left.module_index, left_decl)
                    } else if right.module_index == context.owner.module_index &&
                        (node(parsed, right_decl).kind.is(NodeKind.Tuple) || node(parsed, right_decl).kind.is(NodeKind.TypeTuple)) {
                        (right.module_index, right_decl)
                    } else {
                        (left.module_index, left_decl)
                    }
                    body.product_demand = present(ProductDemand.TupleExpr(target_mod, target_decl, take merged, span))
                    throw unsupported(span)
                }
            }
        }
    }
    joined
}

internal fn join_view_types(read store: nylon_types.TypeStore, left: ValueType, right: ValueType): ValueType? {
    if let ValueType.Store(tid) = left, store.is_unresolved_none(tid) {
        match right {
            ValueType.Optional(_) | ValueType.ByteSlicePointer(_) => { return present(right) },
            ValueType.Store(rtid) => {
                if store.is_optional(rtid) || store.is_unresolved_none(rtid) { return present(right) }
            },
            _ => {}
        }
    }
    if let ValueType.Store(tid) = right, store.is_unresolved_none(tid) {
        match left {
            ValueType.Optional(_) | ValueType.ByteSlicePointer(_) => { return present(left) },
            ValueType.Store(ltid) => {
                if store.is_optional(ltid) || store.is_unresolved_none(ltid) { return present(left) }
            },
            _ => {}
        }
    }
    if let ValueType.ReadByteProduct(a) = left, let ValueType.ReadByteProduct(b) = right, a.is(b) { return present(left) }
    if let ValueType.ReadByteProduct(a) = left, let ValueType.Product(b) = right, a.is(b) { return present(left) }
    if let ValueType.Product(a) = left, let ValueType.ReadByteProduct(b) = right, a.is(b) { return present(right) }
    if let ValueType.ReadByteProduct(a) = left, let ValueType.ReadProduct(b) = right, a.is(b) { return present(left) }
    if let ValueType.ReadProduct(a) = left, let ValueType.ReadByteProduct(b) = right, a.is(b) { return present(right) }
    if let ValueType.Product(a) = left, let ValueType.ReadProduct(b) = right, a.is(b) { return present(right) }
    if let ValueType.ReadProduct(a) = left, let ValueType.Product(b) = right, a.is(b) { return present(left) }
    if let ValueType.RegionProduct(id, a) = left, let ValueType.RegionProduct(found, b) = right, id.is(found) {
        if a.accepts(b) { return present(left) }
        if b.accepts(a) { return present(right) }
        if let (SliceBacking.Temporary(_), _) | (_, SliceBacking.Temporary(_)) = (a, b) { return none }
        return present(ValueType.RegionProduct(id, SliceBacking.Anonymous))
    }
    if left.is_text() && right.is_text() {
        let a = left.text_backing().or_panic()
        let b = right.text_backing().or_panic()
        if a.accepts(b) { return present(left) }
        if b.accepts(a) { return present(right) }
        return present(ValueType.Text(SliceBacking.Anonymous))
    }
    if left.is_bytes() && right.is_bytes() && (left.is_byte_view() || right.is_byte_view()) {
        if let present(a) = left.byte_backing(), let present(b) = right.byte_backing() {
            if a.accepts(b) { return present(left) }
            if b.accepts(a) { return present(right) }
        }
        if let ValueType.ByteArray(_) = left { return present(right) }
        if let ValueType.ByteArray(_) = right { return present(left) }
        return present(ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous))
    }
    none
}

fn join_match<region r>(read context: Context<region r>, mut body: Body, result: ValueType?, branch: ValueType?, span: Span): ValueType? throws CheckError {
    let present(value) = branch else { return result }
    let present(previous) = result else { return branch }
    if store_unify(context, mut body, previous, value) { return result }
    if store_unify(context, mut body, value, previous) { return branch }
    let joined = join_view_types(context.types.store, previous, value)
    if joined.is_present() { return joined }
    throw CheckError(CheckPhase.Type, span, "match arms must have the same result type")
}

// Bias signed bits into unsigned order so even i128::MIN and u128::MAX
// can be represented without a wider type. Intervals have inclusive ends.
copy type ScalarInterval { low: u128; high: u128 }

fn domain_max(scalar: Scalar): u128 {
    if scalar.is(Scalar.Bool) { return 1u128 }
    if scalar.is(Scalar.Char) { return 0x10ffffu128 }
    scalar.integer_mask()
}

fn ordered_bits(read body: Body, id: NodeId, scalar: Scalar, span: Span): u128 throws CheckError {
    let present(fact) = checked_fact(body, id) else { throw unsupported(span) }
    let present(bits) = fact.integer else { throw unsupported(span) }
    if scalar.is_signed() { bits ^ (1u128 << (scalar.integer_width() - 1u32)) } else { bits }
}

// Merge overlapping or adjacent intervals. Subtract only in increasing
// order so adjacency at the largest endpoint never wraps.
fn cover_interval(mut ranges: List<ScalarInterval>, interval: ScalarInterval): bool {
    var low = interval.low
    var high = interval.high
    var at = 0usize
    while at < ranges.len() {
        let old = ranges[at]
        if old.low <= low && old.high >= high { return false }
        if (old.high < low && low - old.high > 1u128) ||
            (high < old.low && old.low - high > 1u128) {
            at += 1usize
            continue
        }
        if old.low < low { low = old.low }
        if old.high > high { high = old.high }
        let _ = ranges.swap_remove(at)
    }
    ranges.push(ScalarInterval(low, high))
    true
}

fn cover_pattern<region r>(read context: Context<region r>, read body: Body, id: NodeId,
    scalar: Scalar, mut ranges: List<ScalarInterval>, mut redundant: List<Span>): bool throws CheckError {
    let parsed = read context.source.syntax
    let pattern = node(parsed, id)
    if pattern.kind.is(NodeKind.PatternAt) {
        return try cover_pattern(context, body, child(parsed, pattern, 1u32), scalar, mut ranges, mut redundant)
    }
    if pattern.kind.is(NodeKind.PatternOr) {
        var useful = false
        for i in pattern.children.begin..pattern.children.end {
            let part = parsed.children[i as usize]
            if try cover_pattern(context, body, part, scalar, mut ranges, mut redundant) {
                useful = true
            } else if redundant.is_empty() {
                redundant.push(node(parsed, part).span)
            }
        }
        return useful
    }
    if pattern.kind.is(NodeKind.PatternWildcard) || pattern.kind.is(NodeKind.Name) {
        return cover_interval(mut ranges, ScalarInterval(0u128, domain_max(scalar)))
    }
    if pattern.kind.is(NodeKind.PatternRange) {
        let low = try ordered_bits(body, child(parsed, pattern, 0u32), scalar, pattern.span)
        let high = try ordered_bits(body, child(parsed, pattern, 1u32), scalar, pattern.span)
        let op = try operator_span(parsed, pattern)
        let bytes = context.source.bytes.as_slice()
        let inclusive = read bytes[op.begin as usize..op.end as usize] == b"..="
        return cover_interval(mut ranges, ScalarInterval(low, if inclusive { high } else { high - 1u128 }))
    }
    let bit = try ordered_bits(body, id, scalar, pattern.span)
    cover_interval(mut ranges, ScalarInterval(bit, bit))
}

internal fn check_scalar_pattern<region r>(read context: Context<region r>, mut body: Body,
    id: NodeId, scalar: Scalar, register_bindings: bool = true): Unit throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let pattern = node(parsed, id)
    if pattern.kind.is(NodeKind.PatternOr) {
        for position in pattern.children.begin..pattern.children.end {
            try check_scalar_pattern(context, mut body, parsed.children[position as usize], scalar,
                register_bindings && position == pattern.children.begin)
        }
        return
    }
    if pattern.kind.is(NodeKind.PatternWildcard) { return }
    if pattern.kind.is(NodeKind.Name) {
        let sp = try name(bytes, parsed, pattern)
        let vt = ValueType.Concrete(scalar)
        let slot = if register_bindings {
            let b = Binding.Local(body.local_count)
            body.local_count += 1usize
            body.bind_local(take sp, Local(present(vt), b, false))
            b
        } else {
            let present(existing) = context.resolve(body, sp) else {
                throw CheckError(CheckPhase.Name, pattern.span, "or-pattern alternatives must bind identical names")
            }
            existing.binding
        }
        body.record(id, Fact(present(vt), present(slot), none))
        return
    }
    if pattern.kind.is(NodeKind.PatternAt) {
        let name_id = child(parsed, pattern, 0u32)
        let sub_id = child(parsed, pattern, 1u32)
        let sp = try name(bytes, parsed, node(parsed, name_id))
        let vt = ValueType.Concrete(scalar)
        let slot = if register_bindings {
            let b = Binding.Local(body.local_count)
            body.local_count += 1usize
            body.bind_local(take sp, Local(present(vt), b, false))
            b
        } else {
            let present(existing) = context.resolve(body, sp) else {
                throw CheckError(CheckPhase.Name, node(parsed, name_id).span, "or-pattern alternatives must bind identical names")
            }
            existing.binding
        }
        body.record(name_id, Fact(present(vt), present(slot), none))
        try check_scalar_pattern(context, mut body, sub_id, scalar, register_bindings)
        return
    }
    if pattern.kind.is(NodeKind.PatternRange) {
        if scalar.is(Scalar.Bool) {
            throw CheckError(CheckPhase.Type, pattern.span, "range pattern requires integer or char bounds")
        }
        let child_count = pattern.children.end - pattern.children.begin
        if child_count != 2u32 { throw unsupported(pattern.span) }
        let lo_id = child(parsed, pattern, 0u32)
        let hi_id = child(parsed, pattern, 1u32)
        try check_scalar_pattern(context, mut body, lo_id, scalar, false)
        try check_scalar_pattern(context, mut body, hi_id, scalar, false)
        let present(lo_fact) = checked_fact(body, lo_id) else { throw unsupported(pattern.span) }
        let present(hi_fact) = checked_fact(body, hi_id) else { throw unsupported(pattern.span) }
        let present(lo_bits) = lo_fact.integer else { throw unsupported(pattern.span) }
        let present(hi_bits) = hi_fact.integer else { throw unsupported(pattern.span) }
        let present(op_idx) = pattern.operation else { throw unsupported(pattern.span) }
        let op_sp = parsed.tokens[op_idx as usize].span
        let inclusive = read bytes[op_sp.begin as usize..op_sp.end as usize] == b"..="
        let greater = if scalar.is_signed() {
            let w = scalar.integer_width()
            let sign_bit = 1u128 << (w - 1u32)
            let lo_neg = (lo_bits & sign_bit) != 0u128
            let hi_neg = (hi_bits & sign_bit) != 0u128
            (!lo_neg && hi_neg) || (lo_neg == hi_neg && lo_bits > hi_bits)
        } else {
            lo_bits > hi_bits
        }
        if greater || (!inclusive && lo_bits == hi_bits) {
            throw CheckError(CheckPhase.Type, pattern.span, "empty or reversed range pattern")
        }
        body.record(id, Fact(present(ValueType.Concrete(scalar)), none, none))
        return
    }
    if !pattern.kind.is(NodeKind.PatternLiteral) && !pattern.kind.is(NodeKind.Integer) &&
        !pattern.kind.is(NodeKind.Character) && !pattern.kind.is(NodeKind.Byte) &&
        !pattern.kind.is(NodeKind.Boolean) && !pattern.kind.is(NodeKind.Unary) {
        throw CheckError(CheckPhase.Type, pattern.span, "incompatible aggregate shape")
    }
    let token = parsed.tokens[(pattern.tokens.end - 1u32) as usize]
    let spelling = read context.source.bytes.as_slice()[token.span.begin as usize..token.span.end as usize]
    let bits = if token.kind.is(Kind.Byte) || token.kind.is(Kind.Character) {
        let byte = token.kind.is(Kind.Byte)
        if !scalar.is(if byte { Scalar.U8 } else { Scalar.Char }) {
            throw CheckError(CheckPhase.Type, pattern.span, "literal pattern type does not match the scrutinee")
        }
        var diagnostics = Diagnostics()
        let present(value) = character_value(spelling, byte, token.span, mut diagnostics) else { throw unsupported(pattern.span) }
        value as u128
    } else if token.kind.is(Kind.Integer) && scalar.integer_width() != 0u32 {
        let (suffix, magnitude) = try integer(spelling, token.span)
        let negative = pattern.tokens.end - pattern.tokens.begin == 2u32
        let mask = scalar.integer_mask()
        let limit = if scalar.is_signed() { (mask >> 1u32) + (negative as u128) } else { mask }
        let mismatched_suffix = if let present(declared) = suffix { !declared.is(scalar) } else { false }
        if mismatched_suffix || (negative && !scalar.is_signed()) || magnitude > limit {
            let msg = match scalar {
                Scalar.I8 => "pattern literal is outside the i8 range",
                Scalar.I16 => "pattern literal is outside the i16 range",
                Scalar.I32 => "pattern literal is outside the i32 range",
                Scalar.I64 => "pattern literal is outside the i64 range",
                Scalar.I128 => "pattern literal is outside the i128 range",
                Scalar.Isize => "pattern literal is outside the isize range",
                Scalar.U8 => "pattern literal is outside the u8 range",
                Scalar.U16 => "pattern literal is outside the u16 range",
                Scalar.U32 => "pattern literal is outside the u32 range",
                Scalar.U64 => "pattern literal is outside the u64 range",
                Scalar.U128 => "pattern literal is outside the u128 range",
                Scalar.Usize => "pattern literal is outside the usize range",
                _ => "pattern literal is outside the integer range"
            }
            throw CheckError(CheckPhase.Type, pattern.span, msg)
        }
        if negative { 0u128.wrapping_sub(magnitude) & mask } else { magnitude }
    } else if scalar.is(Scalar.Bool) && (spelling == b"true" || spelling == b"false") {
        (spelling == b"true") as u128
    } else { throw unsupported(pattern.span) }
    body.record(id, Fact(present(ValueType.Concrete(scalar)), none, present(bits)))
}

internal fn is_array_or_slice_value(ty: ValueType): bool {
    match ty {
        ValueType.Array(_) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) | ValueType.ByteArray(_) => true,
        ValueType.MutableBytes(_) | ValueType.TrackedSlice(_, _) => true,
        _ => false
    }
}

internal fn is_store_array_or_slice<region r>(read context: Context<region r>, ty: ValueType): bool {
    if is_array_or_slice_value(ty) { return true }
    if let ValueType.Store(tid) = ty {
        return store_index_info(context, tid).is_present()
    }
    false
}

internal fn check_array_pattern<region r>(read context: Context<region r>, mut body: Body,
    id: NodeId, scrutinee: ValueType, taking: bool, register_bindings: bool = true,
    writable: bool = false): bool throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let pattern = node(parsed, id)
    if !pattern.kind.is(NodeKind.PatternArray) { throw unsupported(pattern.span) }
    let (elem_ty, slice_rest_ty, static_len) = match scrutinee {
        ValueType.Array(arr) => (ValueType.Concrete(arr.element), scrutinee, present(arr.count)),
        ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | ValueType.MutableBytes(_) => (ValueType.Concrete(Scalar.U8), ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous), none),
        ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) | ValueType.ByteArray(_) => (ValueType.Concrete(Scalar.U8), ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static), none),
        ValueType.TrackedSlice(SliceElement.Product(p), SliceBacking.Anonymous) => {
            let el = if context.declarations[p.module_index].products[p.index].copyable {
                ValueType.Product(p)
            } else { ValueType.ReadProduct(p) }
            (el, ValueType.TrackedSlice(SliceElement.Product(p), SliceBacking.Anonymous), none)
        },
        ValueType.TrackedSlice(se, backing) => (ValueType.from_data(context.types.store, context.types.store.slice_element_value_type(se)), ValueType.TrackedSlice(se, backing), none),
        ValueType.Store(tid) => {
            if let present((elem_tid, len_opt, _)) = store_index_info(context, tid) {
                let slen = if let present(cnt) = len_opt { present(cnt as usize) } else { none }
                (store_value_type(context, elem_tid), scrutinee, slen)
            } else {
                throw CheckError(CheckPhase.Type, pattern.span, "array pattern requires an array or slice scrutinee")
            }
        },
        _ => {
            throw CheckError(CheckPhase.Type, pattern.span, "array pattern requires an array or slice scrutinee")
        }
    }
    let n = (pattern.children.end - pattern.children.begin) as usize
    var rest_idx: usize? = none
    for ci in 0usize..n {
        let cn = node(parsed, child(parsed, pattern, ci as u32))
        let is_rest = cn.kind.is(NodeKind.PatternRest) ||
            (cn.kind.is(NodeKind.PatternAt) && node(parsed, child(parsed, cn, 1u32)).kind.is(NodeKind.PatternRest))
        if is_rest {
            if rest_idx.is_present() {
                throw CheckError(CheckPhase.Type, cn.span, "a slice pattern has only one rest")
            }
            rest_idx = present(ci)
        }
    }
    if let present(slen) = static_len {
        if rest_idx.is_none() && slen != n {
            throw CheckError(CheckPhase.Type, pattern.span, "pattern length does not match")
        }
        if rest_idx.is_present() && slen + 1usize < n {
            throw CheckError(CheckPhase.Type, pattern.span, "pattern length does not match")
        }
    }
    var irrefutable = if static_len.is_present() { true }
        else { rest_idx.is_present() && n == 1usize }
    for ci in 0usize..n {
        let cid = child(parsed, pattern, ci as u32)
        let cnode = node(parsed, cid)
        if rest_idx == present(ci) {
            if cnode.kind.is(NodeKind.PatternAt) {
                let name_id = child(parsed, cnode, 0u32)
                let bound_rest_ty = if let ValueType.Array(arr) = scrutinee {
                    ValueType.Array(ScalarArray(arr.element, arr.count - (n - 1usize)))
                } else if let ValueType.Store(tid) = scrutinee,
                    let present((elem_tid, count)) = context.types.store.array_parts(tid),
                    let present(elem_sc) = store_scalar(elem_tid) {
                    ValueType.Array(ScalarArray(elem_sc, (count as usize) - (n - 1usize)))
                } else { slice_rest_ty }
                let sp = try name(bytes, parsed, node(parsed, name_id))
                let slot = if register_bindings {
                    let idx = body.local_count
                    let b = Binding.Local(idx)
                    body.local_count += 1usize
                    if writable {
                        let _ = body.mut_slice_locals.insert(idx + 0usize)
                    }
                    body.bind_local(take sp, Local(present(bound_rest_ty), b, writable))
                    b
                } else {
                    let present(existing) = context.resolve(body, sp) else {
                        throw CheckError(CheckPhase.Name, node(parsed, name_id).span, "or-pattern alternatives must bind identical names")
                    }
                    existing.binding
                }
                body.record(name_id, Fact(present(bound_rest_ty), present(slot), none))
                body.record(cid, Fact(present(bound_rest_ty), none, none))
            }
            continue
        }
        let child_irref = try check_subpattern(context, mut body, cid, elem_ty, taking, register_bindings, writable)
        if !child_irref { irrefutable = false }
    }
    body.record(id, Fact(present(scrutinee), none, none))
    irrefutable
}

internal fn check_subpattern<region r>(read context: Context<region r>, mut body: Body,
    id: NodeId, ty: ValueType, taking: bool, register_bindings: bool = true,
    writable: bool = false): bool throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let pattern = node(parsed, id)
    if pattern.kind.is(NodeKind.PatternWildcard) { return true }
    if pattern.kind.is(NodeKind.PatternRest) {
        throw CheckError(CheckPhase.Type, pattern.span, "rest pattern requires an array context")
    }
    if pattern.kind.is(NodeKind.Name) {
        let sp = try name(bytes, parsed, pattern)
        if let present(cidx) = try super.super.constant_target(context, context.owner.module_index, sp, pattern.span) {
            let c = context.constants[cidx]
            match c.ty {
                super.super.ConstantType.Scalar(sc) if sc.integer_width() != 0u32 || sc.is(Scalar.Bool) => {},
                _ => { throw CheckError(CheckPhase.Type, pattern.span, "constant pattern supports only integer and bool constants") }
            }
        }
        let slot = if register_bindings {
            let b = Binding.Local(body.local_count)
            body.local_count += 1usize
            body.bind_local(take sp, Local(present(ty), b, writable))
            b
        } else {
            let present(existing) = context.resolve(body, sp) else {
                throw CheckError(CheckPhase.Name, pattern.span, "or-pattern alternatives must bind identical names")
            }
            existing.binding
        }
        body.record(id, Fact(present(ty), present(slot), none))
        return true
    }
    if pattern.kind.is(NodeKind.PatternAt) {
        let name_id = child(parsed, pattern, 0u32)
        let sub_id = child(parsed, pattern, 1u32)
        if taking && value_is_owned(context, present(ty)) && !node(parsed, sub_id).kind.is(NodeKind.PatternWildcard) {
            throw CheckError(CheckPhase.Ownership, pattern.span, "non-Copy at-pattern cannot move both whole value and payload")
        }
        let sp = try name(bytes, parsed, node(parsed, name_id))
        let slot = if register_bindings {
            let b = Binding.Local(body.local_count)
            body.local_count += 1usize
            body.bind_local(take sp, Local(present(ty), b, writable))
            b
        } else {
            let present(existing) = context.resolve(body, sp) else {
                throw CheckError(CheckPhase.Name, node(parsed, name_id).span, "or-pattern alternatives must bind identical names")
            }
            existing.binding
        }
        body.record(name_id, Fact(present(ty), present(slot), none))
        return try check_subpattern(context, mut body, sub_id, ty, taking, register_bindings, writable)
    }
    if pattern.kind.is(NodeKind.PatternOr) {
        var any_irref = false
        for position in pattern.children.begin..pattern.children.end {
            let child_irref = try check_subpattern(context, mut body, parsed.children[position as usize], ty,
                taking, register_bindings && position == pattern.children.begin, writable)
            if child_irref { any_irref = true }
        }
        return any_irref
    }
    if pattern.kind.is(NodeKind.PatternArray) {
        return try check_array_pattern(context, mut body, id, ty, taking, register_bindings, writable)
    }
    if pattern.kind.is(NodeKind.PatternTuple) {
        if let ValueType.Product(prod) = ty {
            try bind_copy_tuple_pattern(context, mut body, id, prod, register_bindings)
            return false
        }
        if let ValueType.Store(tid) = ty {
            if let present(prod) = store_product_id(context, tid) {
                try bind_copy_tuple_pattern(context, mut body, id, prod, register_bindings)
                return false
            }
            if let present(elems) = store_tuple_components(context, tid) {
                try bind_store_tuple_pattern(context, mut body, id, tid, elems.as_slice(), register_bindings)
                return false
            }
        }
        throw CheckError(CheckPhase.Type, pattern.span, "tuple pattern requires a tuple value")
    }
    if pattern.kind.is(NodeKind.PatternRange) || pattern.kind.is(NodeKind.PatternLiteral) ||
        pattern.kind.is(NodeKind.Integer) || pattern.kind.is(NodeKind.Character) ||
        pattern.kind.is(NodeKind.Byte) || pattern.kind.is(NodeKind.Boolean) || pattern.kind.is(NodeKind.Unary) {
        if value_is_non_scalar(context, ty) {
            throw CheckError(CheckPhase.Type, pattern.span, "scalar pattern cannot match a non-scalar scrutinee")
        }
        let scalar = value_scalar(context, mut body, ty).or(Scalar.I32)
        try require_value_type(context, mut body, present(ty), ValueType.Concrete(scalar), pattern.span)
        try check_scalar_pattern(context, mut body, id, scalar, register_bindings)
        return false
    }
    if pattern.kind.is(NodeKind.PatternVariant) || pattern.kind.is(NodeKind.None) {
        if let ValueType.Enumeration(owner) = ty {
            let _ = try pattern_variant(context, mut body, id, owner, true, false, register_bindings)
            return false
        }
        if let ValueType.Optional(payload) = ty {
            let arity = pattern.children.end - pattern.children.begin
            if pattern.kind.is(NodeKind.None) || arity == 1u32 { return false }
            let tag = node(parsed, child(parsed, pattern, 0u32)).span
            let alt = try optional_pattern(read bytes[tag.begin as usize..tag.end as usize], arity, pattern.span)
            if !alt {
                let _ = try bind_variant_payload(context, mut body, pattern, context.types.store.copy_value_type(payload), true, false, register_bindings)
            }
            return false
        }
        if let ValueType.Store(tid) = ty {
            if let present(owner) = store_enum_id(context, tid) {
                let _ = try pattern_variant(context, mut body, id, owner, true, false, register_bindings)
                return false
            }
            if let present(payload_tid) = context.types.store.optional_payload(tid) {
                let arity = pattern.children.end - pattern.children.begin
                if pattern.kind.is(NodeKind.None) || arity == 1u32 { return false }
                let tag = node(parsed, child(parsed, pattern, 0u32)).span
                let alt = try optional_pattern(read bytes[tag.begin as usize..tag.end as usize], arity, pattern.span)
                if !alt {
                    let _ = try bind_variant_payload(context, mut body, pattern, store_to_data_type(context, payload_tid), true, false, register_bindings)
                }
                return false
            }
            if let present((ok_tid, err_tid)) = context.types.store.outcome_parts(tid) {
                let arity = pattern.children.end - pattern.children.begin
                if arity != 2u32 { throw unsupported(pattern.span) }
                let tag = node(parsed, child(parsed, pattern, 0u32)).span
                let sp = read bytes[tag.begin as usize..tag.end as usize]
                if sp != b"success" && sp != b"failure" { throw unsupported(pattern.span) }
                let pay_tid = if sp == b"failure" { err_tid } else { ok_tid }
                let _ = try bind_variant_payload(context, mut body, pattern, store_to_data_type(context, pay_tid), true, false, register_bindings)
                return false
            }
            if context.types.store.is_sum(tid) {
                let _ = try check_store_sum_pattern(context, mut body, id, tid, true, false, register_bindings)
                return false
            }
        }
    }
    throw unsupported(pattern.span)
}

// The names one tuple-subject arm binds, in source order (an or-pattern by its first alternative);
// binding one name twice is rejected at the second binding.
fn collect_tuple_arm_bindings<region r>(read context: Context<region r>, id: NodeId, mut bound: Set<List<u8>>): Unit throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let pattern = node(parsed, id)
    if pattern.kind.is(NodeKind.Name) {
        let spelling = try name(bytes, parsed, pattern)
        if (try super.super.constant_target(context, context.owner.module_index, spelling, pattern.span)).is_present() { return }
        if !bound.insert(spelling.as_slice().to_vec()) {
            throw CheckError(CheckPhase.Name, pattern.span, "duplicate pattern binding")
        }
        return
    }
    if pattern.kind.is(NodeKind.PatternOr) {
        if pattern.children.end > pattern.children.begin {
            try collect_tuple_arm_bindings(context, child(parsed, pattern, 0u32), mut bound)
        }
        return
    }
    if pattern.kind.is(NodeKind.PatternVariant) {
        var delimiter = pattern.tokens.end
        for ti in pattern.tokens.begin..pattern.tokens.end {
            let token = parsed.tokens[ti as usize]
            if token.kind.is(Kind.Symbol) {
                let tok = read bytes[token.span.begin as usize..token.span.end as usize]
                if tok == b"(" || tok == b"{" {
                    delimiter = ti
                    break
                }
            }
        }
        var index = pattern.children.begin
        while index < pattern.children.end {
            let part = node(parsed, parsed.children[index as usize])
            if part.tokens.begin >= delimiter {
                try collect_tuple_arm_bindings(context, parsed.children[index as usize], mut bound)
            }
            index += 1u32
        }
        return
    }
    if !pattern.kind.is(NodeKind.PatternTuple) { return }
    var index = pattern.children.begin
    while index < pattern.children.end {
        try collect_tuple_arm_bindings(context, parsed.children[index as usize], mut bound)
        index += 1u32
    }
}

// The arms of a match over a tuple's components, shared by a literal `match (a, b)` and a
// copyable tuple-typed scrutinee; `covering` also requires the unguarded arms to cover every value.
fn check_tuple_arms<region r>(read context: Context<region r>, mut body: Body, item: SyntaxNode,
    read elem_types: List<ValueType>, reachable: bool, byte_view: bool, expected: ValueType?,
    covering: bool): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    if covering {
        // Lowering projects the components and tests each arm's tuple pattern; a whole-tuple
        // binding or at-pattern has no component form.
        for position in (item.children.begin + 1u32)..item.children.end {
            let arm = node(parsed, parsed.children[position as usize])
            let pat = node(parsed, child(parsed, arm, 0u32))
            let alt_count = if pat.kind.is(NodeKind.PatternOr) { pat.children.end - pat.children.begin } else { 1u32 }
            for ai in 0u32..alt_count {
                let sub = if pat.kind.is(NodeKind.PatternOr) { node(parsed, child(parsed, pat, ai)) } else { pat }
                if !sub.kind.is(NodeKind.PatternTuple) && !sub.kind.is(NodeKind.PatternWildcard) { throw unsupported(sub.span) }
            }
        }
    }
    var result: ValueType? = none
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm = node(parsed, parsed.children[position as usize])
        let arm_count = arm.children.end - arm.children.begin
        if arm_count != 2u32 && arm_count != 3u32 { throw unsupported(arm.span) }
        let pat_id = child(parsed, arm, 0u32)
        let pat = node(parsed, pat_id)
        let scope = body.shadows.len()
        let alt_count = if pat.kind.is(NodeKind.PatternOr) { pat.children.end - pat.children.begin } else { 1u32 }
        for ai in 0u32..alt_count {
            let sub_id = if pat.kind.is(NodeKind.PatternOr) { child(parsed, pat, ai) } else { pat_id }
            let sub = node(parsed, sub_id)
            let bind = ai == 0u32
            if sub.kind.is(NodeKind.Name) {
                let sp = try name(bytes, parsed, sub)
                if let present(cidx) = try super.super.constant_target(context, context.owner.module_index, sp, sub.span) {
                    match context.constants[cidx].ty {
                        super.super.ConstantType.Scalar(sc) if sc.integer_width() != 0u32 || sc.is(Scalar.Bool) => {},
                        _ => { throw CheckError(CheckPhase.Type, sub.span, "constant pattern supports only integer and bool constants") }
                    }
                }
            }
            if sub.kind.is(NodeKind.PatternTuple) {
                var arm_bound = Set<List<u8>>()
                try collect_tuple_arm_bindings(context, sub_id, mut arm_bound)
                let n = (sub.children.end - sub.children.begin) as usize
                if n != elem_types.len() {
                    throw CheckError(CheckPhase.Type, sub.span, "tuple pattern arity does not match subject")
                }
                for ei in 0usize..n {
                    let cid = child(parsed, sub, ei as u32)
                    let cnode = node(parsed, cid)
                    let ety = elem_types[ei]
                    if cnode.kind.is(NodeKind.PatternWildcard) { continue }
                    if cnode.kind.is(NodeKind.PatternLiteral) || cnode.kind.is(NodeKind.PatternRange) ||
                        cnode.kind.is(NodeKind.Boolean) || cnode.kind.is(NodeKind.Integer) ||
                        cnode.kind.is(NodeKind.Character) || cnode.kind.is(NodeKind.Byte) {
                        if value_is_non_scalar(context, ety) {
                            throw CheckError(CheckPhase.Type, cnode.span, "scalar literal pattern cannot match a non-scalar tuple element")
                        }
                        let scalar = value_scalar(context, mut body, ety).or(Scalar.I32)
                        try require_value_type(context, mut body, present(ety), ValueType.Concrete(scalar), cnode.span)
                        if cnode.kind.is(NodeKind.PatternLiteral) || cnode.kind.is(NodeKind.PatternRange) {
                            try check_scalar_pattern(context, mut body, cid, scalar, bind)
                        } else {
                            let lit_vt = try expression(context, mut body, cid, reachable, false, false, present(ValueType.Concrete(scalar)))
                            try require_value_type(context, mut body, lit_vt, ValueType.Concrete(scalar), cnode.span)
                        }
                        continue
                    }
                    if cnode.kind.is(NodeKind.Name) {
                        // Lowering binds each element name from its recorded slot, in every alternative.
                        let sp = try name(bytes, parsed, cnode)
                        if bind {
                            let slot = Binding.Local(body.local_count)
                            body.local_count += 1usize
                            body.bind_local(take sp, Local(present(ety), slot, false))
                            body.record(cid, Fact(present(ety), present(slot), none))
                        } else if let present(existing) = context.resolve(body, sp) {
                            body.record(cid, Fact(present(ety), present(existing.binding), none))
                        }
                    } else if cnode.kind.is(NodeKind.PatternAt) || cnode.kind.is(NodeKind.PatternArray) {
                        let _ = try check_subpattern(context, mut body, cid, ety, false, bind)
                    } else if cnode.kind.is(NodeKind.PatternVariant) {
                        if let ValueType.Enumeration(owner) = ety {
                            let _ = try pattern_variant(context, mut body, cid, owner, true, false, bind)
                        } else if let ValueType.Optional(payload) = ety {
                            let arity = cnode.children.end - cnode.children.begin
                            if arity > 0u32 {
                                let tag = node(parsed, child(parsed, cnode, 0u32)).span
                                let alt = try optional_pattern(read bytes[tag.begin as usize..tag.end as usize], arity, cnode.span)
                                if !alt && bind {
                                    let _ = try bind_variant_payload(context, mut body, cnode, context.types.store.copy_value_type(payload), true)
                                }
                            }
                        } else if let ValueType.Store(_) = ety {
                            let _ = try check_subpattern(context, mut body, cid, ety, false, bind)
                        }
                    } else if cnode.kind.is(NodeKind.PatternOr) {
                        if let ValueType.Enumeration(owner) = ety {
                            for oi in cnode.children.begin..cnode.children.end {
                                let _ = try pattern_variant(context, mut body, parsed.children[oi as usize], owner, true, false, bind && oi == cnode.children.begin)
                            }
                        } else if !value_is_non_scalar(context, ety) {
                            let scalar = value_scalar(context, mut body, ety).or(Scalar.I32)
                            try require_value_type(context, mut body, present(ety), ValueType.Concrete(scalar), cnode.span)
                            try check_scalar_pattern(context, mut body, cid, scalar, bind)
                        } else if is_store_array_or_slice(context, ety) {
                            let _ = try check_subpattern(context, mut body, cid, ety, false, bind)
                        } else if let ValueType.Store(_) = ety {
                            let _ = try check_subpattern(context, mut body, cid, ety, false, bind)
                        }
                    }
                }
            }
        }
        if arm_count == 3u32 {
            let raw_guard = child(parsed, arm, 1u32)
            let guard_expr = if node(parsed, raw_guard).kind.is(NodeKind.Guard) {
                child(parsed, node(parsed, raw_guard), 0u32)
            } else { raw_guard }
            let guard_val = try expression(context, mut body, guard_expr, reachable)
            try require_value_type(context, mut body, guard_val, ValueType.Concrete(Scalar.Bool), node(parsed, guard_expr).span)
        }
        let branch = child(parsed, arm, arm_count - 1u32)
        let arm_expected = if expected.is_present() { expected }
            else if tuple_has_placeholder(context, result) { none }
            else { result }
        let skip_none = arm_expected.is_none() && node(parsed, branch).kind.is(NodeKind.None)
        if !skip_none {
            let value = try match_branch(context, mut body, branch, reachable, byte_view, arm_expected)
            result = try join_branch_values(context, mut body, result, value, node(parsed, branch).span)
        }
        body.restore_scope(scope)
    }
    if covering {
        let covered = try tuple_match_exhaustive(context, body, item, elem_types)
        if !covered { throw CheckError(CheckPhase.Type, item.span, "non-exhaustive match") }
    }
    if let present(final_val) = result {
        for position in (item.children.begin + 1u32)..item.children.end {
            let arm = node(parsed, parsed.children[position as usize])
            let ac = arm.children.end - arm.children.begin
            if ac >= 2u32 {
                rewrite_branch_result(context, mut body, child(parsed, arm, ac - 1u32), final_val)
            }
        }
    }
    result
}

// Whether the unguarded arms of a tuple match cover every value: usefulness over the component
// columns. Bool, enum and optional columns split by constructor, and a variant pattern covers its
// variant whatever its payload sub-patterns are, as the enum match's coverage counts it; any
// other column is covered only by an irrefutable pattern.
fn tuple_match_exhaustive<region r>(read context: Context<region r>, read body: Body, item: SyntaxNode,
    read elem_types: List<ValueType>): bool throws CheckError {
    let parsed = read context.source.syntax
    var rows = List<List<NodeId>>()
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm = node(parsed, parsed.children[position as usize])
        if arm.children.end - arm.children.begin != 2u32 { continue }
        let pat_id = child(parsed, arm, 0u32)
        let pat = node(parsed, pat_id)
        let alt_count = if pat.kind.is(NodeKind.PatternOr) { pat.children.end - pat.children.begin } else { 1u32 }
        for ai in 0u32..alt_count {
            let sub_id = if pat.kind.is(NodeKind.PatternOr) { child(parsed, pat, ai) } else { pat_id }
            let sub = node(parsed, sub_id)
            if sub.kind.is(NodeKind.PatternWildcard) { return true }
            if !sub.kind.is(NodeKind.PatternTuple) || (sub.children.end - sub.children.begin) as usize != elem_types.len() { continue }
            var row = List<NodeId>()
            for ei in 0usize..elem_types.len() { row.push(child(parsed, sub, ei as u32)) }
            rows.push(take row)
        }
    }
    var selected = List<usize>()
    for index in 0usize..rows.len() { selected.push(index) }
    try tuple_rows_exhaustive(context, body, rows, elem_types, selected, 0usize)
}

fn tuple_rows_exhaustive<region r>(read context: Context<region r>, read body: Body, read rows: List<List<NodeId>>,
    read elem_types: List<ValueType>, read selected: List<usize>, column: usize): bool throws CheckError {
    if selected.is_empty() { return false }
    if column == elem_types.len() { return true }
    let ety = elem_types[column]
    let count = tuple_column_constructors(context, ety)
    var heads = Set<usize>()
    var defaults = List<usize>()
    for si in 0usize..selected.len() {
        let index = selected[si]
        let irrefutable = try column_pattern_heads(context, body, rows[index][column], ety, mut heads)
        if irrefutable { defaults.push(index) }
    }
    if count == 0usize || heads.len() < count {
        return try tuple_rows_exhaustive(context, body, rows, elem_types, defaults, column + 1usize)
    }
    for constructor in 0usize..count {
        var specialized = List<usize>()
        for si in 0usize..selected.len() {
            let index = selected[si]
            var covered = Set<usize>()
            let irrefutable = try column_pattern_heads(context, body, rows[index][column], ety, mut covered)
            if irrefutable || covered.contains(constructor) { specialized.push(index) }
        }
        let rest = try tuple_rows_exhaustive(context, body, rows, elem_types, specialized, column + 1usize)
        if !rest { return false }
    }
    true
}

// The enumeration a tuple component column ranges over, if any.
fn tuple_column_enum<region r>(read context: Context<region r>, ety: ValueType): EnumId? {
    match ety {
        ValueType.Enumeration(owner) => present(owner),
        ValueType.Store(tid) => store_enum_id(context, tid),
        _ => none
    }
}

fn tuple_column_is_bool(ety: ValueType): bool {
    match ety {
        ValueType.Concrete(scalar) => scalar.is(Scalar.Bool),
        ValueType.Store(tid) => if let present(scalar) = store_scalar(tid) { scalar.is(Scalar.Bool) } else { false },
        _ => false
    }
}

fn tuple_column_is_optional<region r>(read context: Context<region r>, ety: ValueType): bool {
    match ety {
        ValueType.Optional(_) => true,
        ValueType.Store(tid) => context.types.store.optional_payload(tid).is_present(),
        _ => false
    }
}

// How many constructors a column's type has (false/true, none/present, or the variants); zero
// when only an irrefutable pattern covers it.
fn tuple_column_constructors<region r>(read context: Context<region r>, ety: ValueType): usize {
    if tuple_column_is_bool(ety) || tuple_column_is_optional(context, ety) { return 2usize }
    if let present(owner) = tuple_column_enum(context, ety) {
        return context.declarations[owner.module_index].enumerations[owner.index].variants.len()
    }
    0usize
}

// Adds the constructors a component pattern covers to `heads`; true when it covers every value.
fn column_pattern_heads<region r>(read context: Context<region r>, read body: Body, id: NodeId, ety: ValueType,
    mut heads: Set<usize>): bool throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let pattern = node(parsed, id)
    if pattern.kind.is(NodeKind.PatternWildcard) || pattern.kind.is(NodeKind.Name) || pattern.kind.is(NodeKind.PatternTuple) {
        return true
    }
    if pattern.kind.is(NodeKind.PatternAt) {
        return try column_pattern_heads(context, body, child(parsed, pattern, 1u32), ety, mut heads)
    }
    if pattern.kind.is(NodeKind.PatternOr) {
        var irrefutable = false
        for position in pattern.children.begin..pattern.children.end {
            let alternative = parsed.children[position as usize]
            let whole = try column_pattern_heads(context, body, alternative, ety, mut heads)
            if whole { irrefutable = true }
        }
        return irrefutable
    }
    if tuple_column_is_bool(ety) {
        let spelling = read bytes[pattern.span.begin as usize..pattern.span.end as usize]
        if spelling == b"true" { let _ = heads.insert(1usize) }
        else if spelling == b"false" { let _ = heads.insert(0usize) }
        return false
    }
    if tuple_column_is_optional(context, ety) {
        if pattern.kind.is(NodeKind.None) {
            let _ = heads.insert(0usize)
        } else if pattern.kind.is(NodeKind.PatternVariant) && pattern.children.end > pattern.children.begin {
            let tag = node(parsed, child(parsed, pattern, 0u32)).span
            let tag_spelling = read bytes[tag.begin as usize..tag.end as usize]
            if tag_spelling == b"none" { let _ = heads.insert(0usize) }
            else if tag_spelling == b"present" { let _ = heads.insert(1usize) }
        }
        return false
    }
    if let present(owner) = tuple_column_enum(context, ety), let present(fact) = checked_fact(body, id) {
        if let present(Binding.PayloadPattern(ordinal, _)) = fact.binding {
            let _ = heads.insert(ordinal)
        } else if let present(Binding.PatternVariant(bits)) = fact.binding {
            let variants = read context.declarations[owner.module_index].enumerations[owner.index].variants
            for ordinal in 0usize..variants.len() {
                if variants[ordinal].discriminant_bits == bits {
                    let _ = heads.insert(ordinal)
                    break
                }
            }
        }
    }
    false
}

internal fn check_match<region r>(read context: Context<region r>, mut body: Body, id: NodeId, item: SyntaxNode,
    reachable: bool, byte_view: bool, expected: ValueType?): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let scrutinee = child(parsed, item, 0u32)
    let source = node(parsed, scrutinee)
    let bytes = context.source.bytes.as_slice()
    var taking = false
    var mutating = false
    if let present(token) = item.operation {
        let access = parsed.tokens[token as usize].span
        let op_sp = read bytes[access.begin as usize..access.end as usize]
        if op_sp == b"take" { taking = true }
        else if op_sp == b"mut" { mutating = true }
        else { throw unsupported(access) }
    }
    if !taking && !mutating, let present((storage, payload)) = try optional_cell_match(context, body, scrutinee) {
        let source = if let CellSource.Parameter(index) = storage { present(index) } else { none }
        let returning = if let present(tail) = body.cell_return_match { tail.index == id.index } else { false }
        if returning && !body.required_constant &&
            context.owner.index < context.declarations[context.owner.module_index].functions.len() &&
            source != context.declarations[context.owner.module_index].functions[context.owner.index].result_source {
            throw CheckError(CheckPhase.Region, item.span, "returned cell payload must come from the declared input source")
        }
        body.record(scrutinee, Fact(none, present(Binding.ReadOptionalCell(storage, payload)), none))
        return try check_tagged_match(context, mut body, item, context.types.store.place(Pointee.Product(payload), PointerAccess.Read), none, reachable, byte_view,
            expected, source, returning)
    }
    let explicit_read = source.kind.is(NodeKind.Unary) && {
        let access = try operator_span(parsed, source)
        read bytes[access.begin as usize..access.end as usize] == b"read"
    }
    if !taking && source.kind.is(NodeKind.Tuple) {
        var elem_types = List<ValueType>()
        for ti in source.children.begin..source.children.end {
            let tv = try expression(context, mut body, parsed.children[ti as usize], reachable, false, false, none, false, false, true)
            let present(t) = tv else { return none }
            elem_types.push(t)
        }
        return try check_tuple_arms(context, mut body, item, elem_types, reachable, byte_view, expected, false)
    }
    let enclosing_capture = body.scoped_slice_capture
    body.scoped_slice_capture = if source.kind.is(NodeKind.Capture) {
        present(ungroup(parsed, child(parsed, source, 0u32)))
    } else { none }
    let input = if taking {
        let value = try take_owned_place(context, mut body, scrutinee, scrutinee, reachable, true)
        if value.is_present() { value } else { try expression(context, mut body, scrutinee, reachable) }
    } else if mutating {
        if let present(place) = try checked_place(context, mut body, scrutinee) {
            try loan_place(mut body, place, id, scrutinee, source.span, reachable, LoanMode.Exclusive)
        }
        try expression(context, mut body, scrutinee, reachable, false, false, none, false, false, true)
    } else if explicit_read {
        let operand = child(parsed, source, 0u32)
        if let present(place) = try checked_place(context, mut body, operand, true) {
            if let present(ValueType.Optional(payload)) = place.target.scalar {
                let op_node = node(parsed, ungroup(parsed, operand))
                let read_opt_bind = if op_node.kind.is(NodeKind.Field),
                    let nylon_types.CopyPayload.Product(_) = payload,
                    let Binding.Project(_, member) | Binding.ProjectPlace(_, member) | Binding.LoadField(_, member) = place.target.binding {
                    present(Binding.OptionalFieldCell(member, child(parsed, op_node, 0u32), operand))
                } else { none }
                body.record(scrutinee, Fact(place.target.scalar, read_opt_bind, none))
                place.target.scalar
            } else if let present(ValueType.Outcome(_)) = place.target.scalar {
                body.record(scrutinee, Fact(place.target.scalar, none, none))
                place.target.scalar
            } else if let present(ValueType.Store(tid)) = place.target.scalar,
                context.types.store.is_optional(tid) || context.types.store.is_outcome(tid) {
                body.record(scrutinee, Fact(place.target.scalar, none, none))
                place.target.scalar
            } else if let present(ValueType.Store(tid)) = place.target.scalar,
                context.types.store.is_sum(tid), store_enum_id(context, tid).is_none() {
                body.record(scrutinee, Fact(place.target.scalar, present(Binding.ReadMatchPlace(operand)), none))
                place.target.scalar
            } else {
                let owner = try pattern_enum_in_context(context, place.target.scalar, source.span)
                let definition = read context.declarations[owner.module_index].enumerations[owner.index]
                if definition.copyable && !definition.has_payloads { throw unsupported(source.span) }
                body.record(scrutinee, Fact(place.target.scalar, present(Binding.ReadMatchPlace(operand)), none))
                place.target.scalar
            }
        } else {
            let v = try expression(context, mut body, operand, reachable, false, false, none, false, false, true)
            body.record(scrutinee, Fact(v, none, none))
            v
        }
    } else { try expression(context, mut body, scrutinee, reachable, false, false, none, false, false, true) }
    body.scoped_slice_capture = enclosing_capture
    // A copyable tuple-typed scrutinee matches componentwise, as a literal `match (a, b)` does.
    if !taking && !mutating && !explicit_read, let present(ValueType.Product(tuple)) = input,
        !value_is_owned(context, input) {
        let header = read context.declarations[tuple.module_index].products[tuple.index]
        if header.members.kind.is(NodeKind.TypeTuple) || header.members.kind.is(NodeKind.Tuple) {
            let layout = read context.layouts[tuple.module_index][tuple.index]
            var elem_types = List<ValueType>()
            for index in 0usize..layout.fields.len() {
                elem_types.push(store_value_type(context, layout.fields[index].field_type.id()))
            }
            return try check_tuple_arms(context, mut body, item, elem_types, reachable, byte_view, expected, true)
        }
    }
    if let present(ValueType.Optional(payload)) = input {
        let as_view_call = source.kind.is(NodeKind.Call) && {
            let c = node(parsed, child(parsed, source, 0u32))
            c.kind.is(NodeKind.Field) && {
                let m = node(parsed, child(parsed, c, 1u32)).span
                let sp = read bytes[m.begin as usize..m.end as usize]
                sp == b"as_view" || sp == b"as_mut"
            }
        }
        let is_read_unary = source.kind.is(NodeKind.Unary) && {
            let op = source.span
            op.end - op.begin >= 4u32 && read bytes[op.begin as usize..(op.begin as usize + 4usize)] == b"read"
        }
        let owned = value_is_owned(context, input) && !as_view_call && !is_read_unary
        let read_payload = !taking && !mutating && owned
        let res = try check_tagged_match(context, mut body, item, context.types.store.copy_value_type(payload), none, reachable, byte_view, expected,
            none, false, input, read_payload, mutating)
        return res
    }
    if let present(ValueType.Store(tid)) = input {
        let (inner_tid, _, _) = store_unwrap_view(context, tid)
        if let present(payload_tid) = context.types.store.optional_payload(inner_tid) {
            let as_view_call = source.kind.is(NodeKind.Call) && {
                let c = node(parsed, child(parsed, source, 0u32))
                c.kind.is(NodeKind.Field) && {
                    let m = node(parsed, child(parsed, c, 1u32)).span
                    let sp = read bytes[m.begin as usize..m.end as usize]
                    sp == b"as_view" || sp == b"as_mut"
                }
            }
            let is_read_unary = source.kind.is(NodeKind.Unary) && {
                let op = source.span
                op.end - op.begin >= 4u32 && read bytes[op.begin as usize..(op.begin as usize + 4usize)] == b"read"
            }
            let owned = value_is_owned(context, input) && !as_view_call && !is_read_unary
            let read_payload = !taking && !mutating && owned
            let res = try check_tagged_match(context, mut body, item, store_to_data_type(context, payload_tid), none,
                reachable, byte_view, expected, none, false, input, read_payload, mutating)
            return res
        }
        if let present((ok_tid, err_tid)) = context.types.store.outcome_parts(inner_tid) {
            let is_read_unary = source.kind.is(NodeKind.Unary) && {
                let op = source.span
                op.end - op.begin >= 4u32 && read bytes[op.begin as usize..(op.begin as usize + 4usize)] == b"read"
            }
            let owned = value_is_owned(context, input) && !source.kind.is(NodeKind.Capture) && !is_read_unary
            let res = try check_tagged_match(context, mut body, item, store_to_data_type(context, ok_tid),
                present(store_to_data_type(context, err_tid)), reachable, byte_view, expected, none, false, input, !taking && !mutating && owned, mutating)
            return res
        }
        if let present(elems) = store_tuple_components(context, inner_tid) {
            var result: ValueType? = none
            for position in (item.children.begin + 1u32)..item.children.end {
                let arm = node(parsed, parsed.children[position as usize])
                let arm_count = arm.children.end - arm.children.begin
                if arm_count != 2u32 && arm_count != 3u32 { throw unsupported(arm.span) }
                let scope = body.shadows.len()
                let pat_id = child(parsed, arm, 0u32)
                let pat = node(parsed, pat_id)
                if pat.kind.is(NodeKind.PatternTuple) {
                    try bind_store_tuple_pattern(context, mut body, pat_id, inner_tid, elems.as_slice(), true)
                } else {
                    let _ = try check_subpattern(context, mut body, pat_id, store_value_type(context, inner_tid), taking, true)
                }
                if arm_count == 3u32 {
                    let raw_guard = child(parsed, arm, 1u32)
                    let guard_expr = if node(parsed, raw_guard).kind.is(NodeKind.Guard) {
                        child(parsed, node(parsed, raw_guard), 0u32)
                    } else { raw_guard }
                    let guard_val = try expression(context, mut body, guard_expr, reachable)
                    try require_value_type(context, mut body, guard_val, ValueType.Concrete(Scalar.Bool), node(parsed, guard_expr).span)
                }
                let branch = child(parsed, arm, arm_count - 1u32)
                let arm_expected = if expected.is_present() { expected }
                    else if tuple_has_placeholder(context, result) { none }
                    else { result }
                let skip_none = arm_expected.is_none() && node(parsed, branch).kind.is(NodeKind.None)
                if !skip_none {
                    let value = try match_branch(context, mut body, branch, reachable, byte_view, arm_expected)
                    result = try join_branch_values(context, mut body, result, value, node(parsed, branch).span)
                }
                body.restore_scope(scope)
            }
            if let present(final_val) = result {
                for position in (item.children.begin + 1u32)..item.children.end {
                    let arm = node(parsed, parsed.children[position as usize])
                    let ac = arm.children.end - arm.children.begin
                    if ac >= 2u32 {
                        rewrite_branch_result(context, mut body, child(parsed, arm, ac - 1u32), final_val)
                    }
                }
            }
            return result
        }
    }
    if let present(ValueType.ByteSlicePointer(_)) = input {
        let res = try check_tagged_match(context, mut body, item, context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic(), none, reachable, byte_view, expected, none, false, input)
        return res
    }
    if let present(ValueType.Outcome(outcome)) = input {
        let is_read_unary = source.kind.is(NodeKind.Unary) && {
            let op = source.span
            op.end - op.begin >= 4u32 && read bytes[op.begin as usize..(op.begin as usize + 4usize)] == b"read"
        }
        let owned = value_is_owned(context, input) && !source.kind.is(NodeKind.Capture) && !is_read_unary
        let never_failure = if source.kind.is(NodeKind.Capture) {
            let operand = ungroup(parsed, child(parsed, source, 0u32))
            if let present(fact) = checked_fact(body, operand), let present(Binding.CaptureCall(target, _, _)) = fact.binding,
                let present(error) = context.declarations[target.module_index].functions[target.index].error { error.is_scalar(Scalar.Never) } else { false }
        } else { false }
        let res = try check_tagged_match(context, mut body, item, context.types.store.effect_value_type(outcome.ok), present(context.types.store.effect_value_type(outcome.err)),
            reachable, byte_view, expected, none, false, input, !taking && !mutating && owned, mutating, never_failure)
        if let EffectPayload.BorrowedBytes = outcome.ok, let present(value) = res, value.slice().is_present() {
            throw CheckError(CheckPhase.Region, item.span, "captured receiver slice cannot escape its match")
        }
        return res
    }
    let scalar_scrutinee: Scalar? = match input {
        present(ValueType.Concrete(sc)) =>
            if sc.integer_width() != 0u32 || sc.is(Scalar.Char) || sc.is(Scalar.Bool) { present(sc) } else { none },
        present(ValueType.Integer(int_ty)) => {
            let iv = ValueType.Integer(int_ty)
            let sc = body.integers.known(iv).or(Scalar.I32)
            try require_type(context.types.store, mut body, present(iv), ValueType.Concrete(sc), node(parsed, scrutinee).span)
            present(sc)
        },
        present(ValueType.Store(tid)) => {
            if let present(sc) = store_scalar(tid),
                sc.integer_width() != 0u32 || sc.is(Scalar.Char) || sc.is(Scalar.Bool) { present(sc) } else { none }
        },
        _ => none
    }
    if let present(sc) = scalar_scrutinee {
        var ranges = List<ScalarInterval>()
        if sc.is(Scalar.Char) { ranges.push(ScalarInterval(0xd800u128, 0xdfffu128)) }
        var result: ValueType? = none
        for position in (item.children.begin + 1u32)..item.children.end {
            let arm = node(parsed, parsed.children[position as usize])
            let arm_count = arm.children.end - arm.children.begin
            if arm_count != 2u32 && arm_count != 3u32 { throw unsupported(arm.span) }
            let scope = body.shadows.len()
            let pattern_id = child(parsed, arm, 0u32)
            try check_scalar_pattern(context, mut body, pattern_id, sc, true)
            // Guarded arms must be reachable but cannot establish coverage.
            var saved = List<ScalarInterval>()
            if arm_count == 3u32 {
                for entry in ranges.as_slice() { saved.push(entry) }
            }
            var redundant = List<Span>()
            if !(try cover_pattern(context, body, pattern_id, sc, mut ranges, mut redundant)) {
                throw CheckError(CheckPhase.Type, arm.span, "unreachable match arm")
            }
            if !redundant.is_empty() {
                throw CheckError(CheckPhase.Type, redundant[0usize], "unreachable or-pattern alternative")
            }
            if arm_count == 3u32 { ranges = take saved }
            if arm_count == 3u32 {
                let raw_guard = child(parsed, arm, 1u32)
                let guard_expr = if node(parsed, raw_guard).kind.is(NodeKind.Guard) {
                    child(parsed, node(parsed, raw_guard), 0u32)
                } else { raw_guard }
                let guard_val = try expression(context, mut body, guard_expr, reachable)
                try require_value_type(context, mut body, guard_val, ValueType.Concrete(Scalar.Bool), node(parsed, guard_expr).span)
            }
            let branch = child(parsed, arm, arm_count - 1u32)
            let arm_expected = if expected.is_present() { expected }
                else if tuple_has_placeholder(context, result) { none }
                else { result }
            let skip_none = arm_expected.is_none() && node(parsed, branch).kind.is(NodeKind.None)
            if !skip_none {
                let value = try match_branch(context, mut body, branch, reachable, byte_view, arm_expected)
                result = try join_branch_values(context, mut body, result, value, node(parsed, branch).span)
            }
            body.restore_scope(scope)
        }
        if ranges.len() != 1usize || ranges[0usize].low != 0u128 || ranges[0usize].high != domain_max(sc) {
            throw CheckError(CheckPhase.Type, item.span, "non-exhaustive match")
        }
        if let present(final_val) = result {
            for position in (item.children.begin + 1u32)..item.children.end {
                let arm = node(parsed, parsed.children[position as usize])
                let ac = arm.children.end - arm.children.begin
                if ac >= 2u32 {
                    rewrite_branch_result(context, mut body, child(parsed, arm, ac - 1u32), final_val)
                }
            }
        }
        return result
    }
    if let present(arr_ty) = input, is_store_array_or_slice(context, arr_ty) {
        var result: ValueType? = none
        var exhaustive = false
        for position in (item.children.begin + 1u32)..item.children.end {
            let arm = node(parsed, parsed.children[position as usize])
            let arm_count = arm.children.end - arm.children.begin
            if arm_count != 2u32 && arm_count != 3u32 { throw unsupported(arm.span) }
            let scope = body.shadows.len()
            let pat_id = child(parsed, arm, 0u32)
            let irref = try check_subpattern(context, mut body, pat_id, arr_ty, taking, true, mutating)
            if irref && arm_count == 2u32 { exhaustive = true }
            if arm_count == 3u32 {
                let raw_guard = child(parsed, arm, 1u32)
                let guard_expr = if node(parsed, raw_guard).kind.is(NodeKind.Guard) {
                    child(parsed, node(parsed, raw_guard), 0u32)
                } else { raw_guard }
                let guard_val = try expression(context, mut body, guard_expr, reachable)
                try require_value_type(context, mut body, guard_val, ValueType.Concrete(Scalar.Bool), node(parsed, guard_expr).span)
            }
            let branch = child(parsed, arm, arm_count - 1u32)
            let arm_expected = if expected.is_present() { expected }
                else if tuple_has_placeholder(context, result) { none }
                else { result }
            let skip_none = arm_expected.is_none() && node(parsed, branch).kind.is(NodeKind.None)
            if !skip_none {
                let value = try match_branch(context, mut body, branch, reachable, byte_view, arm_expected)
                result = try join_branch_values(context, mut body, result, value, node(parsed, branch).span)
            }
            body.restore_scope(scope)
        }
        if !exhaustive {
            throw CheckError(CheckPhase.Type, item.span, "non-exhaustive match")
        }
        if let present(final_val) = result {
            for position in (item.children.begin + 1u32)..item.children.end {
                let arm = node(parsed, parsed.children[position as usize])
                let ac = arm.children.end - arm.children.begin
                if ac >= 2u32 {
                    rewrite_branch_result(context, mut body, child(parsed, arm, ac - 1u32), final_val)
                }
            }
        }
        return result
    }
    if let present(ValueType.Store(tid)) = input, store_enum_id(context, tid).is_none() {
        let (inner_tid, _, _) = store_unwrap_view(context, tid)
        if context.types.store.is_sum(inner_tid) {
            let read_payload = explicit_read || (!taking && !mutating && value_is_owned(context, input))
            var remaining = context.types.store.product(inner_tid).variants.len()
            var cover = Set<usize>()
            var result: ValueType? = none
            for position in (item.children.begin + 1u32)..item.children.end {
                let arm = node(parsed, parsed.children[position as usize])
                let arm_count = arm.children.end - arm.children.begin
                if arm_count != 2u32 && arm_count != 3u32 { throw unsupported(arm.span) }
                let scope = body.shadows.len()
                let pat_id = child(parsed, arm, 0u32)
                let pat = node(parsed, pat_id)
                let is_or = pat.kind.is(NodeKind.PatternOr)
                let count = if is_or { pat.children.end - pat.children.begin } else { 1u32 }
                for idx in 0u32..count {
                    let sub_id = if is_or { child(parsed, pat, idx) } else { pat_id }
                    let variant = try check_store_sum_pattern(context, mut body, sub_id, inner_tid, true, read_payload, idx == 0u32, mutating)
                    if arm_count == 2u32 {
                        if let present(ordinal) = variant {
                            if cover.insert(ordinal) && remaining > 0usize { remaining -= 1usize }
                        } else {
                            remaining = 0usize
                        }
                    }
                }
                if arm_count == 3u32 {
                    let raw_guard = child(parsed, arm, 1u32)
                    let guard_expr = if node(parsed, raw_guard).kind.is(NodeKind.Guard) {
                        child(parsed, node(parsed, raw_guard), 0u32)
                    } else { raw_guard }
                    let guard_val = try expression(context, mut body, guard_expr, reachable)
                    try require_value_type(context, mut body, guard_val, ValueType.Concrete(Scalar.Bool), node(parsed, guard_expr).span)
                }
                let branch = child(parsed, arm, arm_count - 1u32)
                let arm_expected = if expected.is_present() { expected }
                    else if tuple_has_placeholder(context, result) { none }
                    else { result }
                let skip_none = arm_expected.is_none() && node(parsed, branch).kind.is(NodeKind.None)
                if !skip_none {
                    let value = try match_branch(context, mut body, branch, reachable, byte_view, arm_expected)
                    result = try join_branch_values(context, mut body, result, value, node(parsed, branch).span)
                }
                body.restore_scope(scope)
            }
            if remaining != 0usize {
                throw CheckError(CheckPhase.Type, item.span, "non-exhaustive match")
            }
            if let present(final_val) = result {
                for position in (item.children.begin + 1u32)..item.children.end {
                    let arm = node(parsed, parsed.children[position as usize])
                    let ac = arm.children.end - arm.children.begin
                    if ac >= 2u32 {
                        rewrite_branch_result(context, mut body, child(parsed, arm, ac - 1u32), final_val)
                    }
                }
            }
            return result
        }
    }
    let owner = try pattern_enum_in_context(context, input, node(parsed, scrutinee).span)
    let read_payload = explicit_read || (!taking && !mutating && value_is_owned(context, input))
    var remaining = context.declarations[owner.module_index].enumerations[owner.index].variants.len()
    var cover = Set<usize>()
    var nested_counts = Map<usize, usize>()
    var result: ValueType? = none
    for position in (item.children.begin + 1u32)..item.children.end {
        let arm = node(parsed, parsed.children[position as usize])
        let arm_count = arm.children.end - arm.children.begin
        if arm_count != 2u32 && arm_count != 3u32 {
            throw unsupported(node(parsed, child(parsed, arm, 1u32)).span)
        }
        let pattern = child(parsed, arm, 0u32)
        let alternatives = node(parsed, pattern)
        let is_or = alternatives.kind.is(NodeKind.PatternOr)
        let count = if is_or { alternatives.children.end - alternatives.children.begin } else { 1u32 }
        let before = remaining
        let scope = body.shadows.len()
        let first_local_begin = body.local_count
        var first_local_end = body.local_count
        var redundant: Span? = none
        var any_nested = false
        for index in 0u32..count {
            let id = if is_or { child(parsed, alternatives, index) } else { pattern }
            let alt_nested = arm_count == 3u32 || {
                let pnode = node(parsed, id)
                var found = false
                let check_node = if pnode.kind.is(NodeKind.PatternAt) {
                    node(parsed, child(parsed, pnode, 1u32))
                } else { pnode }
                if check_node.kind.is(NodeKind.PatternVariant) {
                    for pi in check_node.children.begin..check_node.children.end {
                        let pn = node(parsed, parsed.children[pi as usize])
                        if pn.kind.is(NodeKind.PatternVariant) || pn.kind.is(NodeKind.PatternLiteral) ||
                            pn.kind.is(NodeKind.PatternRange) || pn.kind.is(NodeKind.PatternAt) || pn.kind.is(NodeKind.PatternArray) ||
                            pn.kind.is(NodeKind.Boolean) || pn.kind.is(NodeKind.Integer) || pn.kind.is(NodeKind.Character) ||
                            pn.kind.is(NodeKind.Byte) || pn.kind.is(NodeKind.PatternTuple) || pn.kind.is(NodeKind.PatternOr) {
                            found = true
                            break
                        }
                    }
                }
                found
            }
            if alt_nested { any_nested = true }
            let id_span = node(parsed, id).span
            let variant = try pattern_variant(context, mut body, id, owner, true, read_payload, index == 0u32, mutating)
            if is_or {
                if index == 0u32 {
                    first_local_end = body.local_count
                } else {
                    var seen = Set<usize>()
                    var stack = List<NodeId>()
                    stack.push(id)
                    while let present(cur_id) = stack.pop() {
                        let cur = node(parsed, cur_id)
                        if cur.kind.is(NodeKind.Name) {
                            let idx = cur_id.index as usize
                            if idx >= body.first && idx - body.first < body.expressions.len(),
                                let present(f) = body.expressions[idx - body.first] {
                                if let present(Binding.Local(s)) = f.binding, s >= first_local_begin && s < first_local_end {
                                    let _ = seen.insert(s)
                                } else {
                                    throw CheckError(CheckPhase.Type, alternatives.span, "or-pattern alternatives must bind identical names")
                                }
                            }
                        } else {
                            for ci in cur.children.begin..cur.children.end {
                                let child_id = parsed.children[ci as usize]
                                stack.push(child_id)
                            }
                        }
                    }
                    if seen.len() != first_local_end - first_local_begin {
                        throw CheckError(CheckPhase.Type, alternatives.span, "or-pattern alternatives must bind identical names")
                    }
                }
            }
            if !alt_nested {
                let useful = remaining != 0usize && (if let present(ordinal) = variant { cover.insert(ordinal) } else { true })
                if useful {
                    remaining = if variant.is_present() { remaining - 1usize } else { 0usize }
                } else if redundant.is_none() { redundant = present(id_span) }
            } else if let present(ordinal) = variant {
                let prev = if let present(c) = nested_counts.get(ordinal) { *c } else { 0usize }
                let _ = nested_counts.insert(ordinal, prev + 1usize)
            }
        }
        if !any_nested && before == remaining {
            throw CheckError(CheckPhase.Type, arm.span, "unreachable match arm")
        }
        if !any_nested, let present(span) = redundant {
            throw CheckError(CheckPhase.Type, span, "unreachable or-pattern alternative")
        }
        if arm_count == 3u32 {
            let raw_guard = child(parsed, arm, 1u32)
            let guard_expr = if node(parsed, raw_guard).kind.is(NodeKind.Guard) {
                child(parsed, node(parsed, raw_guard), 0u32)
            } else { raw_guard }
            let guard_val = try expression(context, mut body, guard_expr, reachable)
            try require_value_type(context, mut body, guard_val, ValueType.Concrete(Scalar.Bool), node(parsed, guard_expr).span)
        }
        let branch = child(parsed, arm, arm_count - 1u32)
        let arm_expected = if expected.is_present() { expected }
            else if tuple_has_placeholder(context, result) { none }
            else { result }
        let skip_none = arm_expected.is_none() && node(parsed, branch).kind.is(NodeKind.None)
        if !skip_none {
            let value = try match_branch(context, mut body, branch, reachable, byte_view, arm_expected)
            if read_payload, let present(ValueType.ReadProduct(_)) = value,
                let present(wanted) = expected, value_is_owned(context, present(wanted)) {
                if let present(binding) = escaping_arm_binding(context, arm, branch) {
                    let bytes = context.source.bytes.as_slice()
                    throw borrowed_payload_move(mut body, binding, read bytes[binding.span.begin as usize..binding.span.end as usize])
                }
                throw CheckError(CheckPhase.Ownership, node(parsed, branch).span,
                    "a readonly match payload cannot escape its arm")
            }
            result = try join_branch_values(context, mut body, result, value, node(parsed, branch).span)
        }
        body.restore_scope(scope)
    }
    if remaining != 0usize {
        for ord in 0usize..context.declarations[owner.module_index].enumerations[owner.index].variants.len() {
            if !cover.contains(ord), let present(cnt) = nested_counts.get(ord), *cnt >= 2usize {
                if remaining > 0usize { remaining -= 1usize }
            }
        }
    }
    if remaining != 0usize {
        throw CheckError(CheckPhase.Type, item.span, "non-exhaustive match")
    }
    if let present(final_val) = result {
        for position in (item.children.begin + 1u32)..item.children.end {
            let arm = node(parsed, parsed.children[position as usize])
            let arm_count = arm.children.end - arm.children.begin
            if arm_count >= 2u32 {
                rewrite_branch_result(context, mut body, child(parsed, arm, arm_count - 1u32), final_val)
            }
        }
    }
    result
}

// `[u8] from static` fields: the only slice fields tuple components merge.
fn static_bytes_field(read store: nylon_types.TypeStore, field: FieldType): bool {
    if let present((Pointee.Scalar(Scalar.U8), SliceBacking.Static)) = store.field_slice_of(field) { true } else { false }
}
