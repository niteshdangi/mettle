import alloc.hash_map.{ Set }
import alloc.vec.List
import nylon_syntax.{ Kind, NodeId, NodeKind, Parsed, SyntaxNode }
import nylon_types.{ DataType, EnumId, PointerAccess, ProductId, SliceBacking, SliceElement, TypeId }
import super.super.super.{ Binding, Body, CheckError, CheckPhase, CheckReason, Context, Fact, Local, ValueType, child, enumeration, macro_reference_scope, module_path_target, name, node, owned_product_value, unsupported_reason }
import super.super.store_support.{ store_enum_id, store_enum_variant, store_product_id, store_scalar, store_to_data_type, store_tuple_components, store_value_type, value_is_owned }
import super.arm_bindings.{ enum_type }
import super.exhaustiveness.{ check_array_pattern, check_scalar_pattern, check_subpattern }
import super.match_checks.{ static_bytes_field }
import super.variant_matching.{ bind_variant_payload, optional_pattern }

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
    if !item.kind.is(NodeKind.PatternVariant) { throw unsupported_reason(item.span, CheckReason.UnsupportedPatternShape) }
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
    let present(member) = path.pop() else { throw unsupported_reason(item.span, CheckReason.UnsupportedPatternShape) }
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
    if !pattern.kind.is(NodeKind.PatternTuple) { throw unsupported_reason(pattern.span, CheckReason.UnsupportedPatternShape) }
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
    if !item.kind.is(NodeKind.PatternVariant) && !item.kind.is(NodeKind.PatternProduct) { throw unsupported_reason(item.span, CheckReason.UnsupportedPatternShape) }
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
            throw unsupported_reason(component.span, CheckReason.UnsupportedPatternScope)
        }
        path.push(component)
        position += 1u32
    }
    let present(member) = path.pop() else { throw unsupported_reason(item.span, CheckReason.UnsupportedPatternShape) }
    let present(identifier) = path.pop() else { throw unsupported_reason(item.span, CheckReason.UnsupportedPatternShape) }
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
        let field_names = read variant.field_names
        var bound = Set<List<u8>>()
        var ppos = position
        while ppos < item.children.end {
            let fchild_id = parsed.children[ppos as usize]
            let fchild = node(parsed, fchild_id)
            ppos += 1u32
            if fchild.kind.is(NodeKind.PatternRest) { continue }
            if !fchild.kind.is(NodeKind.PatternField) { throw unsupported_reason(fchild.span, CheckReason.UnsupportedPatternShape) }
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
            let value = if read_payload && !context.types.store.is_copy(ty.id()),
                let present(product) = store_product_id(context, ty.id()) {
                ValueType.ReadProduct(product)
            } else { ValueType.from_data(context.types.store, ty) }
            let has_sub = fchild.children.end - fchild.children.begin == 2u32
            let sub_id = if has_sub { child(parsed, fchild, 1u32) } else { fname_id }
            let sub_node = node(parsed, sub_id)
            if sub_node.kind.is(NodeKind.PatternWildcard) {
                body.record(fchild_id, Fact(present(value), present(Binding.PatternField(fi)), none))
                continue
            }
            if !sub_node.kind.is(NodeKind.Name) {
                let _ = try check_subpattern(context, mut body, sub_id, value, bind_payload && !read_payload, register_bindings, writable)
                body.record(fchild_id, Fact(present(value), present(Binding.PatternField(fi)), none))
                continue
            }
            let spelling_b = try name(bytes, parsed, sub_node)
            if !bound.insert(spelling_b.as_slice().to_vec()) {
                throw CheckError(CheckPhase.Name, sub_node.span, "duplicate pattern binding")
            }
            let slot = if register_bindings {
                let b = Binding.Local(body.local_count)
                body.local_count += 1usize
                body.bind_local(take spelling_b, Local(present(value), b, writable))
                if writable { let _ = body.addressed_locals.insert(body.local_count - 1usize) }
                if read_payload, let ValueType.Enumeration(nested) = value,
                    !context.declarations[nested.module_index].enumerations[nested.index].copyable {
                    let _ = body.read_enum_bindings.insert(body.local_count - 1usize)
                }
                b
            } else {
                let present(existing) = context.resolve(body, spelling_b) else {
                    throw CheckError(CheckPhase.Name, sub_node.span, "or-pattern alternatives must bind identical names")
                }
                existing.binding
            }
            body.record(sub_id, Fact(present(value), present(slot), none))
            body.record(fchild_id, Fact(present(value), present(Binding.PatternField(fi)), none))
        }
        body.record(id, Fact(present(ValueType.Enumeration(owner)), present(Binding.PayloadPattern(ordinal, position)), none))
        return present(ordinal)
    }
    if fields.len() != (item.children.end - position) as usize {
        if fields.is_empty() { throw CheckError(CheckPhase.Type, item.span, "fieldless enum pattern cannot have payloads") }
        throw CheckError(CheckPhase.Type, item.span, "pattern payload count does not match variant")
    }
    let binding = if fields.is_empty() && !read_payload && enumeration.copyable && !writable { Binding.PatternVariant(variant.discriminant_bits) } else {
        if !fields.is_empty() && !bind_payload && !read_payload { throw unsupported_reason(item.span, CheckReason.UnsupportedPatternPayload) }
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
                let present(vt) = value else { throw unsupported_reason(subpattern.span, CheckReason.UnsupportedPatternType) }
                let _ = try check_array_pattern(context, mut body, child_id, vt, bind_payload && !read_payload, register_bindings)
                none
            } else if subpattern.kind.is(NodeKind.PatternAt) {
                let present(vt) = value else { throw unsupported_reason(subpattern.span, CheckReason.UnsupportedPatternType) }
                let _ = try check_subpattern(context, mut body, child_id, vt, bind_payload && !read_payload, register_bindings)
                none
            } else if subpattern.kind.is(NodeKind.PatternVariant) || subpattern.kind.is(NodeKind.PatternProduct) {
                if let present(opt_payload) = context.types.store.optional_payload_of(ty) {
                    let sub_arity = subpattern.children.end - subpattern.children.begin
                    if sub_arity == 0u32 { throw unsupported_reason(subpattern.span, CheckReason.UnsupportedPatternShape) }
                    let sub_tag = node(parsed, child(parsed, subpattern, 0u32)).span
                    let sub_alt = try optional_pattern(read bytes[sub_tag.begin as usize..sub_tag.end as usize], sub_arity, subpattern.span)
                    if !sub_alt {
                        let _ = try bind_variant_payload(context, mut body, subpattern, context.types.store.copy_value_type(opt_payload), true, writable, register_bindings, read_payload)
                    }
                } else if let present(outcome) = context.types.store.outcome_of(ty) {
                    let sub_arity = subpattern.children.end - subpattern.children.begin
                    if sub_arity != 2u32 { throw unsupported_reason(subpattern.span, CheckReason.InvalidOutcomePattern) }
                    let sub_tag = node(parsed, child(parsed, subpattern, 0u32)).span
                    let spelling = read bytes[sub_tag.begin as usize..sub_tag.end as usize]
                    if spelling != b"success" && spelling != b"failure" { throw unsupported_reason(subpattern.span, CheckReason.InvalidOutcomePattern) }
                    let branch_payload = if spelling == b"failure" { outcome.err } else { outcome.ok }
                    let _ = try bind_variant_payload(context, mut body, subpattern, context.types.store.effect_value_type(branch_payload), true, writable, register_bindings, read_payload)
                } else if let DataType.Store(tid) = ty {
                    if let present(nested) = store_enum_id(context, tid) {
                        let _ = try pattern_variant(context, mut body, child_id, nested, bind_payload, read_payload, register_bindings, writable)
                    } else if let present(opt_tid) = context.types.store.optional_payload(tid) {
                        let sub_arity = subpattern.children.end - subpattern.children.begin
                        if sub_arity == 0u32 { throw unsupported_reason(subpattern.span, CheckReason.UnsupportedPatternShape) }
                        let sub_tag = node(parsed, child(parsed, subpattern, 0u32)).span
                        let sub_alt = try optional_pattern(read bytes[sub_tag.begin as usize..sub_tag.end as usize], sub_arity, subpattern.span)
                        if !sub_alt {
                            let _ = try bind_variant_payload(context, mut body, subpattern, store_to_data_type(context, opt_tid), true, writable, register_bindings, read_payload)
                        }
                    } else if let present((ok_tid, err_tid)) = context.types.store.outcome_parts(tid) {
                        let sub_arity = subpattern.children.end - subpattern.children.begin
                        if sub_arity != 2u32 { throw unsupported_reason(subpattern.span, CheckReason.InvalidOutcomePattern) }
                        let sub_tag = node(parsed, child(parsed, subpattern, 0u32)).span
                        let spelling = read bytes[sub_tag.begin as usize..sub_tag.end as usize]
                        if spelling != b"success" && spelling != b"failure" { throw unsupported_reason(subpattern.span, CheckReason.InvalidOutcomePattern) }
                        let branch_tid = if spelling == b"failure" { err_tid } else { ok_tid }
                        let _ = try bind_variant_payload(context, mut body, subpattern, store_to_data_type(context, branch_tid), true, writable, register_bindings, read_payload)
                    } else if context.types.store.is_sum(tid) {
                        let _ = try check_store_sum_pattern(context, mut body, child_id, tid, bind_payload, read_payload, register_bindings)
                    } else { throw unsupported_reason(subpattern.span, CheckReason.UnsupportedPatternType) }
                } else { throw unsupported_reason(subpattern.span, CheckReason.UnsupportedPatternType) }
                none
            } else if subpattern.kind.is(NodeKind.PatternOr) {
                if let DataType.Store(tid) = ty {
                    if let present(nested) = store_enum_id(context, tid) {
                        for oi in subpattern.children.begin..subpattern.children.end {
                            let _ = try pattern_variant(context, mut body, parsed.children[oi as usize], nested, bind_payload, read_payload, register_bindings && oi == subpattern.children.begin)
                        }
                    } else {
                        let present(vt) = value else { throw unsupported_reason(subpattern.span, CheckReason.UnsupportedPatternType) }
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
                    } else { throw unsupported_reason(subpattern.span, CheckReason.UnsupportedPatternType) }
                } else { throw unsupported_reason(subpattern.span, CheckReason.UnsupportedPatternType) }
                none
            } else if subpattern.kind.is(NodeKind.PatternLiteral) || subpattern.kind.is(NodeKind.Boolean) ||
                subpattern.kind.is(NodeKind.Integer) || subpattern.kind.is(NodeKind.Character) ||
                subpattern.kind.is(NodeKind.Byte) || subpattern.kind.is(NodeKind.Text) || subpattern.kind.is(NodeKind.Unary) {
                none
            } else {
                if !bind_payload || !subpattern.kind.is(NodeKind.Name) { throw unsupported_reason(subpattern.span, CheckReason.UnsupportedPatternBinding) }
                let spelling = try name(bytes, parsed, subpattern)
                if !bound.insert(spelling.as_slice().to_vec()) {
                    throw CheckError(CheckPhase.Name, subpattern.span, "duplicate enum payload binding")
                }
                if register_bindings {
                    let binding = Binding.Local(body.local_count)
                    body.local_count += 1usize
                    body.bind_local(take spelling, Local(value, binding, writable))
                    if writable { let _ = body.addressed_locals.insert(body.local_count - 1usize) }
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
                !subpattern.kind.is(NodeKind.PatternAt) && !subpattern.kind.is(NodeKind.PatternProduct) {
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
    if pattern.kind.is(NodeKind.PatternVariant) || pattern.kind.is(NodeKind.PatternProduct) || pattern.kind.is(NodeKind.PatternLiteral) ||
        pattern.kind.is(NodeKind.PatternRange) || pattern.kind.is(NodeKind.PatternArray) {
        entries.push((id, ty))
        return
    }
    if pattern.kind.is(NodeKind.PatternOr) {
        let tagged = if let ValueType.Enumeration(_) = ty { true }
            else if let ValueType.Store(tid) = ty { store_enum_id(context, tid).is_present() } else { false }
        if tagged {
            entries.push((id, ty))
            return
        }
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
    if !pattern.kind.is(NodeKind.PatternTuple) { throw unsupported_reason(pattern.span, CheckReason.UnsupportedPatternShape) }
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
        throw unsupported_reason(pattern.span, CheckReason.UnsupportedPatternType)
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
                _ => throw unsupported_reason(node(parsed, element).span, CheckReason.UnsupportedPatternType)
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
        } else { throw unsupported_reason(node(parsed, element).span, CheckReason.UnsupportedPatternType) }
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
        if pattern.kind.is(NodeKind.PatternOr) {
            let _ = try check_subpattern(context, mut body, element, ty, false, register_bindings)
            continue
        }
        if pattern.kind.is(NodeKind.PatternVariant) || pattern.kind.is(NodeKind.PatternProduct) {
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
            } else if let ValueType.Outcome(_) = ty {
                let _ = try check_subpattern(context, mut body, element, ty, false, register_bindings)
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
                let present(existing) = context.resolve(body, spelling) else { throw unsupported_reason(pattern.span, CheckReason.UnsupportedPatternBinding) }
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
