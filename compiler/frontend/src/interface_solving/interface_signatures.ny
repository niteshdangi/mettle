import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import nylon_foundation.Span
import nylon_syntax.{ NodeKind, SyntaxNode }
import nylon_types.{ DataType, EffectPayload, FieldType, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement }
import super.super.{ CheckError, CheckPhase, CheckReason, Declarations, Enumeration, NominalType, ProductState, SourceFile, SourceModule, annotation_nominal, byte_slice_annotation, byte_slice_parameter, canonical_format_message, child, generic_type_argument, has_byte_tail, name, node, operator_span, owned_product_value, parameter_annotation, primitive_scalar, read_product_type, receiver_borrow_product, region_product_type, signature_type, source_file, sourced_borrow }
import super.super.syntax_access.unsupported_reason
import super.super.types.nominal_types.{ erased_view, read_optional_data }
import super.super.types.nominal_types.product_pointee
import super.interfaces

internal fn resolve_superinterfaces(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    var roots = List<interfaces.InterfaceId>()
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let module_mounts = read mounts[sources[owner].package_index]
        for index in 0usize..declarations[owner].interfaces.declaration_count() {
            for position in 0usize..declarations[owner].interfaces.parameter_count(index) {
                let present(id) = declarations[owner].interfaces.default_annotation(index, position) else { continue }
                let annotation = node(parsed, id)
                let pointee = if annotation.kind.is(NodeKind.TypeName),
                    let present(NominalType.Text) = try annotation_nominal(sources, declarations, module_mounts, libraries, owner, annotation) {
                    Pointee.Scalar(Scalar.U8)
                } else { try product_pointee(sources, declarations, module_mounts, libraries, owner, none, annotation) }
                declarations[owner].interfaces.resolve_default(index, position, pointee)
            }
            let (parents, static_bound, sized) = {
                let annotations = declarations[owner].interfaces.parent_annotations(index)
                var parents = with_capacity<interfaces.Parent>(annotations.len())
                var static_bound = false
                var sized = false
                var distinct = Set<(usize, usize, List<usize>, List<(usize, (usize, usize, usize))>)>()
                for id in annotations {
                    let bound = node(parsed, id)
                    let spelling = read bytes[bound.span.begin as usize..bound.span.end as usize]
                    if (spelling == b"Static" || spelling == b"Sized" || spelling == b"Copy" ||
                        spelling == b"Transferable" || spelling == b"Shareable") &&
                        (try annotation_nominal(sources, declarations, module_mounts, libraries, owner, bound)).is_none() {
                        if spelling == b"Static" {
                            if static_bound { throw CheckError(CheckPhase.Type, bound.span, "duplicate interface bound") }
                            static_bound = true
                        } else if spelling == b"Sized" {
                            if sized { throw CheckError(CheckPhase.Type, bound.span, "duplicate interface bound") }
                            sized = true
                        }
                        continue
                    }
                    let applied = bound.kind.is(NodeKind.TypeApply)
                    let head = if applied { node(parsed, child(parsed, bound, 0u32)) } else { bound }
                    if !head.kind.is(NodeKind.TypeName) { throw unsupported_reason(head.span, CheckReason.UnsupportedInterfaceBound) }
                    let present(NominalType.Interface(parent)) = try annotation_nominal(sources, declarations,
                        module_mounts, libraries, owner, head) else {
                        throw CheckError(CheckPhase.Name, head.span, "unresolved interface")
                    }
                    let table = read declarations[owner].interfaces
                    let parent_table = read declarations[parent.module_index].interfaces
                    let self_slot = table.self_slot(index)
                    var arguments = List<usize>()
                    var concrete = Map<usize, Pointee>()
                    if applied {
                        let list = node(parsed, child(parsed, bound, 1u32))
                        for position in list.children.begin..list.children.end {
                            let raw = node(parsed, parsed.children[position as usize])
                            if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                            if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 { continue }
                            let value = try generic_type_argument(parsed, parsed.children[position as usize])
                            if !value.kind.is(NodeKind.TypeName) || value.children.end - value.children.begin != 1u32 {
                                let pointee = try product_pointee(sources, declarations, module_mounts, libraries, owner, none, value)
                                let _ = concrete.insert(arguments.len(), pointee)
                                let slot = self_slot
                                arguments.push(slot)
                                continue
                            }
                            let spelling = try name(bytes, parsed, node(parsed, child(parsed, value, 0u32)))
                            if spelling.as_slice() == b"Self" { let s = self_slot; arguments.push(s) }
                            else if let present(parameter) = table.parameter_slot(index, spelling) { arguments.push(parameter) }
                            else if primitive_scalar(spelling.as_slice()).is_present() ||
                                (try annotation_nominal(sources, declarations, module_mounts, libraries, owner, value)).is_present() {
                                let pointee = try product_pointee(sources, declarations, module_mounts, libraries, owner, none, value)
                                let _ = concrete.insert(arguments.len(), pointee)
                                let slot = self_slot
                                arguments.push(slot)
                            } else { throw unsupported_reason(value.span, CheckReason.UnsupportedInterfaceBound) }
                        }
                    }
                    let supplied = arguments.len()
                    try parent_table.complete_bound_arguments(parent.index, self_slot, mut arguments, bound.span)
                    for position in 0usize..arguments.len() {
                        let stored_position = position
                        if position >= supplied, let present(pointee) = parent_table.default_pointee(parent.index, position) {
                            let _ = concrete.insert(stored_position, pointee)
                        } else if position >= supplied, let present(slot) = parent_table.default_parameter(parent.index, position),
                            let present(pointee) = concrete.get(slot) {
                            let _ = concrete.insert(stored_position, *pointee)
                        }
                        if concrete.contains_key(position) { continue }
                        if parent_table.accepts_unsized_argument(parent.index, position) { continue }
                        let slot = arguments[position]
                        if slot == self_slot {
                            if !sized { throw unsupported_reason(bound.span, CheckReason.UnsupportedInterfaceBound) }
                            continue
                        }
                        if table.accepts_unsized_argument(index, slot) {
                            throw CheckError(CheckPhase.Type, bound.span, "interface type argument must be sized")
                        }
                    }
                    var concrete_key = List<(usize, (usize, usize, usize))>()
                    for position in 0usize..arguments.len() {
                        if let present(pointee) = concrete.get(position) { concrete_key.push((position, pointee.identity_key())) }
                    }
                    if !distinct.insert((parent.module_index, parent.index, arguments.as_slice().to_vec(), take concrete_key)) {
                        throw CheckError(CheckPhase.Type, bound.span, "duplicate interface bound")
                    }
                    parents.push(interfaces.Parent(parent, take arguments, take concrete, bound.span))
                }
                (take parents, static_bound, sized)
            }
            if !parents.is_empty() { roots.push(interfaces.InterfaceId(owner, index)) }
            declarations[owner].interfaces.set_parents(index, take parents, static_bound, sized)
        }
    }
    var active = Set<(usize, usize)>()
    var checked = Set<(usize, usize)>()
    var pending = List<(interfaces.InterfaceId, Span, bool)>()
    for root in roots.as_slice() {
        pending.push((root, Span(0, 0, 0), false))
        while let present((current, span, leaving)) = pending.pop() {
            let key = (current.module_index, current.index)
            if leaving {
                let _ = active.remove(key)
                let _ = checked.insert(take key)
                continue
            }
            if checked.contains(key) { continue }
            if !active.insert(take key) {
                throw CheckError(CheckPhase.Type, span, "cyclic superinterface bounds")
            }
            pending.push((current, span, true))
            let table = read declarations[current.module_index].interfaces
            let parents = table.parents(current.index)
            var next = parents.len()
            while next > 0usize {
                next -= 1usize
                let edge = read parents[next]
                pending.push((edge.contract, edge.span, false))
            }
        }
    }
}

internal fn resolve_interface_contracts(read store: nylon_types.TypeStore, read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    for owner in 0usize..sources.len() {
        let parsed = read source_file(sources, owner).syntax
        let module_mounts = read mounts[sources[owner].package_index]
        let products = {
            let annotations = declarations[owner].interfaces.nominal_result_annotations()
            var products = with_capacity<DataType>(annotations.len())
            for (id, borrowed) in annotations {
                let annotation = node(parsed, id)
                if borrowed {
                    let product = try receiver_borrow_product(store, sources, declarations, layouts, module_mounts,
                        libraries, owner, none, annotation)
                    products.push(read_product_type(store, product, layouts[product.module_index][product.index]))
                } else {
                    let result = try signature_type(store, sources, declarations, layouts, module_mounts, libraries, owner, annotation, true, true, false, true)
                    products.push(result)
                }
            }
            take products
        }
        declarations[owner].interfaces.set_nominal_results(take products)
    }
}

fn pointee_interface_type(read store: nylon_types.TypeStore, pointee: Pointee, read declarations: List<Declarations>, read layouts: List<List<ProductState>>, read access: [u8]): DataType {
    match pointee {
        Pointee.Scalar(scalar) => {
            if read access == b"read" && scalar.has_scalar_storage() { store.place(Pointee.Scalar(scalar), PointerAccess.Read) }
            else if read access == b"mut" && scalar.has_scalar_storage() { store.place(Pointee.Scalar(scalar), PointerAccess.Mut) }
            else { DataType.from_scalar(scalar) }
        },
        Pointee.Product(product) => {
            if has_byte_tail(store, layouts[product.module_index][product.index]) { store.read_byte_product(product) }
            else if read access == b"read" { store.place(Pointee.Product(product), PointerAccess.Read) }
            else if read access == b"mut" { store.place(Pointee.Product(product), PointerAccess.Mut) }
            else { store.product_data(product) }
        },
        Pointee.Enumeration(id) if read access == b"read" && !declarations[id.module_index].enumerations[id.index].copyable => store.place(Pointee.Enumeration(id), PointerAccess.Read),
        _ => store.pointee_value_type(pointee)
    }
}

fn typed_interface_type(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    owner: usize, target: interfaces.Target?, syntax: SyntaxNode, read access: [u8], result: bool,
    instance: (interfaces.InterfaceId, usize)? = none): DataType throws CheckError {
    let source = source_file(sources, owner)
    var node_syntax = syntax
    while node_syntax.kind.is(NodeKind.TypeGroup) {
        node_syntax = node(source.syntax, child(source.syntax, node_syntax, 0u32))
    }
    if !result, let present(view) = byte_slice_parameter(store, source.bytes.as_slice(), source.syntax, node_syntax, access) {
        return view
    }
    if node_syntax.kind.is(NodeKind.TypeSources) && node_syntax.children.end - node_syntax.children.begin == 2u32 {
        let view = node(source.syntax, child(source.syntax, node_syntax, 0u32))
        if view.kind.is(NodeKind.TypeBorrow) && view.children.end - view.children.begin == 1u32 {
            let op = try operator_span(source.syntax, view)
            let mode = read source.bytes[op.begin as usize..op.end as usize]
            let inner = node(source.syntax, child(source.syntax, view, 0u32))
            if inner.kind.is(NodeKind.TypeSlice) {
            if mode == b"read" && byte_slice_annotation(source.bytes.as_slice(), source.syntax, inner) { return store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic() }
                return store.byte_slice_pointer(if mode == b"mut" { PointerAccess.Mut } else { PointerAccess.Read })
            }
            if inner.kind.is(NodeKind.TypeErased) {
                if let present(shape) = erased_view(declarations, source.syntax, owner, inner) {
                    return store.erased_data(shape)
                }
                return store.byte_slice_pointer(if mode == b"mut" { PointerAccess.Mut } else { PointerAccess.Read })
            }
            return try typed_interface_type(store, sources, declarations, layouts, mounts, libraries, owner, target, inner, mode, false, instance)
        }
    }
    if node_syntax.kind.is(NodeKind.TypeBorrow) && node_syntax.children.end - node_syntax.children.begin == 1u32 {
        let op = try operator_span(source.syntax, node_syntax)
        let mode = read source.bytes[op.begin as usize..op.end as usize]
        let inner = node(source.syntax, child(source.syntax, node_syntax, 0u32))
        if inner.kind.is(NodeKind.TypeSlice) {
        if mode == b"read" && byte_slice_annotation(source.bytes.as_slice(), source.syntax, inner) { return store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic() }
            return store.byte_slice_pointer(if mode == b"mut" { PointerAccess.Mut } else { PointerAccess.Read })
        }
        return try typed_interface_type(store, sources, declarations, layouts, mounts, libraries, owner, target, inner, mode, false, instance)
    }
    if node_syntax.kind.is(NodeKind.TypeSlice) {
        return store.byte_slice_pointer(if read access == b"mut" { PointerAccess.Mut } else { PointerAccess.Read })
    }
    if node_syntax.kind.is(NodeKind.TypeName) && node_syntax.children.end - node_syntax.children.begin == 1u32 && read access == b"read",
        let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts[sources[owner].package_index], libraries, owner, node_syntax) {
    return store.find_text_data(SliceBacking.Anonymous).or_panic()
    }
    if node_syntax.kind.is(NodeKind.TypeOptional) {
        var inner = node(source.syntax, child(source.syntax, node_syntax, 0u32))
        while inner.kind.is(NodeKind.TypeGroup) { inner = node(source.syntax, child(source.syntax, inner, 0u32)) }
        if inner.kind.is(NodeKind.TypeErased) {
            if let present(shape) = erased_view(declarations, source.syntax, owner, inner) {
                return try read_optional_data(store, declarations, owner, node_syntax.span, nylon_types.CopyPayload.Erased(shape))
            }
            return store.byte_slice_pointer(PointerAccess.Read)
        }
        if inner.kind.is(NodeKind.TypeOutcome) || inner.kind.is(NodeKind.TypeTuple) || inner.kind.is(NodeKind.TypeOptional) {
            if let present(tid) = declarations[owner].typed_annotations.get(node_syntax.span.begin),
                store.is_optional(*tid) {
                return DataType.Store(*tid)
            }
        }
        let resolved = try typed_interface_type(store, sources, declarations, layouts, mounts, libraries, owner, target, inner, b"", false, instance)
        if let present(id) = store.read_byte_product_of(resolved) { return try read_optional_data(store, declarations, owner, node_syntax.span, nylon_types.CopyPayload.ReadProduct(id)) }
        if let present((id, _)) = store.product_place(resolved) { return try read_optional_data(store, declarations, owner, node_syntax.span, nylon_types.CopyPayload.ReadProduct(id)) }
        if let present(payload) = store.copy_payload(resolved) { return try read_optional_data(store, declarations, owner, node_syntax.span, payload) }
        if store.outcome_of(resolved).is_present() || store.is_outcome(resolved.id()) ||
            store.optional_payload_of(resolved).is_present() || store.is_optional(resolved.id()) ||
            store.is_tuple(resolved.id()) {
            return try read_optional_data(store, declarations, owner, node_syntax.span, nylon_types.CopyPayload.Store(resolved.id()))
        }
        return store.byte_slice_pointer(PointerAccess.Read)
    }
    if node_syntax.kind.is(NodeKind.TypeTuple) {
        if let present(tid) = declarations[owner].typed_annotations.get(node_syntax.span.begin) {
            return DataType.Store(*tid)
        }
    }
    if node_syntax.kind.is(NodeKind.TypeOutcome) {
        let parsed = read source.syntax
        let arguments = node(parsed, child(parsed, node_syntax, 1u32))
        if arguments.children.end - arguments.children.begin == 2u32 {
            let ok_s = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
            let err_s = try generic_type_argument(parsed, child(parsed, arguments, 1u32))
            let ok = match capture typed_interface_type(store, sources, declarations, layouts, mounts, libraries, owner, target, ok_s, b"", false, instance) {
                success(t) => t,
                failure(_) => store.byte_slice_pointer(PointerAccess.Read)
            }
            let err = match capture typed_interface_type(store, sources, declarations, layouts, mounts, libraries, owner, target, err_s, b"", false, instance) {
                success(t) => t,
                failure(_) => store.byte_slice_pointer(PointerAccess.Read)
            }
            let ok_p = if let present(p) = store.effect_payload(ok) { p } else { EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.U64)) }
            let err_p = if let present(p) = store.effect_payload(err) { p } else { EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.U64)) }
            if let present(dt) = store.find_outcome_data(OutcomeType(ok_p, err_p)) { return dt }
            if let present(tid) = declarations[owner].typed_annotations.get(node_syntax.span.begin) { return DataType.Store(*tid) }
            return store.byte_slice_pointer(PointerAccess.Read)
        }
    }
    if node_syntax.kind.is(NodeKind.TypeName) && node_syntax.children.end - node_syntax.children.begin == 1u32 {
        let spelling = read source.bytes[node_syntax.span.begin as usize..node_syntax.span.end as usize]
        if spelling == b"Self" {
            let present(subject) = target else { throw unsupported_reason(node_syntax.span, CheckReason.UnsupportedInterfaceType) }
            return match subject {
                interfaces.Target.Product(product) => {
                    let state = read layouts[product.module_index][product.index]
                    let byte_tail = has_byte_tail(store, state)
                    if !state.value_eligible && !owned_product_value(store, declarations, layouts, product) &&
                        state.layout.is_none() && !byte_tail { throw unsupported_reason(node_syntax.span, CheckReason.UnsupportedInterfaceType) }
                    if byte_tail { store.read_byte_product(product) }
                    else if read access == b"read" { store.place(Pointee.Product(product), PointerAccess.Read) }
                    else if read access == b"mut" { store.place(Pointee.Product(product), PointerAccess.Mut) }
                    else { store.product_data(product) }
                },
                interfaces.Target.Scalar(scalar) => {
                    if read access == b"read" && scalar.has_scalar_storage() { store.place(Pointee.Scalar(scalar), PointerAccess.Read) }
                    else if read access == b"mut" && scalar.has_scalar_storage() { store.place(Pointee.Scalar(scalar), PointerAccess.Mut) }
                    else { DataType.from_scalar(scalar) }
                },
                interfaces.Target.Enumeration(id) => pointee_interface_type(store, Pointee.Enumeration(id), declarations, layouts, access)
            }
        }
        if let present((def, inst_idx)) = instance,
            let present(pointee) = declarations[def.module_index].interfaces.instance_parameter(def.index, inst_idx, spelling.to_vec()) {
            return pointee_interface_type(store, pointee, declarations, layouts, access)
        }
    }
    if node_syntax.kind.is(NodeKind.TypeName) && node_syntax.children.end - node_syntax.children.begin == 2u32 {
        let head = node(source.syntax, child(source.syntax, node_syntax, 0u32))
        if (try name(source.bytes.as_slice(), source.syntax, head)).as_slice() == b"Self" {
            let assoc = try name(source.bytes.as_slice(), source.syntax, node(source.syntax, child(source.syntax, node_syntax, 1u32)))
            if let present((def, inst_idx)) = instance {
                if let present(view) = declarations[def.module_index].interfaces.instance_associated_read(store, def.index, inst_idx, assoc) {
                    return view
                }
                if let present(pointee) = declarations[def.module_index].interfaces.instance_associated(def.index, inst_idx, assoc) {
                    return pointee_interface_type(store, pointee, declarations, layouts, access)
                }
                if let present(subject) = target {
                    for edge in declarations[def.module_index].interfaces.parents(def.index) {
                        let parent = edge.contract
                        if let interfaces.Target.Product(p) = subject,
                            let success(p_inst) = capture declarations[parent.module_index].interfaces.read_instance(parent.index, p, node_syntax.span) {
                            let parent_table = read declarations[parent.module_index].interfaces
                            if let present(view) = parent_table.instance_associated_read(store, parent.index, p_inst, assoc) { return view }
                            if let present(pointee) = parent_table.instance_associated(parent.index, p_inst, assoc) {
                                return pointee_interface_type(store, pointee, declarations, layouts, access)
                            }
                        }
                    }
                }
            }
            return store.byte_slice_pointer(PointerAccess.Read)
        }
    }
    if node_syntax.kind.is(NodeKind.TypeProjection) {
        if let present((def, inst_idx)) = instance {
            let last_id = child(source.syntax, node_syntax, node_syntax.children.end - node_syntax.children.begin - 1u32)
            let assoc = try name(source.bytes.as_slice(), source.syntax, node(source.syntax, last_id))
            if let present(view) = declarations[def.module_index].interfaces.instance_associated_read(store, def.index, inst_idx, assoc) {
                return view
            }
            if let present(pointee) = declarations[def.module_index].interfaces.instance_associated(def.index, inst_idx, assoc) {
                return pointee_interface_type(store, pointee, declarations, layouts, access)
            }
            if let present(subject) = target {
                for edge in declarations[def.module_index].interfaces.parents(def.index) {
                    let parent = edge.contract
                    if let success(p_inst) = capture declarations[parent.module_index].interfaces.read_instance(parent.index, match subject {
                        interfaces.Target.Product(p) => p,
                        _ => { continue }
                    }, node_syntax.span) {
                        let parent_table = read declarations[parent.module_index].interfaces
                        if let present(view) = parent_table.instance_associated_read(store, parent.index, p_inst, assoc) { return view }
                        if let present(pointee) = parent_table.instance_associated(parent.index, p_inst, assoc) {
                            return pointee_interface_type(store, pointee, declarations, layouts, access)
                        }
                    }
                }
            }
            return DataType.from_scalar(Scalar.Unit)
        }
        return store.byte_slice_pointer(PointerAccess.Read)
    }
    if node_syntax.kind.is(NodeKind.TypeName),
        let success(present(NominalType.Interface(_))) = capture annotation_nominal(sources, declarations,
            mounts[sources[owner].package_index], libraries, owner, node_syntax) {
        return store.byte_slice_pointer(if read access == b"mut" { PointerAccess.Mut } else { PointerAccess.Read })
    }
    if node_syntax.kind.is(NodeKind.TypeApply) {
        if let success(ty) = capture signature_type(store, sources, declarations, layouts, mounts[sources[owner].package_index], libraries,
            owner, node_syntax, true, result, read access == b"read" || read access == b"mut", true) {
            if read access == b"read" { if let present(p) = store.as_read_place(ty) { return p } }
            if read access == b"mut" { if let present(p) = store.as_place(ty) { return p } }
            return ty
        }
        return store.byte_slice_pointer(if read access == b"mut" { PointerAccess.Mut } else { PointerAccess.Read })
    }
    let ty = try signature_type(store, sources, declarations, layouts, mounts[sources[owner].package_index], libraries,
        owner, node_syntax, true, result, read access == b"read" || read access == b"mut", true)
    if read access == b"read" {
        if let present(id) = store.enumeration_of(ty), declarations[id.module_index].enumerations[id.index].copyable { return ty }
        if let present(place) = store.as_read_place(ty) { return place }
        return ty
    }
    if read access == b"mut" {
        if let present(place) = store.as_place(ty) { return place }
        return ty
    }
    if read access == b"take" { return ty }
    if !access.is_empty() { throw unsupported_reason(node_syntax.span, CheckReason.UnsupportedInterfaceMethodParameter) }
    ty
}

internal fn consuming_self_constraint(read source: SourceFile, read shape: interfaces.MethodShape): Unit throws CheckError {
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let annotation = node(parsed, shape.result)
    if shape.unsafe_call || shape.region_binder.is_present() || shape.receiver_annotation.is_present() ||
        shape.error.is_present() {
        throw unsupported_reason(annotation.span, CheckReason.UnsupportedInterfaceMethodConstraint)
    }
    let present(constraints_id) = shape.constraints else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedInterfaceMethodConstraint) }
    let constraints = node(parsed, constraints_id)
    if constraints.children.end - constraints.children.begin != 1u32 { throw unsupported_reason(constraints.span, CheckReason.UnsupportedInterfaceMethodConstraint) }
    let constraint = node(parsed, child(parsed, constraints, 0u32))
    if constraint.children.end - constraint.children.begin != 2u32 { throw unsupported_reason(constraint.span, CheckReason.UnsupportedInterfaceMethodConstraint) }
    let subject = node(parsed, child(parsed, constraint, 0u32))
    let bounds = node(parsed, child(parsed, constraint, 1u32))
    if bounds.children.end - bounds.children.begin != 1u32 ||
        read bytes[subject.span.begin as usize..subject.span.end as usize] != b"Self" { throw unsupported_reason(constraint.span, CheckReason.UnsupportedInterfaceMethodConstraint) }
    let sized = node(parsed, child(parsed, bounds, 0u32))
    if read bytes[sized.span.begin as usize..sized.span.end as usize] != b"Sized" { throw unsupported_reason(sized.span, CheckReason.UnsupportedInterfaceMethodConstraint) }
}

internal fn consuming_result_origin(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    owner: usize, read shape: interfaces.MethodShape): ProductId throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let annotation = node(parsed, shape.result)
    try consuming_self_constraint(source, shape)
    if !shape.parameters.is_empty() || !annotation.kind.is(NodeKind.TypeApply) { throw unsupported_reason(annotation.span, CheckReason.UnsupportedInterfaceMethodResult) }
    let base = node(parsed, child(parsed, annotation, 0u32))
    let arguments = node(parsed, child(parsed, annotation, 1u32))
    if arguments.children.end - arguments.children.begin != 1u32 { throw unsupported_reason(annotation.span, CheckReason.UnsupportedInterfaceMethodResult) }
    let argument = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
    if read bytes[argument.span.begin as usize..argument.span.end as usize] != b"Self" { throw unsupported_reason(argument.span, CheckReason.UnsupportedInterfaceMethodResult) }
    let present(NominalType.Product(origin)) = try annotation_nominal(sources, declarations,
        mounts[sources[owner].package_index], libraries, owner, base) else { throw unsupported_reason(base.span, CheckReason.UnsupportedInterfaceMethodResult) }
    let wrapper = read declarations[origin.module_index].products[origin.index]
    if wrapper.parameters.len() != 1usize || wrapper.parameters[0usize].bound.is_present() ||
        wrapper.copyable || wrapper.destructor.is_present() { throw unsupported_reason(annotation.span, CheckReason.UnsupportedInterfaceMethodResult) }
    origin
}

internal fn consuming_associated_slot(read source: SourceFile, read table: interfaces.Table, contract: usize,
    read shape: interfaces.MethodShape): usize? throws CheckError {
    let result = node(source.syntax, shape.result)
    let present(slot) = try table.associated_projection(contract, source.bytes.as_slice(), source.syntax, result) else { return none }
    let present(id) = shape.receiver_annotation else { throw unsupported_reason(result.span, CheckReason.UnsupportedInterfaceMethodReceiver) }
    let annotation = node(source.syntax, id)
    if !annotation.kind.is(NodeKind.TypeName) ||
        read source.bytes[annotation.span.begin as usize..annotation.span.end as usize] != b"Self" {
        throw unsupported_reason(annotation.span, CheckReason.UnsupportedInterfaceMethodReceiver)
    }
    if !table.sized_bound(contract) || shape.unsafe_call || shape.region_binder.is_present() ||
        !shape.parameters.is_empty() || shape.error.is_present() || shape.constraints.is_present() || shape.body.is_present() {
        throw unsupported_reason(result.span, CheckReason.UnsupportedInterfaceMethodShape)
    }
    present(slot)
}

internal fn typed_interface_signature(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    owner: usize, target: interfaces.Target?, read shape: interfaces.MethodShape,
    instance: (interfaces.InterfaceId, usize)? = none
): (List<DataType>, DataType, DataType?, usize?) throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let product = if let present(interfaces.Target.Product(id)) = target { present(id) } else { none }
    let annotation = node(parsed, shape.result)
    if shape.receiver_mode as u32 == interfaces.Receiver.Take as u32 {
        if let success(origin) = capture consuming_result_origin(sources, declarations, mounts, libraries, owner, shape),
            let present(id) = product {
            let key = (origin.index, Pointee.Product(id).identity_key())
            if let present(result) = declarations[origin.module_index].unary_product_instances.get(key),
                !declarations[id.module_index].products[id.index].application.is_present() &&
                owned_product_value(store, declarations, layouts, id) && owned_product_value(store, declarations, layouts, *result) {
                return (alloc.vec.from_array([store.product_data(id)]), store.product_data(*result), none, none)
            }
        }
    }
    if let present(id) = shape.receiver_annotation, let present(binder) = shape.region_binder {
        let receiver_type = node(parsed, id)
        if receiver_type.kind.is(NodeKind.TypeSources) &&
            shape.receiver_mode as u32 == interfaces.Receiver.Mut as u32 &&
            !shape.unsafe_call && shape.error.is_none() && shape.parameters.is_empty() &&
            receiver_type.children.end - receiver_type.children.begin == 2u32,
            let success(present((pointee, origin))) = capture sourced_borrow(bytes, parsed, annotation, b"mut") {
            let region_name = try name(bytes, parsed, node(parsed, binder))
            let inner = node(parsed, child(parsed, receiver_type, 0u32))
            let receiver_origin = node(parsed, child(parsed, receiver_type, 1u32))
            for syntax in [inner, pointee] {
                if !syntax.kind.is(NodeKind.TypeName) || read bytes[syntax.span.begin as usize..syntax.span.end as usize] != b"Self" {
                    throw unsupported_reason(syntax.span, CheckReason.UnsupportedInterfaceMethodReceiver)
                }
            }
            for source in [receiver_origin, origin] {
                if (try name(bytes, parsed, source)) != region_name {
                    throw CheckError(CheckPhase.Region, source.span, "mutable result and receiver must name the declared region")
                }
            }
            if target.is_none() { return (List<DataType>(), DataType.from_scalar(Scalar.Unit), none, present(0usize)) }
            let present(concrete) = product else { throw unsupported_reason(receiver_type.span, CheckReason.UnsupportedInterfaceMethodReceiver) }
            if !layouts[concrete.module_index][concrete.index].value_eligible ||
                !declarations[concrete.module_index].products[concrete.index].copyable {
                throw unsupported_reason(receiver_type.span, CheckReason.UnsupportedInterfaceMethodReceiver)
            }
            let place = store.place(Pointee.Product(concrete), PointerAccess.Mut)
            return (alloc.vec.from_array([place]), place, none, present(0usize))
        }
    }
    if let present(id) = shape.receiver_annotation {
        var receiver_node = node(parsed, id)
        while receiver_node.kind.is(NodeKind.TypeSources) || receiver_node.kind.is(NodeKind.TypePinned) ||
            receiver_node.kind.is(NodeKind.TypeBorrow) || receiver_node.kind.is(NodeKind.TypeGroup) {
            receiver_node = node(parsed, child(parsed, receiver_node, 0u32))
        }
        if !receiver_node.kind.is(NodeKind.TypeName) && !receiver_node.kind.is(NodeKind.TypeApply) {
            throw unsupported_reason(receiver_node.span, CheckReason.UnsupportedInterfaceMethodReceiver)
        }
    }
    var parameters = List<DataType>()
    match shape.receiver_mode {
        interfaces.Receiver.Read | interfaces.Receiver.Mut | interfaces.Receiver.Take => {
            if let present(subject) = target {
                let param = match subject {
                    interfaces.Target.Product(id) => {
                        let state = read layouts[id.module_index][id.index]
                        let byte_tail = has_byte_tail(store, state)
                        if !state.value_eligible && !owned_product_value(store, declarations, layouts, id) &&
                            state.layout.is_none() && !byte_tail {
                            throw unsupported_reason(annotation.span, CheckReason.UnsupportedInterfaceMethodReceiver)
                        }
                        if byte_tail { store.read_byte_product(id) }
                        else if shape.receiver_mode as u32 == interfaces.Receiver.Mut as u32 { store.place(Pointee.Product(id), PointerAccess.Mut) }
                        else if shape.receiver_mode as u32 == interfaces.Receiver.Take as u32 { store.product_data(id) }
                        else { store.place(Pointee.Product(id), PointerAccess.Read) }
                    },
                    interfaces.Target.Scalar(scalar) => {
                        if shape.receiver_mode as u32 == interfaces.Receiver.Take as u32 || !scalar.has_scalar_storage() { DataType.from_scalar(scalar) }
                        else if shape.receiver_mode as u32 == interfaces.Receiver.Mut as u32 { store.place(Pointee.Scalar(scalar), PointerAccess.Mut) }
                        else { store.place(Pointee.Scalar(scalar), PointerAccess.Read) }
                    },
                    interfaces.Target.Enumeration(id) => {
                        if shape.receiver_mode as u32 == interfaces.Receiver.Read as u32 &&
                            !declarations[id.module_index].enumerations[id.index].copyable { store.place(Pointee.Enumeration(id), PointerAccess.Read) }
                        else { store.enumeration_data(id) }
                    }
                }
                parameters.push(param)
            }
        },
        interfaces.Receiver.Static => {}
    }
    if shape.region_binder.is_present() && shape.unsafe_call { throw unsupported_reason(annotation.span, CheckReason.UnsupportedInterfaceMethodShape) }
    var region_source = false
    var slot = (shape.receiver_mode as u32 != interfaces.Receiver.Static as u32) as usize
    for id in shape.parameters.as_slice() {
        let parameter = node(parsed, id)
        let p_offset = parameter_annotation(parsed, parameter)
        let access = if let present(operation) = parameter.operation {
            let span = parsed.tokens[operation as usize].span
            read bytes[span.begin as usize..span.end as usize]
        } else { b"" }
        let input = node(parsed, child(parsed, parameter, p_offset))
        let exclusive = read access == b"mut"
        if p_offset == 2u32 {
            let base = if input.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, input, 0u32)) } else { input }
            let product = try canonical_format_message(sources, declarations, mounts[sources[owner].package_index], libraries,
                owner, base, node(parsed, child(parsed, parameter, 0u32)).span)
            let present(rp) = store.find_region_product(product, SliceBacking.Parameter(slot)) else {
                throw unsupported_reason(input.span, CheckReason.UnsupportedInterfaceMethodParameter)
            }
            parameters.push(rp)
        } else if shape.region_binder.is_present(), (exclusive || read access == b"read"),
            let present(descriptor) = try region_product_type(store, sources, declarations, layouts,
                mounts[sources[owner].package_index], libraries, owner, input, shape.region_binder, present(slot), exclusive) {
            if region_source { throw unsupported_reason(input.span, CheckReason.UnsupportedInterfaceMethodParameter) }
            if !exclusive {
                let present((id, SliceBacking.Parameter(_))) = store.region_product_of(descriptor) else { throw unsupported_reason(input.span, CheckReason.UnsupportedInterfaceMethodParameter) }
                let state = read layouts[id.module_index][id.index]
                if state.fields.len() != 1usize || state.region_field != present(0usize) ||
                    !declarations[id.module_index].products[id.index].copyable { throw unsupported_reason(input.span, CheckReason.UnsupportedInterfaceMethodParameter) }
                let present((Pointee.Scalar(Scalar.U8), SliceBacking.Parameter(0usize))) = store.field_slice_of(state.fields[0usize].field_type) else {
                    throw unsupported_reason(input.span, CheckReason.UnsupportedInterfaceMethodParameter)
                }
            }
            region_source = true
            parameters.push(descriptor)
        } else {
            parameters.push(try typed_interface_type(store, sources, declarations, layouts, mounts, libraries, owner, target,
                input, access, false, instance))
        }
        slot += 1usize
    }
    let result = try typed_interface_type(store, sources, declarations, layouts, mounts, libraries, owner, target, annotation, b"", true, instance)
    let error = if let present(id) = shape.error {
        let effect = node(parsed, id)
        let ty = try typed_interface_type(store, sources, declarations, layouts, mounts, libraries, owner, target, effect, b"", true, instance)
        present(ty)
    } else { none }
    (take parameters, result, error, none)
}

internal fn family_method_error(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    owner: usize, read shape: interfaces.MethodShape): DataType? throws CheckError {
    let source = source_file(sources, owner)
    let bytes = source.bytes.as_slice()
    let parsed = read source.syntax
    let annotation = node(parsed, shape.result)
    // A family method borrows its receiver for the declared region, readonly (`iter`) or mutably (`iter_mut`).
    let read_receiver = shape.receiver_mode as u32 == interfaces.Receiver.Read as u32
    let mut_receiver = shape.receiver_mode as u32 == interfaces.Receiver.Mut as u32
    if shape.unsafe_call || (!read_receiver && !mut_receiver) ||
        !shape.parameters.is_empty() || shape.constraints.is_present() {
        throw unsupported_reason(annotation.span, CheckReason.UnsupportedInterfaceMethodShape)
    }
    let present(binder) = shape.region_binder else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedInterfaceMethodShape) }
    let present(receiver_annotation) = shape.receiver_annotation else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedInterfaceMethodReceiver) }
    let subject = node(parsed, receiver_annotation)
    if !subject.kind.is(NodeKind.TypeSources) || subject.children.end - subject.children.begin != 2u32 {
        throw unsupported_reason(subject.span, CheckReason.UnsupportedInterfaceMethodReceiver)
    }
    let inner = node(parsed, child(parsed, subject, 0u32))
    let origin = node(parsed, child(parsed, subject, 1u32))
    if read bytes[inner.span.begin as usize..inner.span.end as usize] != b"Self" ||
        (try name(bytes, parsed, origin)) != (try name(bytes, parsed, node(parsed, binder))) {
        if mut_receiver { throw CheckError(CheckPhase.Region, subject.span, "mutable receiver must name the declared region") }
        throw CheckError(CheckPhase.Region, subject.span, "readonly receiver must name the declared region")
    }
    if let present(error) = shape.error {
        let effect = node(parsed, error)
        let ty = try signature_type(store, sources, declarations, layouts, mounts[sources[owner].package_index], libraries,
            owner, effect, true, true, false, true)
        if store.effect_payload(ty).is_none() { throw unsupported_reason(effect.span, CheckReason.UnsupportedInterfaceMethodResult) }
        return present(ty)
    }
    none
}
