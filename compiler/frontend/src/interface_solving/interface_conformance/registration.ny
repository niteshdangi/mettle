import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List }
import nylon_foundation.Span
import nylon_syntax.{ NodeKind, SyntaxNode }
import nylon_types.{ DataType, Pointee, Scalar }
import nylon_types.TypeStore
import super.super.super.declaration.declaration_syntax.scalar_array_annotation
import super.super.super.{ CheckError, CheckPhase, CheckReason, Declarations, Enumeration, NominalType, ProductState, SourceModule, annotation_nominal, atomic_scalar_field, child, declared_module, generic_type_argument, has_byte_tail, inside_module, name, node, nominal_bound, owned_product_value, product_pointee, signature_type, source_file }
import super.super.super.syntax_access.{ unsupported_reason }
import super.super.interfaces
import super.{ UnwindMarker }

fn unwind_marker(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read libraries: Map<List<u8>, usize>, contract: interfaces.InterfaceId): UnwindMarker? {
    let present(core) = libraries.get(b"core".to_vec()) else { return none }
    let present(marker) = declared_module(sources, *core, b"marker".to_vec()) else { return none }
    if marker.index != contract.module_index { return none }
    let names = read declarations[marker.index].type_names
    if let present(found) = names.get(b"UnwindSafe".to_vec()),
        let NominalType.Interface(id) = *found, id.index == contract.index {
        return present(UnwindMarker.UnwindSafe)
    }
    if let present(found) = names.get(b"RefUnwindSafe".to_vec()),
        let NominalType.Interface(id) = *found, id.index == contract.index {
        return present(UnwindMarker.RefUnwindSafe)
    }
    none
}

pub parent fn core_interface_id(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read libraries: Map<List<u8>, usize>, read module_name: [u8], read iface_name: [u8]): interfaces.InterfaceId? {
    let present(core) = libraries.get(b"core".to_vec()) else { return none }
    let present(module_id) = declared_module(sources, *core, module_name.to_vec()) else { return none }
    if let present(found) = declarations[module_id.index].type_names.get(iface_name.to_vec()),
        let NominalType.Interface(id) = *found {
        return present(id)
    }
    none
}

internal fn require_interface_proof(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read libraries: Map<List<u8>, usize>, contract: interfaces.InterfaceId,
    target: interfaces.Target, read equalities: Map<usize, Pointee>, span: Span,
    take positional: List<Pointee> = List<Pointee>()): Unit throws CheckError {
    let present(marker) = unwind_marker(sources, declarations, libraries, contract) else {
        if equalities.is_empty() && positional.len() == 1usize {
            if let present(from_id) = core_interface_id(sources, declarations, libraries, b"convert", b"From"),
                from_id.module_index == contract.module_index && from_id.index == contract.index,
                interfaces.same_associated_type(target.pointee(), positional[0usize]) {
                return
            }
            if let present(into_id) = core_interface_id(sources, declarations, libraries, b"convert", b"Into"),
                into_id.module_index == contract.module_index && into_id.index == contract.index {
                if interfaces.same_associated_type(target.pointee(), positional[0usize]) { return }
                if let present(from_id) = core_interface_id(sources, declarations, libraries, b"convert", b"From") {
                    let into_target: interfaces.Target? = match positional[0usize] {
                        Pointee.Product(p) => present(interfaces.Target.Product(p)),
                        Pointee.Scalar(s) => present(interfaces.Target.Scalar(s)),
                        Pointee.Enumeration(e) => present(interfaces.Target.Enumeration(e)),
                        _ => none
                    }
                    if let present(it) = into_target,
                        (capture declarations[from_id.module_index].interfaces.require_instance(
                            from_id.index, it, equalities, span, alloc.vec.from_array([target.pointee()]))).is_success() {
                        return
                    }
                }
            }
        }
        if let interfaces.Target.Product(product) = target,
            let present(coro_info) = declarations[product.module_index].coroutines.get(product.index),
            let present(future_id) = core_interface_id(sources, declarations, libraries, b"future", b"Future"),
            future_id.module_index == contract.module_index && future_id.index == contract.index {
            if equalities.is_empty() { return }
            let (_, _, output_ty) = *coro_info
            let output_pt = store.pointee_form(output_ty.id())
            if equalities.len() == 1usize,
                let success(out_slot) = capture declarations[future_id.module_index].interfaces.associated_index(future_id.index, b"Output".to_vec(), span) {
                if let present(expected_out) = equalities.get(out_slot),
                    interfaces.same_associated_type(output_pt, *expected_out) {
                    return
                }
            }
        }
        try declarations[contract.module_index].interfaces.require_instance(contract.index, target, equalities, span, take positional)
        return
    }
    if !equalities.is_empty() { throw unsupported_reason(span, CheckReason.UnsupportedUnwindEqualities) }
    let interfaces.Target.Product(product) = target else { return }
    let bit = marker.bit()
    let core = *libraries.get(b"core".to_vec()).or_panic()
    var pending = alloc.vec.from_array([product])
    var seen = Set<(usize, usize)>()
    while let present(id) = pending.pop() {
        if !seen.insert((id.module_index, id.index)) { continue }
        let header = read declarations[id.module_index].products[id.index]
        let origin = if let present(application) = header.application.as_view() { application.origin } else { id }
        if (declarations[origin.module_index].products[origin.index].unwind_denials & bit) != 0u8 {
            let message = match marker {
                UnwindMarker.UnwindSafe => "unsatisfied interface bound 'core.marker.UnwindSafe'",
                UnwindMarker.RefUnwindSafe => "unsatisfied interface bound 'core.marker.RefUnwindSafe'"
            }
            throw CheckError(CheckPhase.Type, span, message)
        }
        let state = read layouts[id.module_index][id.index]
        if state.layout.is_none() || header.application.is_present() || !header.regions.is_empty() ||
            !header.members.kind.is(NodeKind.Members) || inside_module(sources, id.module_index, core) {
            throw unsupported_reason(span, CheckReason.UnsupportedUnwindProduct)
        }
        for field in state.fields.as_slice() {
            let ftid = field.field_type.id()
            let dt = DataType.Store(ftid)
            if dt.scalar().is_present() {
            } else if let present(child) = store.product_of(dt) {
                pending.push(child)
            } else { throw unsupported_reason(span, CheckReason.UnsupportedUnwindField) }
        }
    }
}

internal fn interface_application(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, owner: usize,
    contract: SyntaxNode): (interfaces.InterfaceId, List<Pointee>) throws CheckError {
    let parsed = read source_file(sources, owner).syntax
    let head = if contract.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, contract, 0u32)) } else { contract }
    if !head.kind.is(NodeKind.TypeName) { throw unsupported_reason(head.span, CheckReason.UnsupportedInterfaceApplicationHead) }
    let present(NominalType.Interface(bound)) = try annotation_nominal(sources, declarations,
        mounts, libraries, owner, head) else { throw CheckError(CheckPhase.Name, head.span, "unresolved interface") }
    var supplied = List<Pointee>()
    if contract.kind.is(NodeKind.TypeApply) {
        let bytes = source_file(sources, owner).bytes.as_slice()
        let arguments = node(parsed, child(parsed, contract, 1u32))
        for offset in arguments.children.begin..arguments.children.end {
            let raw = node(parsed, parsed.children[offset as usize])
            if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
            if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 { continue }
            let argument = try generic_type_argument(parsed, parsed.children[offset as usize])
            if argument.kind.is(NodeKind.TypeName) &&
                read bytes[argument.span.begin as usize..argument.span.end as usize] == b"Never" {
                supplied.push(Pointee.Scalar(Scalar.Never))
            } else if argument.kind.is(NodeKind.TypeSources) || argument.kind.is(NodeKind.TypeBorrow) ||
                argument.kind.is(NodeKind.TypeSlice) || argument.kind.is(NodeKind.TypeErased) {
                supplied.push(Pointee.Scalar(Scalar.U8))
            } else if argument.kind.is(NodeKind.TypeName),
                let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts, libraries, owner, argument) {
                supplied.push(Pointee.Scalar(Scalar.U8))
            } else if argument.kind.is(NodeKind.TypeApply),
                let present(product_ref) = declarations[owner].product_applications.get(argument.span.begin) {
                supplied.push(Pointee.Product(*product_ref))
            } else {
                supplied.push(try product_pointee(sources, declarations, mounts, libraries, owner, none, argument))
            }
        }
    }
    (bound, take supplied)
}

internal fn require_text_interface_proof(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, bound: interfaces.InterfaceId,
    span: Span): Unit throws CheckError {
    let package_index = sources[bound.module_index].package_index
    for owner in 0usize..sources.len() {
        if sources[owner].package_index != package_index { continue }
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let scope = read mounts[package_index]
        for extension in declarations[owner].nominal_implementations.as_slice() {
            let item = node(parsed, extension.id)
            if item.kind.is(NodeKind.NegativeExtension) { continue }
            let offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
            let annotation = node(parsed, child(parsed, item, offset))
            if !annotation.kind.is(NodeKind.TypeName) { continue }
            if let success(present(NominalType.Text)) = capture annotation_nominal(sources, declarations,
                scope, libraries, owner, annotation) {
                let contract = node(parsed, child(parsed, item, offset + 1u32))
                if contract.kind.is(NodeKind.TypeName),
                    let success(found) = capture nominal_bound(sources, declarations, scope, libraries, owner, contract),
                    found.module_index == bound.module_index && found.index == bound.index { return }
            }
        }
    }
    throw CheckError(CheckPhase.Type, span, "Text does not implement this interface")
}

pub parent fn require_implementation_owner(read sources: List<SourceModule>, read libraries: Map<List<u8>, usize>,
    package_index: usize, owned_here: bool, contract_owner: usize, span: Span): Unit throws CheckError {
    let contract_package = sources[contract_owner].package_index
    if owned_here || contract_package == package_index { return }
    var native_owner = false
    var native_contract = false
    for root in libraries {
        let root_package = sources[root.value].package_index
        native_owner = native_owner || root_package == package_index
        native_contract = native_contract || root_package == contract_package
    }
    if !native_owner || !native_contract {
        throw CheckError(CheckPhase.Type, span, "orphan interface implementation has no local owner")
    }
}

internal fn register_nominal_implementations(read store: nylon_types.TypeStore, read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let package_index = sources[owner].package_index
        let module_mounts = read mounts[package_index]
        for index in 0usize..declarations[owner].nominal_implementations.len() {
            let extension = declarations[owner].nominal_implementations[index]
            let item = node(parsed, extension.id)
            let marked_unsafe = interfaces.unsafe_extension(bytes, parsed, extension)
            let offset = extension.offset + (marked_unsafe as u32)
            let annotation = node(parsed, child(parsed, item, offset))
            if item.kind.is(NodeKind.NegativeExtension) {
                if item.children.end - item.children.begin != offset + 2u32 { throw unsupported_reason(item.span, CheckReason.UnsupportedNegativeExtensionShape) }
                let contract = node(parsed, child(parsed, item, offset + 1u32))
                if contract.kind.is(NodeKind.TypeName) && contract.children.end - contract.children.begin == 1u32 {
                    let marker = read bytes[contract.span.begin as usize..contract.span.end as usize]
                    if marker == b"Transferable" || marker == b"Shareable" || marker == b"Copy" || marker == b"Sized" ||
                        marker == b"Unpin" || marker == b"Freeze" || marker == b"Thin" {
                        continue
                    }
                }
                let bound = try nominal_bound(sources, declarations, module_mounts, libraries, owner, contract)
                let present(marker) = unwind_marker(sources, declarations, libraries, bound) else { throw unsupported_reason(item.span, CheckReason.UnsupportedNegativeExtensionMarker) }
                if marked_unsafe {
                    throw CheckError(CheckPhase.Type, item.span, "negative unwind marker declarations are safe")
                }
                let Pointee.Product(product) = try product_pointee(sources, declarations, module_mounts, libraries,
                    owner, none, annotation) else {
                    throw CheckError(CheckPhase.Type, annotation.span, "negative unwind marker requires a local nominal product")
                }
                if sources[product.module_index].package_index != package_index {
                    throw CheckError(CheckPhase.Type, item.span, "unwind marker declaration must belong to the type's package")
                }
                let header = mut declarations[product.module_index].products[product.index]
                if header.application.is_present() || !header.parameters.is_empty() ||
                    header.members.kind.is(NodeKind.TypeTuple) { throw unsupported_reason(annotation.span, CheckReason.UnsupportedUnwindTarget) }
                let bit = marker.bit()
                if (header.unwind_denials & bit) != 0u8 {
                    throw CheckError(CheckPhase.Type, item.span, "overlapping unwind marker declarations")
                }
                header.unwind_denials = header.unwind_denials | bit
                continue
            }
            let total = item.children.end - item.children.begin
            let has_constraints = total == offset + 4u32 &&
                node(parsed, child(parsed, item, offset + 2u32)).kind.is(NodeKind.Constraints)
            if total != offset + 3u32 && !has_constraints { throw unsupported_reason(item.span, CheckReason.UnsupportedNominalExtensionShape) }
            if annotation.kind.is(NodeKind.TypeSlice) || annotation.kind.is(NodeKind.TypeBorrow) { continue }
            if annotation.kind.is(NodeKind.TypeSources) && annotation.children.begin < annotation.children.end &&
                node(parsed, child(parsed, annotation, 0u32)).kind.is(NodeKind.TypeBorrow) {
                continue
            }
            if (try atomic_scalar_field(sources, declarations, module_mounts, libraries, owner, annotation)).is_present() {
                continue
            }
            if annotation.kind.is(NodeKind.TypeName),
                let present(NominalType.Text) = try annotation_nominal(sources, declarations, module_mounts, libraries, owner, annotation) {
                continue
            }
            let pointee = if annotation.kind.is(NodeKind.TypeName) &&
                read bytes[annotation.span.begin as usize..annotation.span.end as usize] == b"Never" {
                Pointee.Scalar(Scalar.Never)
            } else {
                try product_pointee(sources, declarations, module_mounts, libraries, owner, none, annotation)
            }
            let (target, receiver_product, byte_tail, owned_here) = match pointee {
                Pointee.Scalar(scalar) => (interfaces.Target.Scalar(scalar), none, false, false),
                Pointee.Product(product) => {
                    let state = read layouts[product.module_index][product.index]
                    let tail = has_byte_tail(store, state)
                    if !state.value_eligible && !tail && state.layout.is_none() &&
                        !owned_product_value(store, declarations, layouts, product) { throw unsupported_reason(annotation.span, CheckReason.UnsupportedNominalExtensionTarget) }
                    (interfaces.Target.Product(product), present(product), tail,
                        sources[product.module_index].package_index == package_index)
                },
                Pointee.Enumeration(id) => (interfaces.Target.Enumeration(id), none, false,
                    sources[id.module_index].package_index == package_index),
                _ => { throw unsupported_reason(annotation.span, CheckReason.UnsupportedNominalExtensionTarget) }
            }
            let contract = node(parsed, child(parsed, item, offset + 1u32))
            if contract.kind.is(NodeKind.TypeName) && contract.children.end - contract.children.begin == 1u32 {
                let marker = read bytes[contract.span.begin as usize..contract.span.end as usize]
                if !marked_unsafe && marker == b"Transferable" {
                    throw CheckError(CheckPhase.Unsafe, item.span, "manual Transferable implementation requires an unsafe extend")
                }
                if !marked_unsafe && marker == b"Shareable" {
                    throw CheckError(CheckPhase.Unsafe, item.span, "manual Shareable implementation requires an unsafe extend")
                }
                if !marked_unsafe && marker == b"Unpin" {
                    throw CheckError(CheckPhase.Unsafe, item.span, "manual Unpin implementation requires an unsafe extend")
                }
                if marker == b"Transferable" || marker == b"Shareable" || marker == b"Copy" || marker == b"Sized" ||
                    marker == b"Unpin" || marker == b"Freeze" || marker == b"Thin" {
                    continue
                }
            }
            if contract.kind.is(NodeKind.TypeApply) {
                var non_pointee_arg = false
                let arguments = node(parsed, child(parsed, contract, 1u32))
                for arg_pos in arguments.children.begin..arguments.children.end {
                    let raw_arg = node(parsed, parsed.children[arg_pos as usize])
                    if raw_arg.kind.is(NodeKind.TypeRegionArgument) { continue }
                    if raw_arg.kind.is(NodeKind.TypeArgument) && raw_arg.children.end - raw_arg.children.begin == 2u32 { continue }
                    let argument = try generic_type_argument(parsed, parsed.children[arg_pos as usize])
                    if argument.kind.is(NodeKind.TypeSlice) {
                        non_pointee_arg = true
                        break
                    }
                    if argument.kind.is(NodeKind.TypeArray) {
                        if let failure(_) = capture scalar_array_annotation(bytes, parsed, argument) {
                            non_pointee_arg = true
                            break
                        }
                    }
                    if argument.kind.is(NodeKind.TypeName),
                        let present(NominalType.Text) = try annotation_nominal(sources, declarations, module_mounts, libraries, owner, argument) {
                        non_pointee_arg = true
                        break
                    }
                }
                if non_pointee_arg { continue }
            }
            let (bound, arguments) = try interface_application(sources, declarations, module_mounts, libraries, owner, contract)
            if unwind_marker(sources, declarations, libraries, bound).is_present() { throw unsupported_reason(contract.span, CheckReason.UnsupportedUnwindImplementation) }
            try require_implementation_owner(sources, libraries, package_index, owned_here, bound.module_index, item.span)
            let implementation = try declarations[bound.module_index].interfaces.register(bytes, parsed, extension,
                target, bound.module_index, present((bound.index, take arguments)))
            let definition = implementation.definition
            if byte_tail && declarations[definition.module_index].interfaces.sized_bound(definition.index) {
                throw CheckError(CheckPhase.Type, annotation.span, "interface implementation requires a Sized type")
            }
            let count = declarations[definition.module_index].interfaces.associated_count(definition.index)
            for slot in 0usize..count {
                let (assoc_scope, id) = if let present(did) = declarations[definition.module_index].interfaces.deferred_associated_type(implementation.index, slot) {
                    (owner, did)
                } else if let present((def_mod, did)) = declarations[definition.module_index].interfaces.deferred_associated_default(implementation.index, slot) {
                    (def_mod, did)
                } else {
                    continue
                }
                let assoc_src = source_file(sources, assoc_scope)
                let assoc_parsed = read assoc_src.syntax
                let assoc_bytes = assoc_src.bytes.as_slice()
                let assoc_mounts = read mounts[sources[assoc_scope].package_index]
                var annotation = node(assoc_parsed, id)
                while annotation.kind.is(NodeKind.TypeGroup) { annotation = node(assoc_parsed, child(assoc_parsed, annotation, 0u32)) }
                let ty = if read assoc_bytes[annotation.span.begin as usize..annotation.span.end as usize] == b"Self" {
                    match target {
                        interfaces.Target.Scalar(scalar) => Pointee.Scalar(scalar),
                        interfaces.Target.Product(product) => Pointee.Product(product),
                        interfaces.Target.Enumeration(id) => Pointee.Enumeration(id)
                    }
                } else if annotation.kind.is(NodeKind.TypeName) &&
                    read assoc_bytes[annotation.span.begin as usize..annotation.span.end as usize] == b"Never" {
                    Pointee.Scalar(Scalar.Never)
                } else if annotation.kind.is(NodeKind.TypeOutcome) || annotation.kind.is(NodeKind.TypeSources) ||
                    annotation.kind.is(NodeKind.TypeSlice) || annotation.kind.is(NodeKind.TypePointer) ||
                    annotation.kind.is(NodeKind.TypeBorrow) || annotation.kind.is(NodeKind.TypeErased) ||
                    annotation.kind.is(NodeKind.TypePinned) || annotation.kind.is(NodeKind.TypeCallable) ||
                    annotation.kind.is(NodeKind.TypeArray) {
                    Pointee.Scalar(Scalar.Unit)
                } else if annotation.kind.is(NodeKind.TypeName),
                    let present(NominalType.Text) = try annotation_nominal(sources, declarations, assoc_mounts, libraries, assoc_scope, annotation) {
                    Pointee.Scalar(Scalar.Unit)
                } else if annotation.kind.is(NodeKind.TypeOptional) {
                    let inner = node(assoc_parsed, child(assoc_parsed, annotation, 0u32))
                    if let success(pt) = capture product_pointee(sources, declarations, assoc_mounts, libraries, assoc_scope, receiver_product, inner) {
                        match pt {
                            Pointee.Scalar(s) => Pointee.Optional(nylon_types.CopyPayload.Scalar(s)),
                            Pointee.Product(p) => Pointee.Optional(nylon_types.CopyPayload.Product(p)),
                            Pointee.Enumeration(e) => Pointee.Optional(nylon_types.CopyPayload.Enumeration(e)),
                            Pointee.Store(tid) => Pointee.Optional(nylon_types.CopyPayload.Store(tid)),
                            _ => Pointee.Scalar(Scalar.Unit)
                        }
                    } else { Pointee.Scalar(Scalar.Unit) }
                } else { try product_pointee(sources, declarations, assoc_mounts, libraries, assoc_scope, receiver_product, annotation) }
                if declarations[definition.module_index].interfaces.associated_is_family(definition.index, slot) {
                    if let Pointee.Product(id) = ty {
                        let header = read declarations[id.module_index].products[id.index]
                        let state = read layouts[id.module_index][id.index]
                        if !header.regions.is_empty() || state.region_field.is_present() ||
                            (!state.value_eligible && !owned_product_value(store, declarations, layouts, id)) {
                            throw unsupported_reason(annotation.span, CheckReason.UnsupportedAssociatedFamilyProduct)
                        }
                    } else if let Pointee.Enumeration(id) = ty {
                        let header = read declarations[id.module_index].enumerations[id.index]
                        if !header.regions.is_empty() || !header.copyable { throw unsupported_reason(annotation.span, CheckReason.UnsupportedAssociatedFamilyEnumeration) }
                    }
                }
                declarations[definition.module_index].interfaces.resolve_associated_type(implementation.index, slot, ty)
            }
            let declared_consts = read declarations[definition.module_index].interfaces.constant_declarations(definition.index)
            if !declared_consts.is_empty() {
                let def_src = source_file(sources, definition.module_index)
                let def_parsed = read def_src.syntax
                let def_bytes = def_src.bytes.as_slice()
                let def_mounts = read mounts[sources[definition.module_index].package_index]
                let subject_dt = match target {
                    interfaces.Target.Scalar(scalar) => DataType.from_scalar(scalar),
                    interfaces.Target.Product(product) => store.product_data(product),
                    interfaces.Target.Enumeration(id) => store.enumeration_data(id)
                }
                for m_pos in implementation.members.children.begin..implementation.members.children.end {
                    let mid = parsed.children[m_pos as usize]
                    let mnode = node(parsed, mid)
                    if !mnode.kind.is(NodeKind.Constant) { continue }
                    var c_offset = 0u32
                    let c_children = mnode.children.end - mnode.children.begin
                    while c_offset < c_children {
                        let part = node(parsed, child(parsed, mnode, c_offset))
                        if !part.kind.is(NodeKind.Visibility) && !part.kind.is(NodeKind.Attribute) && !part.kind.is(NodeKind.Modifier) { break }
                        c_offset += 1u32
                    }
                    if c_offset + 1u32 >= c_children { continue }
                    let cname = try name(bytes, parsed, node(parsed, child(parsed, mnode, c_offset)))
                    let present(decl_ann_id) = declared_consts.get(cname) else { continue }
                    let decl_ann = node(def_parsed, *decl_ann_id)
                    let expected_dt = if read def_bytes[decl_ann.span.begin as usize..decl_ann.span.end as usize] == b"Self" { subject_dt }
                        else { try signature_type(store, sources, declarations, layouts, def_mounts, libraries, definition.module_index, decl_ann, true, false, true, true) }
                    let impl_ann = node(parsed, child(parsed, mnode, c_offset + 1u32))
                    // An unannotated `const VALUE = Other(1)` parses its value inside a DefaultValue node.
                    var impl_value = impl_ann
                    while impl_value.kind.is(NodeKind.DefaultValue) || impl_value.kind.is(NodeKind.Group) {
                        if impl_value.children.end == impl_value.children.begin { break }
                        impl_value = node(parsed, child(parsed, impl_value, 0u32))
                    }
                    // `const VALUE = Other(1)` has no annotation: a constructor of a local product names its type.
                    if c_offset + 2u32 >= c_children && impl_value.kind.is(NodeKind.Call) && impl_value.children.end > impl_value.children.begin {
                        let callee = node(parsed, child(parsed, impl_value, 0u32))
                        if callee.kind.is(NodeKind.Name), let present(expected_product) = store.product_of(expected_dt),
                            let success(spelled) = take capture name(bytes, parsed, callee),
                            let present(found_type) = declarations[owner].type_names.get(spelled),
                            let NominalType.Product(constructed) = *found_type {
                            if !constructed.is(expected_product) {
                                throw CheckError(CheckPhase.Type, mnode.span, "associated constant value does not match its declared type")
                            }
                            continue
                        }
                    }
                    let actual_dt = if read bytes[impl_ann.span.begin as usize..impl_ann.span.end as usize] == b"Self" { subject_dt }
                        else { try signature_type(store, sources, declarations, layouts, module_mounts, libraries, owner, impl_ann, true, false, true, true) }
                    if !expected_dt.is(actual_dt) {
                        throw CheckError(CheckPhase.Type, item.span, "associated constant type does not match its declaration")
                    }
                }
            }
            declarations[owner].implementations.push(take implementation)
        }
    }
}
