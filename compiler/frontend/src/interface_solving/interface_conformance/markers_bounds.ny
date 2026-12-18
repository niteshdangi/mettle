import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import nylon_foundation.Span
import nylon_syntax.{ NodeKind, SyntaxNode }
import nylon_types.{ DataType, Pointee, PointerAccess, ProductId, Scalar }
import nylon_types.store.records.TypeId
import nylon_types.TypeStore
import super.super.super.{ AssociatedEquality, AssociatedRequirement, CheckError, CheckPhase, CheckReason, Declarations, Enumeration, Function, FunctionId, NominalType, ProductState, SourceModule, annotation_nominal, child, function_attributes, name, node, nominal_bound, product_pointee, read_product_type, signature_type, source_file }
import super.super.super.syntax_access.{ unsupported_reason }
import super.super.interfaces
import super.{ AssociatedMarker, AssociatedMarkerRequirement, BorrowedAssociatedRequirement, InterfaceDefault }
import super.registration.{ require_interface_proof }

fn product_has_negative_marker(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    origin: ProductId, read marker_word: [u8]): bool {
    let owner = origin.module_index
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let module_mounts = read mounts[sources[owner].package_index]
    let scope = read declarations[owner]
    for pass in 0u8..2u8 {
        let extensions = if pass == 0u8 { scope.generic_extensions.as_slice() } else { scope.nominal_implementations.as_slice() }
        for ext in extensions {
            let item = node(parsed, ext.id)
            if !item.kind.is(NodeKind.NegativeExtension) { continue }
            let unsafe_impl = interfaces.unsafe_extension(bytes, parsed, ext)
            let binder_index = ext.offset + (unsafe_impl as u32)
            let has_binder = item.children.end - item.children.begin > binder_index &&
                node(parsed, child(parsed, item, binder_index)).kind.is(NodeKind.GenericParameters)
            let offset = binder_index + (has_binder as u32)
            if item.children.end - item.children.begin <= offset + 1u32 { continue }
            let bound = node(parsed, child(parsed, item, offset + 1u32))
            if read bytes[bound.span.begin as usize..bound.span.end as usize] != marker_word { continue }
            let target = node(parsed, child(parsed, item, offset))
            let head = if target.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, target, 0u32)) } else { target }
            if !head.kind.is(NodeKind.TypeName) { continue }
            if let success(present(NominalType.Product(product))) = capture annotation_nominal(sources,
                declarations, module_mounts, libraries, owner, head), product.is(origin) {
                return true
            }
        }
    }
    false
}

fn product_is_thread_safe(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    product: ProductId, read marker_word: [u8]): bool {
    var pending = List<ProductId>()
    pending.push(product)
    var seen = Set<(usize, usize)>()
    while let present(id) = pending.pop() {
        if !seen.insert((id.module_index, id.index)) { continue }
        let header = read declarations[id.module_index].products[id.index]
        let origin = if let present(app) = header.application.as_view() { app.origin } else { id }
        if product_has_negative_marker(sources, declarations, mounts, libraries, origin, marker_word) {
            return false
        }
        if let present(app) = header.application.as_view() {
            for arg in app.arguments.as_slice() {
                if let present(Pointee.Product(nested)) = store.identity_pointee(arg) {
                    pending.push(nested)
                }
            }
        }
    }
    true
}

pub parent fn pointee_satisfies_marker(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    pt: Pointee, marker: AssociatedMarker): bool {
    let empty_assumptions = List<TypeId>()
    match marker {
        AssociatedMarker.Copy => match pt {
            Pointee.Scalar(_) | Pointee.Array(_) | Pointee.Optional(_) => true,
            Pointee.Product(p) => {
                if !declarations[p.module_index].products[p.index].copyable { return false }
                if let present(tid) = store.product_id_type(p) { store.is_copy(tid) } else { true }
            },
            Pointee.Enumeration(e) => declarations[e.module_index].enumerations[e.index].copyable,
            Pointee.Store(tid) => store.is_copy(tid)
        },
        AssociatedMarker.Sized => match pt {
            Pointee.Product(p) => {
                if let present(tid) = store.product_id_type(p) { store.is_sized(tid, empty_assumptions.as_slice()) } else { true }
            },
            Pointee.Store(tid) => store.is_sized(tid, empty_assumptions.as_slice()),
            _ => true
        },
        AssociatedMarker.Unpin => match pt {
            Pointee.Product(p) => {
                if let present(tid) = store.product_id_type(p) { store.is_unpin(tid) } else { true }
            },
            Pointee.Store(tid) => store.is_unpin(tid),
            _ => true
        },
        AssociatedMarker.Transferable => match pt {
            Pointee.Product(p) => product_is_thread_safe(store, sources, declarations, mounts, libraries, p, b"Transferable"),
            _ => true
        },
        AssociatedMarker.Shareable => match pt {
            Pointee.Product(p) => product_is_thread_safe(store, sources, declarations, mounts, libraries, p, b"Shareable"),
            _ => true
        }
    }
}

fn associated_member_span(read sources: List<SourceModule>, owner: usize, members: SyntaxNode, read assoc_name: [u8], fallback: Span): Span {
    if assoc_name.is_empty() { return fallback }
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    for pos in members.children.begin..members.children.end {
        let member = node(parsed, parsed.children[pos as usize])
        if !member.kind.is(NodeKind.AssociatedType) || member.children.begin >= member.children.end { continue }
        let ident = node(parsed, child(parsed, member, 0u32))
        if let success(sp) = capture name(bytes, parsed, ident), sp.as_slice() == assoc_name {
            return member.span
        }
    }
    fallback
}

internal fn check_associated_bounds(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    var pending = Map<(usize, usize), List<AssociatedRequirement>>()
    var pending_markers = Map<(usize, usize), List<AssociatedMarkerRequirement>>()
    var pending_borrowed = Map<(usize, usize), List<BorrowedAssociatedRequirement>>()
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let module_mounts = read mounts[sources[owner].package_index]
        let table = read declarations[owner].interfaces
        for index in 0usize..table.declaration_count() {
            let annotations = table.associated_bounds(index)
            if annotations.is_empty() { continue }
            var requirements = List<AssociatedRequirement>()
            var markers = List<AssociatedMarkerRequirement>()
            var borrowed_reqs = List<BorrowedAssociatedRequirement>()
            for (slot, id) in annotations {
                let bounds = node(parsed, id)
                for position in bounds.children.begin..bounds.children.end {
                    let bound = node(parsed, parsed.children[position as usize])
                    if bound.kind.is(NodeKind.TypeName) && bound.children.end - bound.children.begin == 1u32 {
                        let spelling = read bytes[bound.span.begin as usize..bound.span.end as usize]
                        if spelling == b"unsized" || spelling == b"Static" { continue }
                        if spelling == b"Copy" { markers.push(AssociatedMarkerRequirement(slot, AssociatedMarker.Copy)); continue }
                        if spelling == b"Transferable" { markers.push(AssociatedMarkerRequirement(slot, AssociatedMarker.Transferable)); continue }
                        if spelling == b"Shareable" { markers.push(AssociatedMarkerRequirement(slot, AssociatedMarker.Shareable)); continue }
                        if spelling == b"Sized" { markers.push(AssociatedMarkerRequirement(slot, AssociatedMarker.Sized)); continue }
                        if spelling == b"Unpin" { markers.push(AssociatedMarkerRequirement(slot, AssociatedMarker.Unpin)); continue }
                    }
                    if bound.kind.is(NodeKind.TypeName) {
                        let contract = try nominal_bound(sources, declarations, module_mounts, libraries, owner, bound)
                        requirements.push(AssociatedRequirement(slot, contract, Map<usize, AssociatedEquality>()))
                        continue
                    }
                    if !bound.kind.is(NodeKind.TypeApply) { throw unsupported_reason(bound.span, CheckReason.UnsupportedAssociatedBound) }
                    let head = node(parsed, child(parsed, bound, 0u32))
                    if !head.kind.is(NodeKind.TypeName) { throw unsupported_reason(head.span, CheckReason.UnsupportedAssociatedBoundTarget) }
                    let present(NominalType.Interface(contract)) = try annotation_nominal(sources, declarations,
                        module_mounts, libraries, owner, head) else { throw CheckError(CheckPhase.Name, head.span, "unresolved interface") }
                    let required = read declarations[contract.module_index].interfaces
                    let arguments = node(parsed, child(parsed, bound, 1u32))
                    var equalities = Map<usize, AssociatedEquality>()
                    var positional_generic = false
                    for at in arguments.children.begin..arguments.children.end {
                        let argument = node(parsed, parsed.children[at as usize])
                        if argument.kind.is(NodeKind.TypeArgument) && argument.operation.is_none() &&
                            argument.children.end - argument.children.begin == 1u32 {
                            positional_generic = true
                            continue
                        }
                        let (member, value) = try required.associated_equality(contract.index, bytes, parsed, argument)
                        if value.kind.is(NodeKind.TypeSources) || value.kind.is(NodeKind.TypeBorrow) {
                            borrowed_reqs.push(BorrowedAssociatedRequirement(slot, contract, member))
                            positional_generic = true
                            continue
                        }
                        let equality = if let present(subject) = try table.associated_projection(index, bytes, parsed, value) {
                            AssociatedEquality.Associated(subject)
                        } else { AssociatedEquality.Concrete(try product_pointee(sources, declarations, module_mounts,
                            libraries, owner, none, value)) }
                        if equalities.insert(member, equality).is_present() {
                            throw CheckError(CheckPhase.Type, argument.span, "duplicate associated type equality")
                        }
                    }
                    if !positional_generic {
                        requirements.push(AssociatedRequirement(slot, contract, take equalities))
                    }
                }
            }
            if !requirements.is_empty() { let _ = pending.insert((owner, index), take requirements) }
            if !markers.is_empty() { let _ = pending_markers.insert((owner, index), take markers) }
            if !borrowed_reqs.is_empty() { let _ = pending_borrowed.insert((owner, index), take borrowed_reqs) }
        }
    }
    if pending.is_empty() && pending_markers.is_empty() && pending_borrowed.is_empty() { return }
    for decl_index in 0usize..declarations.len() {
        for implementation in declarations[decl_index].implementations.as_slice() {
            let definition = implementation.definition
            let table = read declarations[definition.module_index].interfaces
            if let present(markers) = pending_markers.get((definition.module_index, definition.index)) {
                for req in markers.as_slice() {
                    let pt = table.associated_type(implementation.index, req.slot)
                    if !pointee_satisfies_marker(store, sources, declarations, mounts, libraries, pt, req.marker) {
                        let assoc_name = table.associated_name(definition.index, req.slot)
                        let err_span = associated_member_span(sources, decl_index, implementation.members,
                            assoc_name.as_slice(), implementation.span)
                        let msg = match req.marker {
                            AssociatedMarker.Copy => "associated type does not satisfy Copy bound",
                            AssociatedMarker.Transferable => "associated type does not satisfy Transferable bound",
                            AssociatedMarker.Shareable => "associated type does not satisfy Shareable bound",
                            AssociatedMarker.Sized => "associated type does not satisfy Sized bound",
                            AssociatedMarker.Unpin => "associated type does not satisfy Unpin bound"
                        }
                        throw CheckError(CheckPhase.Type, err_span, msg)
                    }
                }
            }
            if let present(borrowed_reqs) = pending_borrowed.get((definition.module_index, definition.index)) {
                for req in borrowed_reqs.as_slice() {
                    let target = match table.associated_type(implementation.index, req.slot) {
                        Pointee.Product(product) => interfaces.Target.Product(product),
                        Pointee.Scalar(scalar) => interfaces.Target.Scalar(scalar),
                        Pointee.Enumeration(id) => interfaces.Target.Enumeration(id),
                        _ => { continue }
                    }
                    let req_table = read declarations[req.contract.module_index].interfaces
                    let present(req_inst) = req_table.instance_index_for(req.contract.index, target) else {
                        throw CheckError(CheckPhase.Type, implementation.span, "associated item does not satisfy its interface bounds")
                    }
                    if !req_table.associated_is_borrowed(req_inst, req.member_slot) {
                        throw CheckError(CheckPhase.Type, implementation.span, "associated item does not satisfy its interface bounds")
                    }
                }
            }
            let present(requirements) = pending.get((definition.module_index, definition.index)) else { continue }
            for requirement in requirements.as_slice() {
                let bound = requirement.contract
                let target = match table.associated_type(implementation.index, requirement.slot) {
                    Pointee.Product(product) => interfaces.Target.Product(product),
                    Pointee.Scalar(scalar) => interfaces.Target.Scalar(scalar),
                    Pointee.Enumeration(id) => interfaces.Target.Enumeration(id),
                    _ => { throw unsupported_reason(implementation.span, CheckReason.UnsupportedAssociatedRequirementTarget) }
                }
                var equalities = Map<usize, Pointee>()
                for equality in requirement.equalities {
                    let ty = match equality.value {
                        AssociatedEquality.Associated(slot) => table.associated_type(implementation.index, slot),
                        AssociatedEquality.Concrete(ty) => ty
                    }
                    let _ = equalities.insert(equality.key, ty)
                }
                try require_interface_proof(store, sources, declarations, layouts, libraries, bound, target, equalities, implementation.span)
            }
        }
    }
}

pub parent fn abstract_scalar_signature(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    definition: interfaces.InterfaceId, instance: usize, target: interfaces.Target,
    read contract: interfaces.AbstractReadMethod): (List<DataType>, DataType) throws CheckError {
    let owner = definition.module_index
    let source = source_file(sources, owner)
    let annotation = node(source.syntax, contract.shape.result)
    let subject_pointee = target.pointee()
    let subject_param = match target {
        interfaces.Target.Scalar(Scalar.Never) => DataType.from_scalar(Scalar.Never),
        interfaces.Target.Scalar(scalar) => if contract.shape.receiver_mode as u32 == interfaces.Receiver.Mut as u32 {
            store.place(Pointee.Scalar(scalar), PointerAccess.Mut)
        } else { store.place(Pointee.Scalar(scalar), PointerAccess.Read) },
        interfaces.Target.Product(product) => if contract.shape.receiver_mode as u32 == interfaces.Receiver.Mut as u32 {
            store.place(Pointee.Product(product), PointerAccess.Mut)
        } else { read_product_type(store, product, layouts[product.module_index][product.index]) },
        interfaces.Target.Enumeration(id) => {
            if declarations[id.module_index].enumerations[id.index].copyable { store.enumeration_data(id) }
            else { store.place(Pointee.Enumeration(id), PointerAccess.Read) }
        }
    }
    let arguments = declarations[owner].interfaces.instance_arguments(instance)
    let has_receiver = contract.shape.receiver_mode as u32 != interfaces.Receiver.Static as u32
    var parameters = with_capacity<DataType>(contract.parameters.len() + (has_receiver as usize))
    if has_receiver { parameters.push(subject_param) }
    for slot in contract.parameters.as_slice() {
        let argument = if slot == arguments.len() { subject_pointee } else { arguments[slot] }
        let param = match argument {
            Pointee.Scalar(Scalar.Never) => DataType.from_scalar(Scalar.Never),
            Pointee.Scalar(scalar) => store.place(Pointee.Scalar(scalar), PointerAccess.Read),
            Pointee.Product(product) => read_product_type(store, product, layouts[product.module_index][product.index]),
            Pointee.Enumeration(id) if !declarations[id.module_index].enumerations[id.index].copyable => store.place(Pointee.Enumeration(id), PointerAccess.Read),
            _ => store.pointee_value_type(argument)
        }
        parameters.push(param)
    }
    let result = if annotation.kind.is(NodeKind.TypeName) &&
        read source.bytes[annotation.span.begin as usize..annotation.span.end as usize] == b"Self" {
        match target {
            interfaces.Target.Scalar(scalar) => DataType.from_scalar(scalar),
            interfaces.Target.Product(product) => store.product_data(product),
            interfaces.Target.Enumeration(id) => store.enumeration_data(id)
        }
    } else {
        try signature_type(store, sources, declarations, layouts, mounts[sources[owner].package_index], libraries,
            owner, annotation, true, true, false, true)
    }
    (take parameters, result)
}

internal fn implement_abstract_scalar(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    owner: usize, read implementation: interfaces.Implementation,
    read contracts: Map<List<u8>, interfaces.AbstractReadMethod>, mut functions: List<Function>,
    mut scopes: List<Map<List<u8>, usize>>, mut defaults: List<InterfaceDefault>
): Map<List<u8>, FunctionId> throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let module_mounts = read mounts[sources[owner].package_index]
    let subject_type = match implementation.target {
        interfaces.Target.Scalar(scalar) => DataType.from_scalar(scalar),
        interfaces.Target.Product(product) => store.product_data(product),
        interfaces.Target.Enumeration(id) => store.enumeration_data(id)
    }
    var methods = Map<List<u8>, FunctionId>()
    for position in implementation.members.children.begin..implementation.members.children.end {
        let id = parsed.children[position as usize]
        let member = node(parsed, id)
        if member.kind.is(NodeKind.AssociatedType) || member.kind.is(NodeKind.Constant) { continue }
        let shape = try interfaces.method_shape(bytes, parsed, member)
        let present(contract) = contracts.get(shape.name) else {
            throw CheckError(CheckPhase.Type, member.span, "method is not declared by this interface")
        }
        let mismatch = CheckError(CheckPhase.Type, member.span, "method signature does not match the interface")
        if shape.receiver_mode as u32 != contract.shape.receiver_mode as u32 || shape.unsafe_call ||
            shape.receiver_annotation.is_present() != contract.shape.receiver_annotation.is_present() || shape.region_binder.is_present() || shape.type_binder.is_present() ||
            shape.error.is_present() || shape.constraints.is_present() || shape.parameters.len() != contract.parameters.len() {
            throw mismatch
        }
        let (parameters, expected) = try abstract_scalar_signature(store, sources, declarations, layouts, mounts, libraries,
            implementation.definition, implementation.index, implementation.target, contract)
        let param_offset = if contract.shape.receiver_mode as u32 == interfaces.Receiver.Static as u32 { 0usize } else { 1usize }
        for index in 0usize..shape.parameters.len() {
            let parameter = node(parsed, shape.parameters[index])
            let present(operation) = parameter.operation else { throw mismatch }
            let span = parsed.tokens[operation as usize].span
            let mode = read bytes[span.begin as usize..span.end as usize]
            if (mode != b"read" && mode != b"take" && mode != b"mut") ||
                parameter.children.end - parameter.children.begin != 2u32 { throw mismatch }
            let ty = node(parsed, child(parsed, parameter, 1u32))
            let actual = if read bytes[ty.span.begin as usize..ty.span.end as usize] == b"Self" { subject_type }
                else if read bytes[ty.span.begin as usize..ty.span.end as usize] == b"Never" { DataType.from_scalar(Scalar.Never) }
                else { try signature_type(store, sources, declarations, layouts, module_mounts, libraries, owner, ty, true, false, true, true) }
            let place = if mode == b"take" {
                if let present(scalar) = actual.scalar() {
                    if scalar.has_scalar_storage() { store.place(Pointee.Scalar(scalar), PointerAccess.Read) } else { actual }
                } else if let present(product) = store.product_of(actual) {
                    read_product_type(store, product, layouts[product.module_index][product.index])
                } else { actual }
            } else {
                if let present(scalar) = actual.scalar() {
                    if scalar.is(Scalar.Never) { actual } else { store.place(Pointee.Scalar(scalar), PointerAccess.Read) }
                } else if let present(product) = store.product_of(actual) {
                    read_product_type(store, product, layouts[product.module_index][product.index])
                } else if let present(id) = store.enumeration_of(actual) {
                    if !declarations[id.module_index].enumerations[id.index].copyable { store.place(Pointee.Enumeration(id), PointerAccess.Read) }
                    else { actual }
                } else if let present(product) = store.read_byte_product_of(actual) {
                    store.read_byte_product(product)
                } else { throw mismatch }
            }
            if !parameters[index + param_offset].is(place) { throw mismatch }
        }
        let annotation = node(parsed, shape.result)
        let result = try signature_type(store, sources, declarations, layouts, module_mounts, libraries, owner, annotation, true, true, false, true)
        let present(body) = shape.body else { throw mismatch }
        if !result.is(expected) { throw mismatch }
        let (hint, tracking) = try function_attributes(bytes, parsed, member, shape.attributes)
        if methods.insert(take shape.name, FunctionId(owner, functions.len())).is_present() {
            throw CheckError(CheckPhase.Name, member.span, "duplicate implementation method")
        }
        functions.push(Function(id, body, result, take parameters, false, 0usize, hint, false, tracking,
            none, none, none, none, List<usize>()))
        scopes.push(take shape.locals)
    }
    let entry_names = interfaces.source_ordered_names(contracts)
    for entry_position in 0usize..entry_names.len() {
        let present(method) = contracts.get(entry_names[entry_position]) else { continue }
        if methods.contains_key(method.shape.name) { continue }
        if method.shape.body.is_none() {
            throw CheckError(CheckPhase.Type, implementation.span, "implementation is missing an interface method")
        }
        defaults.push(InterfaceDefault(implementation.definition, implementation.index, implementation.target, method.declaration, false))
    }
    methods
}
