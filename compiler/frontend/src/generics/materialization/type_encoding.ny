import alloc.hash_map.Map
import alloc.vec.{ List }
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode }
import nylon_types.{ DataType, EnumId, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement, TypeId }
import nylon_types.store.records.AggregateKind
import nylon_types.TypeIdentity
import nylon_types.TypeStore
import super.super.super.types.type_resolution.{ TypeBindings, TypeWork, resolve_concrete_type }
import super.super.super.{ CheckError, CheckReason, Declarations, Enumeration, InherentOwner, NominalType, ProductApplications, ProductState, SourceModule, ValueType, child, name, node, primitive_scalar, source_file, unsupported_reason }
import super.super.super.types.nominal_types.{ annotation_nominal, signature_type }
import super.super.super.types.type_registry.{ TypeRegistry }
import super.super.applications.{ resolve_application_projection }
import super.super.super.declaration.declaration_syntax.{ thin_pointer_access }
import super.super.generic_bodies.body_helpers.{ generic_type_argument }
import super.super.super.resolution.intrinsics.operator_span
import super.application_flush.{ flush_new_applications, identity_to_data }

pub parent fn resolve_substituted_target_type(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, mut applications: ProductApplications,
    owner: usize, target: InherentOwner, read substitutions: Map<List<u8>, TypeIdentity>,
    annotation: SyntaxNode, read access: [u8], is_result: bool): DataType throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let module_mounts = read mounts[sources[owner].package_index]
    var ann = annotation
    while ann.kind.is(NodeKind.TypeGroup) { ann = node(parsed, child(parsed, ann, 0u32)) }
    if ann.kind.is(NodeKind.Block) { return DataType.from_scalar(Scalar.Unit) }
    if ann.kind.is(NodeKind.TypeName) && ann.children.end - ann.children.begin == 1u32 {
        let sp = try name(bytes, parsed, node(parsed, child(parsed, ann, 0u32)))
        if sp.as_slice() == b"Self" {
            let self_id = if let present(found) = substitutions.get(sp) { *found } else {
                match target {
                    InherentOwner.Product(product) => registry.store.identity_named(Pointee.Product(product)),
                    InherentOwner.Enumeration(enumeration) => registry.store.identity_named(Pointee.Enumeration(enumeration)),
                    _ => TypeIdentity.unknown()
                }
            }
            return try identity_to_data(mut registry.store, self_id, declarations, layouts, access, ann.span)
        }
        if let present(found) = substitutions.get(sp) {
            return try identity_to_data(mut registry.store, *found, declarations, layouts, access, ann.span)
        }
    }
    if ann.kind.is(NodeKind.TypeProjection) ||
        (ann.kind.is(NodeKind.TypeName) && ann.children.end - ann.children.begin == 2u32),
        let present(resolved) = resolve_application_projection(sources, mut declarations, mounts, libraries, mut registry,
            mut applications, owner, substitutions, ann, 0usize) {
        return resolved
    }
    if ann.kind.is(NodeKind.TypeOptional) {
        let inner = node(parsed, child(parsed, ann, 0u32))
        let res = try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry,
            mut applications, owner, target, substitutions, inner, b"", false)
        if let present(payload) = registry.store.copy_payload(res) {
            if let nylon_types.CopyPayload.ReadEnumeration(e) = payload,
                declarations[e.module_index].enumerations[e.index].copyable {
                return registry.store.optional_data(nylon_types.CopyPayload.Enumeration(e))
            }
            return registry.store.optional_data(payload)
        }
        return if let present((s, acc)) = registry.store.scalar_place(res) {
            if let PointerAccess.Mut = acc {
                registry.store.optional_data(nylon_types.CopyPayload.Store(res.id()))
            } else {
                registry.store.optional_data(nylon_types.CopyPayload.Scalar(s))
            }
        } else if let present((p, product_access)) = registry.store.product_place(res) {
            // `(mut V from self)?` keeps the exclusive place; only a shared one is a read payload.
            if let PointerAccess.Mut = product_access { registry.store.optional_data(nylon_types.CopyPayload.Store(res.id())) }
            else { registry.store.optional_data(nylon_types.CopyPayload.ReadProduct(p)) }
        } else if let present((e, place_access)) = registry.store.enumeration_place(res), let PointerAccess.Read = place_access { if declarations[e.module_index].enumerations[e.index].copyable { registry.store.optional_data(nylon_types.CopyPayload.Enumeration(e)) }
                else { registry.store.optional_data(nylon_types.CopyPayload.ReadEnumeration(e)) } } else if registry.store.is_text_data(res) { registry.store.optional_data(nylon_types.CopyPayload.Text) } else if registry.store.is_outcome(res.id()) || registry.store.is_tuple(res.id()) || registry.store.is_optional(res.id()) || registry.store.outcome_of(res).is_present() {
            registry.store.optional_data(nylon_types.CopyPayload.Store(res.id()))
        } else {
            if let present(tid) = declarations[owner].typed_annotations.get(ann.span.begin),
                registry.store.is_optional(*tid) {
                return DataType.Store(*tid)
            }
            if res.id().is_unknown() { throw unsupported_reason(ann.span, CheckReason.UnsupportedGenericOptionalPayload) }
            var comps = List<TypeId>()
            comps.push(res.id())
            DataType.Store(registry.store.structural(AggregateKind.Optional, take comps))
        }
    }
    if ann.kind.is(NodeKind.TypeOutcome) {
        let arguments = node(parsed, child(parsed, ann, 1u32))
        if arguments.children.end - arguments.children.begin == 2u32 {
            let ok_s = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
            let err_s = try generic_type_argument(parsed, child(parsed, arguments, 1u32))
            let ok = try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry,
                mut applications, owner, target, substitutions, ok_s, b"", false)
            let err = try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry,
                mut applications, owner, target, substitutions, err_s, b"", false)
            if let present(ok_p) = registry.store.effect_payload(ok),
                let present(err_p) = registry.store.effect_payload(err) {
                return registry.store.outcome_data(OutcomeType(ok_p, err_p))
            }
            var comps = List<TypeId>()
            comps.push(ok.id())
            comps.push(err.id())
            return DataType.Store(registry.store.structural(AggregateKind.Outcome, take comps))
        }
    }
    if ann.kind.is(NodeKind.TypeSources) && ann.children.end - ann.children.begin == 2u32 {
        let view = node(parsed, child(parsed, ann, 0u32))
        if view.kind.is(NodeKind.TypeBorrow) && view.children.end - view.children.begin == 1u32 {
            let op = try operator_span(parsed, view)
            let mode = read bytes[op.begin as usize..op.end as usize]
            let inner = node(parsed, child(parsed, view, 0u32))
            return try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry,
                mut applications, owner, target, substitutions, inner, mode, false)
        }
    }
    if ann.kind.is(NodeKind.TypeBorrow) && ann.children.end - ann.children.begin == 1u32 {
        let op = try operator_span(parsed, ann)
        let mode = read bytes[op.begin as usize..op.end as usize]
        let inner = node(parsed, child(parsed, ann, 0u32))
        return try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry,
            mut applications, owner, target, substitutions, inner, mode, false)
    }
    if ann.kind.is(NodeKind.TypeSlice) && ann.children.end - ann.children.begin == 1u32 {
        let elem = node(parsed, child(parsed, ann, 0u32))
        let resolved_elem = try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry,
            mut applications, owner, target, substitutions, elem, b"", false)
        if read access == b"mut" {
            if let present(Scalar.U8) = resolved_elem.scalar() {
                return registry.store.mutable_bytes(SliceBacking.Anonymous)
            }
            let slice_tid = registry.store.slice_type(resolved_elem.id())
            return DataType.Store(registry.store.view_type(slice_tid, nylon_types.store.records.ParameterMode.Mut))
        }
        if let present(se) = registry.store.slice_element_from_data(resolved_elem) {
            return registry.store.backing_view(SliceBacking.Anonymous, se)
        }
        let slice_tid = registry.store.slice_type(resolved_elem.id())
        return DataType.Store(registry.store.view_type(slice_tid, nylon_types.store.records.ParameterMode.Read))
    }
    if ann.kind.is(NodeKind.TypePointer) {
        let acc = try thin_pointer_access(bytes, parsed, ann)
        let mode = if let PointerAccess.Mut = acc { nylon_types.store.records.ParameterMode.Mut } else { nylon_types.store.records.ParameterMode.Read }
        let pt = node(parsed, child(parsed, ann, 0u32))
        if pt.kind.is(NodeKind.TypeSlice) && pt.children.end - pt.children.begin == 1u32 {
            let elem = node(parsed, child(parsed, pt, 0u32))
            let resolved_elem = try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry,
                mut applications, owner, target, substitutions, elem, b"", false)
            if let present(Scalar.U8) = resolved_elem.scalar() {
                return registry.store.byte_slice_pointer(acc)
            }
            let slice_tid = registry.store.slice_type(resolved_elem.id())
            return DataType.Store(registry.store.pointer_type(slice_tid, mode))
        }
        let res = try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry,
            mut applications, owner, target, substitutions, pt, b"", false)
        return if let present(_) = registry.store.pointer_of(res) { DataType.Store(registry.store.pointer_type(res.id(), mode)) } else if let present(s) = res.scalar() { registry.store.thin_pointer(nylon_types.ThinPointer(acc, Pointee.Scalar(s))) } else if let present(p) = registry.store.product_of(res) { registry.store.thin_pointer(nylon_types.ThinPointer(acc, Pointee.Product(p))) } else if let present(e) = registry.store.enumeration_of(res) { registry.store.thin_pointer(nylon_types.ThinPointer(acc, Pointee.Enumeration(e))) } else if let present(shape) = registry.store.erased_of(res) { registry.store.erased_data(shape) } else if let present(payload) = registry.store.optional_payload_of(res) { DataType.Store(registry.store.thin_pointer_type(nylon_types.ThinPointer(acc, Pointee.from_optional(payload)))) } else if registry.store.is_text_data(res) || registry.store.tracked_slice_of(res).is_present() || registry.store.mutable_bytes_of(res).is_present() || registry.store.region_product_of(res).is_present() || registry.store.exclusive_byte_descriptor_of(res).is_present() {
            if let present(tid) = declarations[owner].typed_annotations.get(pt.span.begin) {
                return registry.store.thin_pointer(nylon_types.ThinPointer(acc, Pointee.Store(*tid)))
            }
            DataType.Store(registry.store.pointer_type(res.id(), mode))
        } else {
            let tid = res.id()
            DataType.Store(registry.store.thin_pointer_type(nylon_types.ThinPointer(acc, Pointee.Store(tid))))
        }
    }
    if ann.kind.is(NodeKind.TypeApply) || ann.kind.is(NodeKind.TypeTuple) {
        if let success(pointee) = capture resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
            mut applications, substitutions, TypeWork.Target(owner, ann, TypeBindings.Outer, 0usize, false)) {
            try flush_new_applications(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications)
            if is_result && read access == b"", let Pointee.Product(rp) = pointee,
                layouts[rp.module_index][rp.index].region_field.is_present() {
                return registry.store.region_product(rp, SliceBacking.Parameter(0usize))
            }
            let p_id = registry.store.identity_named(pointee)
            return try identity_to_data(mut registry.store, p_id, declarations, layouts, access, ann.span)
        }
        if ann.kind.is(NodeKind.TypeTuple) {
            var comps = List<TypeId>()
            for pos in ann.children.begin..ann.children.end {
                let comp = try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry,
                    mut applications, owner, target, substitutions, node(parsed, parsed.children[pos as usize]), b"", false)
                comps.push(comp.id())
            }
            let size = comps.len() as u32
            return DataType.Store(registry.store.structural(AggregateKind.Tuple, take comps, size))
        }
    }
    if ann.kind.is(NodeKind.TypeName) && read access == b"read",
        let success(present(NominalType.Text)) = capture annotation_nominal(sources, declarations, module_mounts, libraries, owner, ann) {
        return registry.store.text_data(SliceBacking.Anonymous)
    }
    let resolved = try signature_type(registry.store, sources, declarations, layouts, module_mounts, libraries, owner, ann, true, is_result, read access == b"read", true)
    if read access == b"read" { if let present(p) = registry.store.as_read_place(resolved) { return p } }
    if read access == b"mut" { if let present(p) = registry.store.as_place(resolved) { return p } }
    resolved
}

internal fn append_usize_decimal(mut out: List<u8>, value: usize): Unit {
    if value == 0usize { out.push(b'0'); return }
    var digits = List<u8>()
    var n = value
    while n > 0usize {
        digits.push((b'0' as usize + (n % 10usize)) as u8)
        n /= 10usize
    }
    while let present(d) = digits.pop() { out.push(d) }
}

fn parse_usize_pair(read bytes: [u8]): (usize, usize)? {
    var sep = bytes.len()
    for i in 0usize..bytes.len() {
        if bytes[i] == b'_' { sep = i; break }
    }
    if sep == 0usize || sep + 1usize >= bytes.len() { return none }
    var a = 0usize
    for i in 0usize..sep {
        if bytes[i] < b'0' || bytes[i] > b'9' { return none }
        a = a * 10usize + (bytes[i] - b'0') as usize
    }
    var b = 0usize
    for i in (sep + 1usize)..bytes.len() {
        if bytes[i] < b'0' || bytes[i] > b'9' { return none }
        b = b * 10usize + (bytes[i] - b'0') as usize
    }
    present((a, b))
}

internal fn encode_hash_type(vt: ValueType): List<u8>? {
    var out = b"hash_one$".to_vec()
    match vt {
        ValueType.Concrete(s) => {
            out.push(b'c')
            out.push(b'$')
            out.extend_from_slice(s.spelling().as_bytes())
            present(take out)
        },
        ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.ReadByteProduct(p) => {
            out.push(b'p')
            out.push(b'$')
            append_usize_decimal(mut out, p.module_index)
            out.push(b'_')
            append_usize_decimal(mut out, p.index)
            present(take out)
        },
        ValueType.Enumeration(e) => {
            out.push(b'e')
            out.push(b'$')
            append_usize_decimal(mut out, e.module_index)
            out.push(b'_')
            append_usize_decimal(mut out, e.index)
            present(take out)
        },
        ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Anonymous) | ValueType.TrackedSlice(SliceElement.Byte, SliceBacking.Static) | ValueType.MutableBytes(_) | ValueType.TrackedSlice(SliceElement.Byte, _) => {
            out.push(b'b')
            present(take out)
        },
        ValueType.Text(_) => {
            out.push(b't')
            present(take out)
        },
        ValueType.Store(id) => {
            out.push(b's')
            out.push(b'$')
            append_usize_decimal(mut out, id.index as usize)
            present(take out)
        },
        _ => none
    }
}

fn parse_usize_single(read bytes: [u8]): usize? {
    if bytes.is_empty() { return none }
    var a = 0usize
    for i in 0usize..bytes.len() {
        if bytes[i] < b'0' || bytes[i] > b'9' { return none }
        a = a * 10usize + (bytes[i] - b'0') as usize
    }
    present(a)
}

pub parent fn decode_method_generic(mut store: nylon_types.TypeStore, read name: [u8]): (List<u8>, TypeIdentity)? {
    var split: usize? = none
    for i in 0usize..name.len() {
        if name[i] == b'$' { split = present(i); break }
    }
    let present(pos) = split else { return none }
    if pos == 0usize || pos + 1usize >= name.len() { return none }
    let base = read name[0usize..pos]
    let suffix = read name[pos + 1usize..name.len()]
    let decoded: TypeIdentity? = if suffix.len() == 1usize && suffix[0usize] == b'b' {
        present(store.identity_slice(Pointee.Scalar(Scalar.U8)))
    } else if suffix.len() == 1usize && suffix[0usize] == b't' {
        present(store.identity_text())
    } else if suffix.len() > 2usize && suffix[0usize] == b'c' && suffix[1usize] == b'$' {
        if let present(sc) = primitive_scalar(read suffix[2usize..suffix.len()]) { present(store.identity_named(Pointee.Scalar(sc))) } else { none }
    } else if suffix.len() > 2usize && suffix[0usize] == b'p' && suffix[1usize] == b'$' {
        if let present((m, i)) = parse_usize_pair(read suffix[2usize..suffix.len()]) { present(store.identity_named(Pointee.Product(ProductId(m, i)))) } else { none }
    } else if suffix.len() > 2usize && suffix[0usize] == b'e' && suffix[1usize] == b'$' {
        if let present((m, i)) = parse_usize_pair(read suffix[2usize..suffix.len()]) { present(store.identity_named(Pointee.Enumeration(EnumId(m, i)))) } else { none }
    } else if suffix.len() > 2usize && suffix[0usize] == b's' && suffix[1usize] == b'$' {
        if let present(idx) = parse_usize_single(read suffix[2usize..suffix.len()]) { present(TypeIdentity.Store(TypeId(idx as u32))) } else { none }
    } else { none }
    if let present(identity) = decoded { present((base.to_vec(), identity)) } else { none }
}

pub parent fn first_method_type_parameter_name(read parsed: Parsed, read bytes: [u8], member_id: NodeId): List<u8>? {
    let member_syntax = node(parsed, member_id)
    for ci in member_syntax.children.begin..member_syntax.children.end {
        let ch = node(parsed, parsed.children[ci as usize])
        if !ch.kind.is(NodeKind.GenericParameters) { continue }
        for gi in ch.children.begin..ch.children.end {
            let param = node(parsed, parsed.children[gi as usize])
            if param.operation.is_present() || param.children.begin >= param.children.end { continue }
            if let success(pname) = capture name(bytes, parsed, node(parsed, child(parsed, param, 0u32))) { return present(pname.as_slice().to_vec()) }
        }
    }
    none
}
