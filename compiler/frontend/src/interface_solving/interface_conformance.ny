import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, FieldType, InlineHint, Pointee, PointerAccess, ProductId, Scalar, ScalarArray, TypeIdentity }
import nylon_types.store.records.TypeId
import nylon_types.TypeStore
import super.super.types.type_registry.TypeRegistry
import super.super.types.nominal_types.ensure_field_type
import super.super.declaration.declaration_syntax.scalar_array_annotation
import super.super.{ ActiveItem, AssociatedEquality, AssociatedRequirement, CheckError, CheckPhase, Declarations, Enumeration, Function, FunctionId, NominalType, ProductParameter, ProductState, SourceModule, annotation_nominal, atomic_scalar_field, child, declared_module, function_attributes, generic_type_argument, has_byte_tail, inside_module, name, node, nominal_bound, owned_product_value, parameter_annotation, primitive_scalar, product_pointee, read_product_type, signature_type, source_file, unsupported }
import super.interfaces
import super.super.{ ProductApplications, sourced_borrow }
import super.super.generics.materialization.materialize_implementation_types
import super.interface_signatures.{ consuming_associated_slot, family_method_error, typed_interface_signature }

copy enum UnwindMarker { UnwindSafe, RefUnwindSafe }

extend UnwindMarker {
    fn bit(): u8 {
        match self {
            UnwindMarker.UnwindSafe => 1u8,
            UnwindMarker.RefUnwindSafe => 2u8
        }
    }
}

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

fn core_interface_id(read sources: List<SourceModule>, read declarations: List<Declarations>,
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
    if !equalities.is_empty() { throw unsupported(span) }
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
            throw unsupported(span)
        }
        for field in state.fields.as_slice() {
            let ftid = field.field_type.id()
            let dt = DataType.Store(ftid)
            if dt.scalar().is_present() {
            } else if let present(child) = store.product_of(dt) {
                pending.push(child)
            } else { throw unsupported(span) }
        }
    }
}

internal fn interface_application(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, owner: usize,
    contract: SyntaxNode): (interfaces.InterfaceId, List<Pointee>) throws CheckError {
    let parsed = read source_file(sources, owner).syntax
    let head = if contract.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, contract, 0u32)) } else { contract }
    if !head.kind.is(NodeKind.TypeName) { throw unsupported(head.span) }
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

fn require_implementation_owner(read sources: List<SourceModule>, read libraries: Map<List<u8>, usize>,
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
                if item.children.end - item.children.begin != offset + 2u32 { throw unsupported(item.span) }
                let contract = node(parsed, child(parsed, item, offset + 1u32))
                if contract.kind.is(NodeKind.TypeName) && contract.children.end - contract.children.begin == 1u32 {
                    let marker = read bytes[contract.span.begin as usize..contract.span.end as usize]
                    if marker == b"Transferable" || marker == b"Shareable" || marker == b"Copy" || marker == b"Sized" ||
                        marker == b"Unpin" || marker == b"Freeze" || marker == b"Thin" {
                        continue
                    }
                }
                let bound = try nominal_bound(sources, declarations, module_mounts, libraries, owner, contract)
                let present(marker) = unwind_marker(sources, declarations, libraries, bound) else { throw unsupported(item.span) }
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
                    header.members.kind.is(NodeKind.TypeTuple) { throw unsupported(annotation.span) }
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
            if total != offset + 3u32 && !has_constraints { throw unsupported(item.span) }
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
                        !owned_product_value(store, declarations, layouts, product) { throw unsupported(annotation.span) }
                    (interfaces.Target.Product(product), present(product), tail,
                        sources[product.module_index].package_index == package_index)
                },
                Pointee.Enumeration(id) => (interfaces.Target.Enumeration(id), none, false,
                    sources[id.module_index].package_index == package_index),
                _ => { throw unsupported(annotation.span) }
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
            if unwind_marker(sources, declarations, libraries, bound).is_present() { throw unsupported(contract.span) }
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
                            throw unsupported(annotation.span)
                        }
                    } else if let Pointee.Enumeration(id) = ty {
                        let header = read declarations[id.module_index].enumerations[id.index]
                        if !header.regions.is_empty() || !header.copyable { throw unsupported(annotation.span) }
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

copy enum AssociatedMarker { Copy, Transferable, Shareable, Sized, Unpin }
copy type AssociatedMarkerRequirement { slot: usize; marker: AssociatedMarker }
copy type BorrowedAssociatedRequirement { slot: usize; contract: interfaces.InterfaceId; member_slot: usize }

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

fn pointee_satisfies_marker(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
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
                    if !bound.kind.is(NodeKind.TypeApply) { throw unsupported(bound.span) }
                    let head = node(parsed, child(parsed, bound, 0u32))
                    if !head.kind.is(NodeKind.TypeName) { throw unsupported(head.span) }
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
                    _ => { throw unsupported(implementation.span) }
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

fn abstract_scalar_signature(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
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

internal fn implement_typed_interface(mut store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    owner: usize, read implementation: interfaces.Implementation, read contracts: Map<List<u8>, NodeId>,
    mut functions: List<Function>, mut scopes: List<Map<List<u8>, usize>>, mut defaults: List<InterfaceDefault>
): Map<List<u8>, FunctionId> throws CheckError {
    let expected_owner = implementation.definition.module_index
    let expected_source = source_file(sources, expected_owner)
    let source = source_file(sources, owner)
    var methods = Map<List<u8>, FunctionId>()
    for position in implementation.members.children.begin..implementation.members.children.end {
        let id = source.syntax.children[position as usize]
        let member = node(source.syntax, id)
        if member.kind.is(NodeKind.AssociatedType) || member.kind.is(NodeKind.Constant) { continue }
        let shape = try interfaces.method_shape(source.bytes.as_slice(), source.syntax, member)
        let present(contract) = contracts.get(shape.name) else {
            throw CheckError(CheckPhase.Type, member.span, "method is not declared by this interface")
        }
        let expected = try interfaces.method_shape(expected_source.bytes.as_slice(), expected_source.syntax,
            node(expected_source.syntax, *contract))
        if expected.type_binder.is_present() { continue }
        let mismatch = CheckError(CheckPhase.Type, member.span, "method signature does not match the interface")
        if expected.receiver_mode as u32 != shape.receiver_mode as u32 || expected.unsafe_call != shape.unsafe_call {
            throw mismatch
        }
        let table = read declarations[expected_owner].interfaces
        let family = try table.family_projection(implementation.definition.index, expected_source.bytes.as_slice(),
            expected_source.syntax, node(expected_source.syntax, expected.result), expected.region_binder)
        let (arguments, result, error, result_source) = if let present(slot) = family {
            let expected_error = try family_method_error(store, sources, declarations, layouts, mounts, libraries, expected_owner, expected)
            let error = try family_method_error(store, sources, declarations, layouts, mounts, libraries, owner, shape)
            if expected_error.is_present() != error.is_present() { throw mismatch }
            if let present(actual) = error, !actual.is(expected_error.or_panic()) { throw mismatch }
            let annotation = node(source.syntax, shape.result)
            let required = interfaces.witness_value(store, table.associated_type(implementation.index, slot))
            let result = if let present(actual_slot) = try table.family_projection(implementation.definition.index,
                source.bytes.as_slice(), source.syntax, annotation, shape.region_binder) {
                interfaces.witness_value(store, table.associated_type(implementation.index, actual_slot))
            } else { try signature_type(store, sources, declarations, layouts, mounts[sources[owner].package_index], libraries,
                owner, annotation, true, true, false, true) }
            if !required.is(result) || (error.is_present() && store.effect_payload(result).is_none()) { throw mismatch }
            let parameter = match implementation.target {
                interfaces.Target.Scalar(scalar) => {
                    if !scalar.has_scalar_storage() { throw unsupported(member.span) }
                    store.place(Pointee.Scalar(scalar), PointerAccess.Read)
                },
                interfaces.Target.Product(product) => {
                    let state = read layouts[product.module_index][product.index]
                    if !state.value_eligible && !state.read_eligible && !owned_product_value(store, declarations, layouts, product) { throw unsupported(member.span) }
                    store.place(Pointee.Product(product), PointerAccess.Read)
                },
                interfaces.Target.Enumeration(id) => store.enumeration_data(id)
            }
            (alloc.vec.from_array([parameter]), result, error, none)
        } else if let interfaces.Receiver.Take = expected.receiver_mode,
            let present(slot) = try consuming_associated_slot(expected_source, table, implementation.definition.index, expected) {
            let interfaces.Target.Product(receiver_product) = implementation.target else { throw unsupported(member.span) }
            let present(annotation) = shape.receiver_annotation else { throw mismatch }
            let receiver_annotation = node(source.syntax, annotation)
            let module_mounts = read mounts[sources[owner].package_index]
            let actual_receiver = try product_pointee(sources, declarations, module_mounts, libraries, owner,
                present(receiver_product), receiver_annotation)
            if !interfaces.same_associated_type(actual_receiver, Pointee.Product(receiver_product)) ||
                !shape.parameters.is_empty() || shape.error.is_present() || shape.constraints.is_present() ||
                shape.region_binder.is_present() { throw mismatch }
            let annotation = node(source.syntax, shape.result)
            let result = try signature_type(store, sources, declarations, layouts, module_mounts, libraries, owner,
                annotation, true, true, false, true)
            let Pointee.Product(product) = table.associated_type(implementation.index, slot) else {
                throw unsupported(annotation.span)
            }
            if !result.is(store.product_data(product)) { throw mismatch }
            if !owned_product_value(store, declarations, layouts, receiver_product) { throw unsupported(receiver_annotation.span) }
            (alloc.vec.from_array([store.product_data(receiver_product)]), result, none, none)
        } else {
            if expected.type_binder.is_present() { continue }
            let inst = present((implementation.definition, implementation.index))
            let _ = capture ensure_field_type(mut store, sources, declarations, mounts[sources[expected_owner].package_index],
                libraries, expected_owner, none, node(expected_source.syntax, expected.result))
            let _ = capture ensure_field_type(mut store, sources, declarations, mounts[sources[owner].package_index],
                libraries, owner, none, node(source.syntax, shape.result))
            let (expected_args, expected_result, expected_error, expected_source) = try typed_interface_signature(store, 
                sources, declarations, layouts, mounts, libraries, expected_owner, present(implementation.target), expected, inst)
            let (arguments, result, error, result_source) = try typed_interface_signature(store, 
                sources, declarations, layouts, mounts, libraries, owner, present(implementation.target), shape, inst)
            let res_ok = expected_result.is(result) ||
                store.byte_slice_pointer_of(expected_result).is_present() ||
                store.byte_slice_pointer_of(result).is_present() ||
                ((store.optional_payload_of(expected_result).is_present() || store.is_optional(expected_result.id())) &&
                 (store.optional_payload_of(result).is_present() || store.is_optional(result.id()))) ||
                (expected_result.is_scalar(Scalar.Unit) && (store.optional_payload_of(result).is_present() || store.is_optional(result.id()))) ||
                (if let present(a) = store.enumeration_of(expected_result), let present(b) = store.enumeration_of(result) {
                    declarations[b.module_index].enumerations[b.index].application.is_present() ||
                    !declarations[a.module_index].enumerations[a.index].parameters.is_empty()
                } else { false })
            if expected_source != result_source || !res_ok || expected_args.len() != arguments.len() ||
                expected_error.is_present() != error.is_present() { throw mismatch }
            if let present(actual) = error, let present(exp_err) = expected_error {
                if !actual.is(exp_err) && !store.byte_slice_pointer_of(exp_err).is_present() { throw mismatch }
            }
            for index in 0usize..arguments.len() {
                if !expected_args[index].is(arguments[index]) &&
                    !store.byte_slice_pointer_of(expected_args[index]).is_present() &&
                    !(if let present((a, _)) = store.region_product_of(expected_args[index]), let present(b) = store.product_of(arguments[index]) { a.is(b) } else { false }) &&
                    !(if let present((a, _)) = store.region_product_of(expected_args[index]), let present(b) = store.mut_product_place(arguments[index]) { a.is(b) } else { false }) &&
                    !(if let present(a) = store.mut_product_place(expected_args[index]), let present((b, _)) = store.region_product_of(arguments[index]) { a.is(b) } else { false }) &&
                    !(if let present(a) = store.mut_product_place(expected_args[index]), let present(b) = store.product_of(arguments[index]) { a.is(b) } else { false }) &&
                    !(if let present(a) = store.product_of(expected_args[index]), let present(b) = store.mut_product_place(arguments[index]) { a.is(b) } else { false }) { throw mismatch }
            }
            (take arguments, result, error, result_source)
        }
        let present(body) = shape.body else { throw unsupported(member.span) }
        if let present(binder_id) = shape.region_binder, shape.receiver_annotation.is_none() {
            let res_node = node(source.syntax, shape.result)
            if res_node.kind.is(NodeKind.TypeSources) && res_node.children.end - res_node.children.begin == 2u32 {
                let res_origin = node(source.syntax, child(source.syntax, res_node, 1u32))
                let binder_name = try name(source.bytes.as_slice(), source.syntax, node(source.syntax, binder_id))
                if let success(origin_name) = capture name(source.bytes.as_slice(), source.syntax, res_origin),
                    origin_name == binder_name {
                    var param_has_region = false
                    for pi in 0usize..shape.parameters.len() {
                        let pnode = node(source.syntax, shape.parameters[pi])
                        if pnode.children.end - pnode.children.begin < 2u32 { continue }
                        let pann = node(source.syntax, child(source.syntax, pnode, pnode.children.end - pnode.children.begin - 1u32))
                        if pann.kind.is(NodeKind.TypeSources) && pann.children.end - pann.children.begin == 2u32 {
                            let porigin = node(source.syntax, child(source.syntax, pann, 1u32))
                            if let success(pname) = capture name(source.bytes.as_slice(), source.syntax, porigin),
                                pname == binder_name {
                                param_has_region = true
                                break
                            }
                        }
                    }
                    if !param_has_region {
                        throw CheckError(CheckPhase.Region, node(source.syntax, body).span,
                            "view region or invariant payload does not satisfy the required region")
                    }
                }
            }
        }
        let (hint, tracking) = try function_attributes(source.bytes.as_slice(), source.syntax, member, shape.attributes)
        var format_parameters = List<usize>()
        let has_receiver = shape.receiver_mode as u32 != interfaces.Receiver.Static as u32
        for pi in 0usize..shape.parameters.len() {
            if parameter_annotation(source.syntax, node(source.syntax, shape.parameters[pi])) == 2u32 {
                format_parameters.push(pi + (has_receiver as usize))
            }
        }
        if methods.insert(take shape.name, FunctionId(owner, functions.len())).is_present() {
            throw CheckError(CheckPhase.Name, member.span, "duplicate implementation method")
        }
        functions.push(Function(id, body, result, take arguments, false, 0usize, hint, shape.unsafe_call, tracking,
            none, error, none, result_source, take format_parameters))
        scopes.push(take shape.locals)
    }
    if methods.len() != contracts.len() {
        let entries_ordered = interfaces.source_ordered(contracts)
        for entries_position in 0usize..entries_ordered.len() {
            let id = entries_ordered[entries_position]
            let member = node(expected_source.syntax, id)
            let shape = try interfaces.method_shape(expected_source.bytes.as_slice(), expected_source.syntax, member)
            if methods.contains_key(shape.name) || shape.type_binder.is_present() { continue }
            if shape.body.is_none() {
                throw CheckError(CheckPhase.Type, implementation.span, "implementation is missing an interface method")
            }
            if shape.region_binder.is_present() || shape.constraints.is_present() { continue }
            defaults.push(InterfaceDefault(implementation.definition, implementation.index, implementation.target, id, false))
        }
    }
    methods
}

internal copy type InterfaceDefault {
    definition: interfaces.InterfaceId
    instance: usize
    target: interfaces.Target
    declaration: NodeId
    generic_witness: bool
}

internal fn materialize_regional_witness(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut registry: TypeRegistry, mut applications: ProductApplications,
    contract: interfaces.InterfaceId, product: ProductId, span: Span): (usize, usize) throws CheckError {
    var selected: (usize, ActiveItem, Span)? = none
    for owner in 0usize..sources.len() {
        if declarations[owner].generic_extensions.is_empty() { continue }
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let module_mounts = read mounts[sources[owner].package_index]
        for extension in declarations[owner].generic_extensions.as_slice() {
            let item = node(parsed, extension.id)
            let offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
            if !item.kind.is(NodeKind.Extension) || item.children.end - item.children.begin != offset + 4u32 { continue }
            let target = node(parsed, child(parsed, item, offset + 1u32))
            if !target.kind.is(NodeKind.TypeApply) { continue }
            let head = node(parsed, child(parsed, target, 0u32))
            if let success(present(NominalType.Product(found))) = capture annotation_nominal(sources, declarations,
                module_mounts, libraries, owner, head), found.is(product) {} else { continue }
            let annotation = node(parsed, child(parsed, item, offset + 2u32))
            let success(present(NominalType.Interface(found))) = capture annotation_nominal(sources, declarations,
                module_mounts, libraries, owner, annotation) else { continue }
            if found.module_index != contract.module_index || found.index != contract.index { continue }
            let binder = node(parsed, child(parsed, item, offset))
            let arguments = node(parsed, child(parsed, target, 1u32))
            if binder.children.end - binder.children.begin != 1u32 || arguments.children.end - arguments.children.begin != 1u32 { continue }
            let input = node(parsed, child(parsed, binder, 0u32))
            let argument = node(parsed, child(parsed, arguments, 0u32))
            if !argument.kind.is(NodeKind.TypeRegionArgument) || argument.children.end - argument.children.begin != 1u32 { continue }
            let present(operation) = input.operation else { continue }
            let marker = parsed.tokens[operation as usize].span
            if read bytes[marker.begin as usize..marker.end as usize] != b"region" || input.children.end - input.children.begin != 1u32 { continue }
            let declaration = node(parsed, child(parsed, input, 0u32))
            let supplied = node(parsed, child(parsed, argument, 0u32))
            if read bytes[declaration.span.begin as usize..declaration.span.end as usize] !=
                read bytes[supplied.span.begin as usize..supplied.span.end as usize] { continue }
            if selected.is_present() { throw CheckError(CheckPhase.Type, item.span, "overlapping interface implementation") }
            selected = present((owner, extension, declaration.span))
        }
    }
    let present((owner, extension, binder)) = selected else {
        throw CheckError(CheckPhase.Type, span, "type does not implement this interface")
    }
    let source = source_file(sources, owner)
    let bytes = source.bytes.as_slice()
    let region_name = read bytes[binder.begin as usize..binder.end as usize]
    let item = node(source.syntax, extension.id)
    let package_index = sources[owner].package_index
    try require_implementation_owner(sources, libraries, package_index,
        sources[product.module_index].package_index == package_index, contract.module_index, item.span)
    let members = node(source.syntax, child(source.syntax, item, item.children.end - item.children.begin - 1u32))
    try materialize_implementation_types(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications, owner, members)
    let target = interfaces.Target.Product(product)
    let implementation = try declarations[contract.module_index].interfaces.register(source.bytes.as_slice(), source.syntax,
        extension, target, contract.module_index, present((contract.index, List<Pointee>())), true)
    for slot in 0usize..declarations[contract.module_index].interfaces.associated_count(contract.index) {
        if let present(id) = declarations[contract.module_index].interfaces.deferred_associated_type(implementation.index, slot) {
            let annotation = node(source.syntax, id)
            if let present((pointee, lifetime)) = try sourced_borrow(bytes, source.syntax, annotation, b"read") {
                let spelling = read bytes[lifetime.span.begin as usize..lifetime.span.end as usize]
                if spelling != region_name && spelling != b"static" {
                    throw CheckError(CheckPhase.Region, lifetime.span, "unknown region or view source")
                }
                if pointee.kind.is(NodeKind.TypeName),
                    let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts[package_index], libraries, owner, pointee) {
                    declarations[contract.module_index].interfaces.resolve_associated_text(implementation.index, slot)
                    continue
                }
                if let Pointee.Product(view) = try product_pointee(sources, declarations, mounts[package_index], libraries,
                    owner, present(product), pointee) {
                    declarations[contract.module_index].interfaces.resolve_associated_read(implementation.index, slot, view)
                    continue
                }
            }
            let ty = try product_pointee(sources, declarations, mounts[sources[owner].package_index], libraries,
                owner, present(product), annotation)
            declarations[contract.module_index].interfaces.resolve_associated_type(implementation.index, slot, ty)
        }
    }
    let start = declarations[owner].functions.len()
    let first_scope = declarations[owner].parameters.len()
    var functions = core.mem.replace(mut declarations[owner].functions, List<Function>())
    var scopes = core.mem.replace(mut declarations[owner].parameters, List<Map<List<u8>, usize>>())
    var defaults = List<InterfaceDefault>()
    let methods = {
        let present(contracts) = declarations[contract.module_index].interfaces.typed_methods(contract.index) else { throw unsupported(span) }
        try implement_typed_interface(mut registry.store, sources, declarations, layouts, mounts, libraries, owner, implementation,
            contracts, mut functions, mut scopes, mut defaults)
    }
    let store = read registry.store
    for index in start..functions.len() {
        declarations[owner].parameter_owners.push(first_scope + index - start)
        if let present(nylon_types.CopyPayload.ReadProduct(_)) = store.optional_payload_of(functions[index].result),
            functions[index].parameters.len() == 1usize, functions[index].parameters[0usize].is(store.place(Pointee.Product(product), PointerAccess.Mut)) {
            functions[index].result_source = present(0usize)
        }
    }
    declarations[owner].functions = take functions
    declarations[owner].parameters = take scopes
    declarations[contract.module_index].interfaces.set_typed_methods(implementation, take methods)
    for request in defaults.as_slice() {
        try materialize_interface_default(store, sources, mut declarations, layouts, mounts, libraries, request)
    }
    (owner, start)
}

internal fn materialize_interface_default(read store: nylon_types.TypeStore, read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    request: InterfaceDefault): Unit throws CheckError {
    let owner = request.definition.module_index
    let source = source_file(sources, owner)
    let member = node(source.syntax, request.declaration)
    let shape = try interfaces.method_shape(source.bytes.as_slice(), source.syntax, member)
    let present(body) = shape.body else { panic("interface default has no body") }
    let (parameters, result, error, result_source) = {
        let table = read declarations[owner].interfaces
        let methods = table.abstract_methods(request.definition.index)
        if let present(method) = methods.get(shape.name) {
            let (parameters, result) = try abstract_scalar_signature(store, sources, declarations, layouts, mounts, libraries,
                request.definition, request.instance, request.target, method)
            (take parameters, result, none, none)
        } else {
            try typed_interface_signature(store, sources, declarations, layouts, mounts, libraries, owner,
                present(request.target), shape, present((request.definition, request.instance)))
        }
    }
    let (hint, tracking) = try function_attributes(source.bytes.as_slice(), source.syntax, member, shape.attributes)
    var format_parameters = List<usize>()
    let has_receiver = shape.receiver_mode as u32 != interfaces.Receiver.Static as u32
    for pi in 0usize..shape.parameters.len() {
        if parameter_annotation(source.syntax, node(source.syntax, shape.parameters[pi])) == 2u32 {
            format_parameters.push(pi + (has_receiver as usize))
        }
    }
    let index = declarations[owner].functions.len()
    let target = FunctionId(owner, index)
    let binding = (request.definition, request.instance)
    let default_key = index
    let _ = declarations[owner].interface_defaults.insert(default_key, take binding)
    if request.generic_witness, let interfaces.Target.Product(product) = request.target,
        let present(self_ti) = store.find_identity_named(Pointee.Product(product)) {
        var subs = Map<List<u8>, TypeIdentity>()
        let _ = subs.insert(b"Self".to_vec(), self_ti)
        let sub_key = index
        let _ = declarations[owner].member_substitutions.insert(sub_key, take subs)
    }
    let parameter_owner = declarations[owner].parameters.len()
    declarations[owner].parameter_owners.push(parameter_owner)
    declarations[owner].parameters.push(take shape.locals)
    declarations[owner].functions.push(Function(request.declaration, body, result, take parameters, false, 0usize,
        hint, shape.unsafe_call, tracking, none, error, none, result_source, take format_parameters))
    let method_name = shape.name.as_slice().to_vec()
    declarations[owner].interfaces.add_typed_default(request.instance, take shape.name, target)
    propagate_inherited_methods(mut declarations, request.definition, request.instance, request.target,
        method_name.as_slice(), target)
}

fn interface_inherits(read declarations: List<Declarations>, start_mod: usize, start_idx: usize,
    ancestor: interfaces.InterfaceId): bool {
    var queue = List<(usize, usize)>()
    queue.push((start_mod, start_idx))
    var seen = Set<(usize, usize)>()
    var cursor = 0usize
    while cursor < queue.len() {
        let (cm, ci) = queue[cursor]
        cursor += 1usize
        if !seen.insert((cm, ci)) { continue }
        for edge in declarations[cm].interfaces.parents(ci) {
            if edge.contract.module_index == ancestor.module_index && edge.contract.index == ancestor.index {
                return true
            }
            queue.push((edge.contract.module_index, edge.contract.index))
        }
    }
    false
}

fn propagate_inherited_methods(mut declarations: List<Declarations>, definition: interfaces.InterfaceId,
    instance: usize, target: interfaces.Target, read method_name: [u8], fn_id: FunctionId): Unit {
    // 1. Pull methods from all ancestor interfaces for `target` into `(definition, instance)`.
    var inherited = List<(List<u8>, FunctionId)>()
    var queue = List<(usize, usize)>()
    for edge in declarations[definition.module_index].interfaces.parents(definition.index) {
        queue.push((edge.contract.module_index, edge.contract.index))
    }
    var seen = Set<(usize, usize)>()
    var cursor = 0usize
    while cursor < queue.len() {
        let (pm, pi) = queue[cursor]
        cursor += 1usize
        if !seen.insert((pm, pi)) { continue }
        for edge in declarations[pm].interfaces.parents(pi) {
            queue.push((edge.contract.module_index, edge.contract.index))
        }
        if let present(p_inst) = declarations[pm].interfaces.instance_index_for(pi, target) {
            let p_methods = read declarations[pm].interfaces.instance_methods(p_inst)
            for entry in p_methods {
                inherited.push((entry.key.as_slice().to_vec(), entry.value))
            }
            let p_inherited = read declarations[pm].interfaces.instance_inherited_methods(p_inst)
            for entry in p_inherited {
                inherited.push((entry.key.as_slice().to_vec(), entry.value))
            }
        }
    }
    for i in 0usize..inherited.len() {
        declarations[definition.module_index].interfaces.add_inherited_method(instance, inherited[i].0.as_slice().to_vec(), inherited[i].1)
    }
    // 2. Push `(method_name, fn_id)` to every subinterface instance of `target` inheriting `definition`.
    var sub_targets = List<(usize, usize)>()
    for mod_idx in 0usize..declarations.len() {
        let count = declarations[mod_idx].interfaces.declaration_count()
        for sub_idx in 0usize..count {
            if mod_idx == definition.module_index && sub_idx == definition.index { continue }
            if !interface_inherits(declarations, mod_idx, sub_idx, definition) { continue }
            if let present(sub_inst) = declarations[mod_idx].interfaces.instance_index_for(sub_idx, target) {
                sub_targets.push((mod_idx, sub_inst))
            }
        }
    }
    for (sub_mod, sub_inst) in sub_targets.as_slice() {
        declarations[sub_mod].interfaces.add_inherited_method(sub_inst, method_name.to_vec(), fn_id)
    }
}

fn find_instantiated_product(read declarations: List<Declarations>, origin: ProductId,
    read args: [TypeIdentity]): ProductId? {
    for owner in 0usize..declarations.len() {
        for idx in 0usize..declarations[owner].products.len() {
            let present(app) = declarations[owner].products[idx].application.as_view() else { continue }
            if !app.origin.is(origin) || app.arguments.len() != args.len() { continue }
            var same = true
            for i in 0usize..args.len() {
                if !app.arguments[i].id().same(args[i].id()) { same = false; break }
            }
            if same { return present(ProductId(owner, idx)) }
        }
    }
    none
}

fn parse_decimal_u64(read text: [u8]): u64? {
    if text.is_empty() { return none }
    var value = 0u64
    var digits = false
    for i in 0usize..text.len() {
        let b = text[i]
        if b == b'_' { continue }
        if b < b'0' || b > b'9' { return none }
        digits = true
        value = value * 10u64 + ((b - b'0') as u64)
    }
    if digits { present(value) } else { none }
}

fn pattern_product_identity(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, origin: ProductId,
    take arguments: List<TypeIdentity>): TypeIdentity? {
    let parameters = read declarations[origin.module_index].products[origin.index].parameters
    if arguments.len() > parameters.len() { return none }
    var resolved = take arguments
    while resolved.len() < parameters.len() {
        let present(default) = parameters[resolved.len()].default_type else { return none }
        let success(pt) = capture product_pointee(sources, declarations, mounts[sources[origin.module_index].package_index],
            libraries, origin.module_index, none, default) else { return none }
        let present(identity) = store.find_identity_named(pt) else { return none }
        resolved.push(identity)
    }
    let present(product) = find_instantiated_product(declarations, origin, resolved.as_slice()) else { return none }
    if let present(tid) = store.product_id_type(product) { present(TypeIdentity.Store(tid)) } else { none }
}

fn matches_pattern_default(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, origin: ProductId, read parameter: ProductParameter,
    actual: TypeIdentity, read substitutions: Map<List<u8>, TypeIdentity>): bool {
    let present(default) = parameter.default_type else { return false }
    let source = source_file(sources, origin.module_index)
    let annotation = default
    if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32,
        let success(spelling) = capture name(source.bytes.as_slice(), source.syntax, node(source.syntax, child(source.syntax, annotation, 0u32))),
        let present(value) = substitutions.get(spelling) {
        return value.id().same(actual.id())
    }
    let success(expected) = capture product_pointee(sources, declarations, mounts[sources[origin.module_index].package_index],
        libraries, origin.module_index, none, annotation) else { return false }
    let present(found) = store.identity_pointee(actual) else { return false }
    interfaces.same_associated_type(found, expected)
}

fn collect_source_array_lengths(read sources: List<SourceModule>, element: Scalar): List<u64> {
    var seen = Set<u64>()
    var out = List<u64>()
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        for item in parsed.nodes.as_slice() {
            if !item.kind.is(NodeKind.TypeArray) { continue }
            if let success(arr) = capture scalar_array_annotation(bytes, parsed, item) {
                if arr.element.is(element) {
                    let count = arr.count as u64
                    if !seen.contains(count) {
                        let _ = seen.insert(arr.count as u64)
                        out.push(arr.count as u64)
                    }
                }
            }
        }
    }
    out
}

fn match_type_pattern(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, ext_owner: usize, read param_names: Set<List<u8>>,
    pattern_in: SyntaxNode, actual: TypeIdentity, mut substitutions: Map<List<u8>, TypeIdentity>,
    read const_params: Set<List<u8>>, mut const_subs: Map<List<u8>, u64>): bool {
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let module_mounts = read mounts[sources[ext_owner].package_index]
    var pattern = pattern_in
    while pattern.kind.is(NodeKind.TypeGroup) && pattern.children.begin < pattern.children.end {
        pattern = node(parsed, child(parsed, pattern, 0u32))
    }
    if pattern.kind.is(NodeKind.TypeName) && pattern.children.end - pattern.children.begin == 1u32 {
        let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, pattern, 0u32))) else { return false }
        if param_names.contains(sp) {
            if let present(existing) = substitutions.get(sp) {
                return (*existing).id().same(actual.id())
            }
            let _ = substitutions.insert(take sp, actual)
            return true
        }
        if sp.as_slice() == b"Text" { return store.identity_is_text(actual) }
        if let present(scalar) = primitive_scalar(sp.as_slice()) {
            return if let present(Pointee.Scalar(actual_scalar)) = store.identity_pointee(actual) {
                actual_scalar.is(scalar)
            } else { false }
        }
        if let success(present(nom)) = capture annotation_nominal(sources, declarations, module_mounts, libraries, ext_owner, pattern) {
            return match nom {
                NominalType.Text => store.identity_is_text(actual),
                NominalType.Product(p) => if let present(Pointee.Product(ap)) = store.identity_pointee(actual) { ap.is(p) } else { false },
                NominalType.Enumeration(e) => if let present(Pointee.Enumeration(ae)) = store.identity_pointee(actual) { ae.is(e) } else { false },
                _ => false
            }
        }
        return false
    }
    if pattern.kind.is(NodeKind.TypeName) {
        if let success(present(nom)) = capture annotation_nominal(sources, declarations, module_mounts, libraries, ext_owner, pattern) {
            return match nom {
                NominalType.Text => store.identity_is_text(actual),
                NominalType.Product(p) => if let present(Pointee.Product(ap)) = store.identity_pointee(actual) { ap.is(p) } else { false },
                NominalType.Enumeration(e) => if let present(Pointee.Enumeration(ae)) = store.identity_pointee(actual) { ae.is(e) } else { false },
                _ => false
            }
        }
        return false
    }
    if pattern.kind.is(NodeKind.TypeSlice) && pattern.children.begin < pattern.children.end {
        let tid = actual.id()
        if !store.is_slice(tid) { return false }
        let elem_id = TypeIdentity.Store(store.slice(tid).element)
        return match_type_pattern(store, sources, declarations, mounts, libraries, ext_owner, param_names,
            node(parsed, child(parsed, pattern, 0u32)), elem_id, mut substitutions, const_params, mut const_subs)
    }
    if pattern.kind.is(NodeKind.TypeArray) && pattern.children.end - pattern.children.begin == 2u32 {
        let present((elem_tid, actual_len)) = store.array_parts(actual.id()) else { return false }
        if !match_type_pattern(store, sources, declarations, mounts, libraries, ext_owner, param_names,
            node(parsed, child(parsed, pattern, 0u32)), TypeIdentity.Store(elem_tid), mut substitutions, const_params, mut const_subs) {
            return false
        }
        var len_node = node(parsed, child(parsed, pattern, 1u32))
        while len_node.kind.is(NodeKind.TypeGroup) && len_node.children.begin < len_node.children.end {
            len_node = node(parsed, child(parsed, len_node, 0u32))
        }
        if len_node.kind.is(NodeKind.Name) {
            let sp = bytes[len_node.span.begin as usize..len_node.span.end as usize].to_vec()
            if const_params.contains(sp) {
                if let present(existing) = const_subs.get(sp) {
                    return *existing == actual_len
                }
                let _ = const_subs.insert(take sp, actual_len)
                return true
            }
        }
        if len_node.kind.is(NodeKind.TypeName) && len_node.children.end - len_node.children.begin == 1u32 {
            if let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, len_node, 0u32))) {
                if const_params.contains(sp) {
                    if let present(existing) = const_subs.get(sp) {
                        return *existing == actual_len
                    }
                    let _ = const_subs.insert(sp.as_slice().to_vec(), actual_len)
                    return true
                }
            }
        }
        if let present(lit) = parse_decimal_u64(read bytes[len_node.span.begin as usize..len_node.span.end as usize]) {
            return lit == actual_len
        }
        return false
    }
    if pattern.kind.is(NodeKind.TypeApply) && pattern.children.end - pattern.children.begin == 2u32 {
        let present(Pointee.Product(actual_prod)) = store.identity_pointee(actual) else { return false }
        let present(app) = declarations[actual_prod.module_index].products[actual_prod.index].application.as_view() else { return false }
        let head = node(parsed, child(parsed, pattern, 0u32))
        if !head.kind.is(NodeKind.TypeName) { return false }
        let success(present(NominalType.Product(origin))) = capture annotation_nominal(sources, declarations,
            module_mounts, libraries, ext_owner, head) else { return false }
        if !app.origin.is(origin) { return false }
        let p_args = node(parsed, child(parsed, pattern, 1u32))
        var arg_i = 0usize
        for pos in p_args.children.begin..p_args.children.end {
            let raw = node(parsed, parsed.children[pos as usize])
            if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
            let success(elem_pat) = capture generic_type_argument(parsed, parsed.children[pos as usize]) else { return false }
            if arg_i >= app.arguments.len() { return false }
            if !match_type_pattern(store, sources, declarations, mounts, libraries, ext_owner, param_names,
                elem_pat, app.arguments[arg_i], mut substitutions, const_params, mut const_subs) { return false }
            arg_i += 1usize
        }
        let parameters = read declarations[origin.module_index].products[origin.index].parameters
        for remaining in arg_i..app.arguments.len() {
            if remaining >= parameters.len() || !matches_pattern_default(store, sources, declarations, mounts, libraries,
                origin, parameters[remaining], app.arguments[remaining], substitutions) { return false }
        }
        return true
    }
    false
}

fn resolve_pattern_identity(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, ext_owner: usize,
    read substitutions: Map<List<u8>, TypeIdentity>, annotation_in: SyntaxNode): TypeIdentity? {
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let module_mounts = read mounts[sources[ext_owner].package_index]
    var annotation = annotation_in
    while annotation.kind.is(NodeKind.TypeGroup) && annotation.children.begin < annotation.children.end {
        annotation = node(parsed, child(parsed, annotation, 0u32))
    }
    if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32 {
        if let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, annotation, 0u32))),
            let present(found) = substitutions.get(sp) {
            return present(*found)
        }
    }
    if annotation.kind.is(NodeKind.TypeApply) && annotation.children.end - annotation.children.begin == 2u32 {
        let head = node(parsed, child(parsed, annotation, 0u32))
        if head.kind.is(NodeKind.TypeName),
            let success(present(NominalType.Product(origin))) = capture annotation_nominal(sources, declarations,
                module_mounts, libraries, ext_owner, head) {
            let args_node = node(parsed, child(parsed, annotation, 1u32))
            var resolved = List<TypeIdentity>()
            var ok = true
            for pos in args_node.children.begin..args_node.children.end {
                let raw = node(parsed, parsed.children[pos as usize])
                if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                let success(inner) = capture generic_type_argument(parsed, parsed.children[pos as usize]) else { ok = false; break }
                let present(id) = resolve_pattern_identity(store, sources, declarations, mounts, libraries,
                    ext_owner, substitutions, inner) else { ok = false; break }
                resolved.push(id)
            }
            if ok, let present(identity) = pattern_product_identity(store, sources, declarations, mounts, libraries,
                origin, take resolved) {
                return present(identity)
            }
        }
    }
    if let success(pt) = capture product_pointee(sources, declarations, module_mounts, libraries, ext_owner, none, annotation) {
        if let Pointee.Product(p) = pt, let present(tid) = store.product_id_type(p) {
            return present(TypeIdentity.Store(tid))
        }
        if let Pointee.Enumeration(e) = pt, let present(tid) = store.enumeration_id_type(e) {
            return present(TypeIdentity.Store(tid))
        }
        if let Pointee.Store(tid) = pt { return present(TypeIdentity.Store(tid)) }
    }
    none
}

fn resolve_pattern_pointee(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, ext_owner: usize,
    read substitutions: Map<List<u8>, TypeIdentity>, read const_subs: Map<List<u8>, u64>,
    annotation_in: SyntaxNode): Pointee? {
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let module_mounts = read mounts[sources[ext_owner].package_index]
    var annotation = annotation_in
    while annotation.kind.is(NodeKind.TypeGroup) && annotation.children.begin < annotation.children.end {
        annotation = node(parsed, child(parsed, annotation, 0u32))
    }
    if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32 {
        if let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, annotation, 0u32))),
            let present(found) = substitutions.get(sp) {
            return store.identity_pointee(*found)
        }
    }
    if annotation.kind.is(NodeKind.TypeArray) && annotation.children.end - annotation.children.begin == 2u32 {
        let present(Pointee.Scalar(elem_scalar)) = resolve_pattern_pointee(store, sources, declarations, mounts, libraries,
            ext_owner, substitutions, const_subs, node(parsed, child(parsed, annotation, 0u32))) else { return none }
        var len_node = node(parsed, child(parsed, annotation, 1u32))
        while len_node.kind.is(NodeKind.TypeGroup) && len_node.children.begin < len_node.children.end {
            len_node = node(parsed, child(parsed, len_node, 0u32))
        }
        if len_node.kind.is(NodeKind.Name) {
            let sp = bytes[len_node.span.begin as usize..len_node.span.end as usize].to_vec()
            if let present(bound_len) = const_subs.get(sp) {
                return present(Pointee.Array(ScalarArray(elem_scalar, (*bound_len) as usize)))
            }
        }
        if len_node.kind.is(NodeKind.TypeName) && len_node.children.end - len_node.children.begin == 1u32 {
            if let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, len_node, 0u32))) {
                if let present(bound_len) = const_subs.get(sp) {
                    return present(Pointee.Array(ScalarArray(elem_scalar, (*bound_len) as usize)))
                }
            }
        }
        if let present(lit) = parse_decimal_u64(read bytes[len_node.span.begin as usize..len_node.span.end as usize]) {
            return present(Pointee.Array(ScalarArray(elem_scalar, lit as usize)))
        }
        return none
    }
    if annotation.kind.is(NodeKind.TypeSources) || annotation.kind.is(NodeKind.TypeBorrow) ||
        annotation.kind.is(NodeKind.TypeSlice) || annotation.kind.is(NodeKind.TypeErased) {
        return present(Pointee.Scalar(Scalar.U8))
    }
    if annotation.kind.is(NodeKind.TypeName),
        let success(present(NominalType.Text)) = capture annotation_nominal(sources, declarations,
            module_mounts, libraries, ext_owner, annotation) {
        return present(Pointee.Scalar(Scalar.U8))
    }
    if annotation.kind.is(NodeKind.TypeApply) && annotation.children.end - annotation.children.begin == 2u32 {
        let head = node(parsed, child(parsed, annotation, 0u32))
        if head.kind.is(NodeKind.TypeName),
            let success(present(NominalType.Product(origin))) = capture annotation_nominal(sources, declarations,
                module_mounts, libraries, ext_owner, head) {
            let args_node = node(parsed, child(parsed, annotation, 1u32))
            var resolved = List<TypeIdentity>()
            var ok = true
            for pos in args_node.children.begin..args_node.children.end {
                let raw = node(parsed, parsed.children[pos as usize])
                if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                let success(inner) = capture generic_type_argument(parsed, parsed.children[pos as usize]) else { ok = false; break }
                let present(id) = resolve_pattern_identity(store, sources, declarations, mounts, libraries,
                    ext_owner, substitutions, inner) else { ok = false; break }
                resolved.push(id)
            }
            if ok, let present(identity) = pattern_product_identity(store, sources, declarations, mounts, libraries,
                origin, take resolved) {
                return store.identity_pointee(identity)
            }
        }
    }
    if let success(pt) = capture product_pointee(sources, declarations, module_mounts, libraries, ext_owner, none, annotation) {
        return present(pt)
    }
    none
}

fn has_universal_read_implementation(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, inner_pt: Pointee, req_iface: interfaces.InterfaceId): bool {
    let actual_identity: TypeIdentity? = match inner_pt {
        Pointee.Product(p) => if let present(tid) = store.product_id_type(p) { present(TypeIdentity.Store(tid)) } else { none },
        Pointee.Enumeration(e) => if let present(tid) = store.enumeration_id_type(e) { present(TypeIdentity.Store(tid)) } else { none },
        Pointee.Store(tid) => present(TypeIdentity.Store(tid)),
        _ => none
    }
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let module_mounts = read mounts[sources[owner].package_index]
        for extension in declarations[owner].generic_extensions.as_slice() {
            let item = node(parsed, extension.id)
            if !item.kind.is(NodeKind.Extension) { continue }
            let marked_unsafe = interfaces.unsafe_extension(bytes, parsed, extension)
            let gp_offset = extension.offset + (marked_unsafe as u32)
            let offset = gp_offset + 1u32
            let total = item.children.end - item.children.begin
            if total < offset + 3u32 { continue }
            let gp_node = node(parsed, child(parsed, item, gp_offset))
            if !gp_node.kind.is(NodeKind.GenericParameters) { continue }
            var region_names = Set<List<u8>>()
            var param_names = Set<List<u8>>()
            var const_params = Set<List<u8>>()
            for pos in gp_node.children.begin..gp_node.children.end {
                let param = node(parsed, parsed.children[pos as usize])
                if param.children.begin >= param.children.end { continue }
                if let present(op) = param.operation {
                    let osp = parsed.tokens[op as usize].span
                    let kw = read bytes[osp.begin as usize..osp.end as usize]
                    if kw == b"region" {
                        if let success(rname) = take capture name(bytes, parsed, node(parsed, child(parsed, param, 0u32))) {
                            let _ = region_names.insert(rname.as_slice().to_vec())
                        }
                    } else if kw == b"const" {
                        if let success(cname) = take capture name(bytes, parsed, node(parsed, child(parsed, param, 0u32))) {
                            let _ = const_params.insert(cname.as_slice().to_vec())
                        }
                    }
                } else {
                    if let success(pname) = take capture name(bytes, parsed, node(parsed, child(parsed, param, 0u32))) {
                        let _ = param_names.insert(pname.as_slice().to_vec())
                    }
                }
            }
            let target_node = node(parsed, child(parsed, item, offset))
            let borrowed_opt: SyntaxNode? = if target_node.kind.is(NodeKind.TypeSources) &&
                target_node.children.end - target_node.children.begin == 2u32 {
                let view = node(parsed, child(parsed, target_node, 0u32))
                let origin = node(parsed, child(parsed, target_node, 1u32))
                let origin_word = bytes[origin.span.begin as usize..origin.span.end as usize].to_vec()
                if view.kind.is(NodeKind.TypeBorrow) && view.children.end - view.children.begin == 1u32 &&
                    region_names.contains(origin_word) {
                    if let present(op) = view.operation {
                        let osp = parsed.tokens[op as usize].span
                        if read bytes[osp.begin as usize..osp.end as usize] == b"read" {
                            present(node(parsed, child(parsed, view, 0u32)))
                        } else { none }
                    } else { none }
                } else { none }
            } else if target_node.kind.is(NodeKind.TypeBorrow) &&
                target_node.children.end - target_node.children.begin == 1u32 {
                if let present(op) = target_node.operation {
                    let osp = parsed.tokens[op as usize].span
                    if read bytes[osp.begin as usize..osp.end as usize] == b"read" {
                        present(node(parsed, child(parsed, target_node, 0u32)))
                    } else { none }
                } else { none }
            } else { none }
            let present(borrowed) = borrowed_opt else { continue }
            let contract = node(parsed, child(parsed, item, offset + 1u32))
            let c_head = if contract.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, contract, 0u32)) } else { contract }
            if !c_head.kind.is(NodeKind.TypeName) { continue }
            let success(present(NominalType.Interface(ext_iface))) = capture annotation_nominal(sources, declarations,
                module_mounts, libraries, owner, c_head) else { continue }
            if ext_iface.module_index != req_iface.module_index || ext_iface.index != req_iface.index { continue }
            if let success(direct_pt) = capture product_pointee(sources, declarations, module_mounts, libraries, owner, none, borrowed) {
                if interfaces.same_associated_type(direct_pt, inner_pt) {
                    return true
                }
            }
            if let present(act_id) = actual_identity {
                var subs = Map<List<u8>, TypeIdentity>()
                var csubs = Map<List<u8>, u64>()
                if match_type_pattern(store, sources, declarations, mounts, libraries, owner, param_names,
                    borrowed, act_id, mut subs, const_params, mut csubs) {
                    return true
                }
            }
        }
    }
    false
}

fn check_generic_bound_node(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, ext_owner: usize,
    read substitutions: Map<List<u8>, TypeIdentity>, read const_subs: Map<List<u8>, u64>,
    sub_pt: Pointee, bnode: SyntaxNode): bool {
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let module_mounts = read mounts[sources[ext_owner].package_index]
    let bhead = if bnode.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, bnode, 0u32)) } else { bnode }
    if bhead.kind.is(NodeKind.TypeName) && bhead.children.end - bhead.children.begin == 1u32 {
        let bword = read bytes[bhead.span.begin as usize..bhead.span.end as usize]
        if bword == b"unsized" || bword == b"Static" { return true }
        if bword == b"Copy" { return pointee_satisfies_marker(store, sources, declarations, mounts, libraries, sub_pt, AssociatedMarker.Copy) }
        if bword == b"Sized" { return pointee_satisfies_marker(store, sources, declarations, mounts, libraries, sub_pt, AssociatedMarker.Sized) }
        if bword == b"Unpin" { return pointee_satisfies_marker(store, sources, declarations, mounts, libraries, sub_pt, AssociatedMarker.Unpin) }
        if bword == b"Transferable" { return pointee_satisfies_marker(store, sources, declarations, mounts, libraries, sub_pt, AssociatedMarker.Transferable) }
        if bword == b"Shareable" { return pointee_satisfies_marker(store, sources, declarations, mounts, libraries, sub_pt, AssociatedMarker.Shareable) }
    }
    let sub_target = match sub_pt {
        Pointee.Product(p) => interfaces.Target.Product(p),
        Pointee.Scalar(s) => interfaces.Target.Scalar(s),
        Pointee.Enumeration(e) => interfaces.Target.Enumeration(e),
        _ => { return true }
    }
    let success(req_iface) = capture nominal_bound(sources, declarations, module_mounts, libraries, ext_owner, bhead) else {
        return true
    }
    var pos_args = List<Pointee>()
    if bnode.kind.is(NodeKind.TypeApply) && bnode.children.end - bnode.children.begin == 2u32 {
        let b_args = node(parsed, child(parsed, bnode, 1u32))
        for ap in b_args.children.begin..b_args.children.end {
            let raw = node(parsed, parsed.children[ap as usize])
            if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
            if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 { continue }
            let success(inner) = capture generic_type_argument(parsed, parsed.children[ap as usize]) else { return true }
            let present(arg_pt) = resolve_pattern_pointee(store, sources, declarations, mounts, libraries,
                ext_owner, substitutions, const_subs, inner) else { return true }
            pos_args.push(arg_pt)
        }
    }
    if let failure(_) = capture declarations[req_iface.module_index].interfaces.require_instance(
        req_iface.index, sub_target, Map<usize, Pointee>(), bnode.span, take pos_args) {
        return false
    }
    true
}

fn generic_parameter_bounds_match(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, owner: usize, binder: SyntaxNode,
    read substitutions: Map<List<u8>, TypeIdentity>, read const_subs: Map<List<u8>, u64>): bool {
    if !binder.kind.is(NodeKind.GenericParameters) { return true }
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    for pos in binder.children.begin..binder.children.end {
        let param = node(parsed, parsed.children[pos as usize])
        if param.operation.is_present() || param.children.end - param.children.begin < 2u32 { continue }
        let success(spelling) = take capture name(bytes, parsed, node(parsed, child(parsed, param, 0u32))) else { continue }
        let present(found) = substitutions.get(spelling) else { continue }
        let present(pt) = store.identity_pointee(*found) else { continue }
        let bounds = node(parsed, child(parsed, param, 1u32))
        if !bounds.kind.is(NodeKind.Bounds) { continue }
        for pos in bounds.children.begin..bounds.children.end {
            let bound = node(parsed, parsed.children[pos as usize])
            if !check_generic_bound_node(store, sources, declarations, mounts, libraries,
                owner, substitutions, const_subs, pt, bound) { return false }
        }
    }
    true
}

fn find_unbound_contract_array_const(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, ext_owner: usize,
    read substitutions: Map<List<u8>, TypeIdentity>, read const_params: Set<List<u8>>,
    read const_subs: Map<List<u8>, u64>, contract: SyntaxNode): (List<u8>, Scalar)? {
    if !contract.kind.is(NodeKind.TypeApply) || contract.children.end - contract.children.begin != 2u32 {
        return none
    }
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let c_args = node(parsed, child(parsed, contract, 1u32))
    for pos in c_args.children.begin..c_args.children.end {
        let raw = node(parsed, parsed.children[pos as usize])
        if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
        if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 { continue }
        let success(actual) = capture generic_type_argument(parsed, parsed.children[pos as usize]) else { continue }
        var cur = actual
        while cur.kind.is(NodeKind.TypeGroup) && cur.children.begin < cur.children.end {
            cur = node(parsed, child(parsed, cur, 0u32))
        }
        if !cur.kind.is(NodeKind.TypeArray) || cur.children.end - cur.children.begin != 2u32 { continue }
        let present(Pointee.Scalar(elem_scalar)) = resolve_pattern_pointee(store, sources, declarations, mounts, libraries,
            ext_owner, substitutions, const_subs, node(parsed, child(parsed, cur, 0u32))) else { continue }
        var len_node = node(parsed, child(parsed, cur, 1u32))
        while len_node.kind.is(NodeKind.TypeGroup) && len_node.children.begin < len_node.children.end {
            len_node = node(parsed, child(parsed, len_node, 0u32))
        }
        if len_node.kind.is(NodeKind.Name) {
            let sp = bytes[len_node.span.begin as usize..len_node.span.end as usize].to_vec()
            if const_params.contains(sp) && const_subs.get(sp).is_none() {
                return present((take sp, elem_scalar))
            }
        }
        if len_node.kind.is(NodeKind.TypeName) && len_node.children.end - len_node.children.begin == 1u32 {
            if let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, len_node, 0u32))) {
                if const_params.contains(sp) && const_subs.get(sp).is_none() {
                    return present((sp.as_slice().to_vec(), elem_scalar))
                }
            }
        }
    }
    none
}

fn finalize_generic_extension_witness(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    mut declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, product: ProductId, ext_owner: usize,
    bound: interfaces.InterfaceId, contract: SyntaxNode, members: SyntaxNode, item_span: Span,
    read substitutions: Map<List<u8>, TypeIdentity>, read const_subs: Map<List<u8>, u64>,
    mut defaults: List<InterfaceDefault>): bool {
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var supplied = List<Pointee>()
    var assoc_values = Map<List<u8>, Pointee>()
    if contract.kind.is(NodeKind.TypeApply) {
        let c_args = node(parsed, child(parsed, contract, 1u32))
        for pos in c_args.children.begin..c_args.children.end {
            let raw = node(parsed, parsed.children[pos as usize])
            if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
            if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 {
                let success(aname) = take capture name(bytes, parsed, node(parsed, child(parsed, raw, 0u32))) else { return false }
                let rhs = node(parsed, child(parsed, raw, 1u32))
                let present(p) = resolve_pattern_pointee(store, sources, declarations, mounts, libraries,
                    ext_owner, substitutions, const_subs, rhs) else { return false }
                let _ = assoc_values.insert(take aname, p)
                continue
            }
            let success(actual) = capture generic_type_argument(parsed, parsed.children[pos as usize]) else { return false }
            let present(p) = resolve_pattern_pointee(store, sources, declarations, mounts, libraries,
                ext_owner, substitutions, const_subs, actual) else { return false }
            supplied.push(p)
        }
    }
    var overridden = Set<List<u8>>()
    for pos in members.children.begin..members.children.end {
        let member = node(parsed, parsed.children[pos as usize])
        if member.kind.is(NodeKind.Function) {
            if let success(mshape) = capture interfaces.method_shape(bytes, parsed, member) {
                let _ = overridden.insert(mshape.name.as_slice().to_vec())
            }
            continue
        }
        if !member.kind.is(NodeKind.AssociatedType) { continue }
        let mcount = member.children.end - member.children.begin
        if mcount < 2u32 { continue }
        let success(aname) = take capture name(bytes, parsed, node(parsed, child(parsed, member, 0u32))) else { continue }
        let val_node = node(parsed, child(parsed, member, mcount - 1u32))
        if !val_node.kind.is(NodeKind.DefaultType) { continue }
        let rhs = node(parsed, child(parsed, val_node, 0u32))
        if let present(p) = resolve_pattern_pointee(store, sources, declarations, mounts, libraries,
            ext_owner, substitutions, const_subs, rhs) {
            let _ = assoc_values.insert(take aname, p)
        }
    }
    let present(witness) = declarations[bound.module_index].interfaces.register_generic_witness(bound.index,
        interfaces.Target.Product(product), take supplied, assoc_values, item_span) else { return false }
    let expected_source = source_file(sources, bound.module_index)
    if let present(contracts) = declarations[bound.module_index].interfaces.typed_methods(bound.index) {
        let entries_ordered = interfaces.source_ordered(contracts)
        for entries_position in 0usize..entries_ordered.len() {
            let cid = entries_ordered[entries_position]
            let cmember = node(expected_source.syntax, cid)
            if let success(cshape) = capture interfaces.method_shape(expected_source.bytes.as_slice(), expected_source.syntax, cmember),
                cshape.body.is_present() && cshape.type_binder.is_none() && cshape.region_binder.is_none() &&
                cshape.constraints.is_none() && !overridden.contains(cshape.name) {
                defaults.push(InterfaceDefault(bound, witness, interfaces.Target.Product(product), cid, true))
            }
        }
    }
    let abstract_table = declarations[bound.module_index].interfaces.abstract_methods(bound.index)
    let abstract_names = interfaces.source_ordered_names(abstract_table)
    for ai in 0usize..abstract_names.len() {
        if let present(amethod) = abstract_table.get(abstract_names[ai]),
            amethod.shape.body.is_present() && amethod.shape.type_binder.is_none() &&
            amethod.shape.region_binder.is_none() && amethod.shape.constraints.is_none() &&
            !overridden.contains(amethod.shape.name) {
            defaults.push(InterfaceDefault(bound, witness, interfaces.Target.Product(product), amethod.declaration, true))
        }
    }
    true
}

fn try_register_generic_extension(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    mut declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, product: ProductId, ext_owner: usize,
    extension: ActiveItem, mut defaults: List<InterfaceDefault>): bool {
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let module_mounts = read mounts[sources[ext_owner].package_index]
    let item = node(parsed, extension.id)
    if !item.kind.is(NodeKind.Extension) { return false }
    let marked_unsafe = interfaces.unsafe_extension(bytes, parsed, extension)
    let gp_offset = extension.offset + (marked_unsafe as u32)
    let offset = gp_offset + 1u32
    let total = item.children.end - item.children.begin
    if total < offset + 3u32 { return false }
    let target_node = node(parsed, child(parsed, item, offset))
    let contract = node(parsed, child(parsed, item, offset + 1u32))
    let members = node(parsed, child(parsed, item, total - 1u32))
    if !members.kind.is(NodeKind.Members) { return false }
    let c_head = if contract.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, contract, 0u32)) } else { contract }
    if !c_head.kind.is(NodeKind.TypeName) { return false }
    let success(present(NominalType.Interface(bound))) = capture annotation_nominal(sources, declarations,
        module_mounts, libraries, ext_owner, c_head) else { return false }
    let gp_node = node(parsed, child(parsed, item, gp_offset))
    var param_names = Set<List<u8>>()
    var const_params = Set<List<u8>>()
    if gp_node.kind.is(NodeKind.GenericParameters) {
        for pos in gp_node.children.begin..gp_node.children.end {
            let param = node(parsed, parsed.children[pos as usize])
            if param.children.begin >= param.children.end { continue }
            if let present(op) = param.operation {
                let osp = parsed.tokens[op as usize].span
                if read bytes[osp.begin as usize..osp.end as usize] == b"const" {
                    if let success(cname) = take capture name(bytes, parsed, node(parsed, child(parsed, param, 0u32))) {
                        let _ = const_params.insert(cname.as_slice().to_vec())
                    }
                }
                continue
            }
            if let success(pname) = take capture name(bytes, parsed, node(parsed, child(parsed, param, 0u32))) {
                let _ = param_names.insert(pname.as_slice().to_vec())
            }
        }
    }
    var substitutions = Map<List<u8>, TypeIdentity>()
    var const_subs = Map<List<u8>, u64>()
    if target_node.kind.is(NodeKind.TypeApply) {
        let t_args = node(parsed, child(parsed, target_node, 1u32))
        if let present(app) = declarations[product.module_index].products[product.index].application.as_view() {
            var arg_i = 0usize
            for pos in t_args.children.begin..t_args.children.end {
                let raw = node(parsed, parsed.children[pos as usize])
                if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                let success(pat) = capture generic_type_argument(parsed, parsed.children[pos as usize]) else { return false }
                if arg_i >= app.arguments.len() { return false }
                if !match_type_pattern(store, sources, declarations, mounts, libraries, ext_owner, param_names,
                    pat, app.arguments[arg_i], mut substitutions, const_params, mut const_subs) { return false }
                arg_i += 1usize
            }
            let parameters = read declarations[app.origin.module_index].products[app.origin.index].parameters
            for remaining in arg_i..app.arguments.len() {
                if remaining >= parameters.len() || !matches_pattern_default(store, sources, declarations, mounts, libraries,
                    app.origin, parameters[remaining], app.arguments[remaining], substitutions) { return false }
            }
        } else {
            // Regional non-generic nominal type (`Foo<region r>`): accept only when every type
            // argument on the extension target is a region argument. Leave `Iterator` and
            // `SliceReader: BufRead` for on-demand `ProductDemand.RegionalWitness` materialization.
            if let present(iter_id) = core_interface_id(sources, declarations, libraries, b"iter", b"Iterator"),
                iter_id.module_index == bound.module_index && iter_id.index == bound.index {
                return false
            }
            if let present(std_root) = libraries.get(b"std".to_vec()),
                let present(io_mod) = declared_module(sources, *std_root, b"io".to_vec()),
                let present(found) = declarations[io_mod.index].type_names.get(b"BufRead".to_vec()),
                let NominalType.Interface(buf_read_id) = *found,
                buf_read_id.module_index == bound.module_index && buf_read_id.index == bound.index,
                declarations[product.module_index].products[product.index].name.as_slice() == b"SliceReader" {
                return false
            }
            for pos in t_args.children.begin..t_args.children.end {
                let raw = node(parsed, parsed.children[pos as usize])
                if !raw.kind.is(NodeKind.TypeRegionArgument) { return false }
            }
        }
    }
    if !generic_parameter_bounds_match(store, sources, declarations, mounts, libraries, ext_owner, gp_node,
        substitutions, const_subs) { return false }
    if total == offset + 4u32 {
        let constraints = node(parsed, child(parsed, item, offset + 2u32))
        if constraints.kind.is(NodeKind.Constraints) {
            for cp in constraints.children.begin..constraints.children.end {
                let clause = node(parsed, parsed.children[cp as usize])
                if clause.children.end - clause.children.begin != 2u32 { continue }
                let subj = node(parsed, child(parsed, clause, 0u32))
                let blist = node(parsed, child(parsed, clause, 1u32))
                if !blist.kind.is(NodeKind.Bounds) { continue }
                if subj.kind.is(NodeKind.TypeBorrow) && subj.children.end - subj.children.begin == 1u32 {
                    var is_read_borrow = false
                    if let present(op) = subj.operation {
                        let osp = parsed.tokens[op as usize].span
                        is_read_borrow = read bytes[osp.begin as usize..osp.end as usize] == b"read"
                    }
                    if is_read_borrow {
                        let inner_subj = node(parsed, child(parsed, subj, 0u32))
                        let present(inner_pt) = resolve_pattern_pointee(store, sources, declarations, mounts, libraries,
                            ext_owner, substitutions, const_subs, inner_subj) else { return false }
                        for bi in blist.children.begin..blist.children.end {
                            let bnode = node(parsed, parsed.children[bi as usize])
                            let bhead = if bnode.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, bnode, 0u32)) } else { bnode }
                            if let success(req_iface) = capture nominal_bound(sources, declarations, module_mounts, libraries, ext_owner, bhead) {
                                if !has_universal_read_implementation(store, sources, declarations, mounts, libraries, inner_pt, req_iface) {
                                    return false
                                }
                            }
                        }
                        continue
                    }
                }
                let present(pt) = resolve_pattern_pointee(store, sources, declarations, mounts, libraries,
                    ext_owner, substitutions, const_subs, subj) else { continue }
                for bi in blist.children.begin..blist.children.end {
                    let bnode = node(parsed, parsed.children[bi as usize])
                    if !check_generic_bound_node(store, sources, declarations, mounts, libraries,
                        ext_owner, substitutions, const_subs, pt, bnode) {
                        return false
                    }
                }
            }
        }
    }
    if let present((cname, elem_scalar)) = take find_unbound_contract_array_const(store, sources, declarations, mounts, libraries,
        ext_owner, substitutions, const_params, const_subs, contract) {
        let lengths = collect_source_array_lengths(sources, elem_scalar)
        var any_registered = false
        for candidate_len in lengths.as_slice() {
            var trial_const_subs = Map<List<u8>, u64>()
            let _ = trial_const_subs.insert(cname.as_slice().to_vec(), candidate_len)
            if finalize_generic_extension_witness(store, sources, mut declarations, mounts, libraries,
                product, ext_owner, bound, contract, members, item.span, substitutions, trial_const_subs, mut defaults) {
                any_registered = true
            }
        }
        return any_registered
    }
    if contract.kind.is(NodeKind.TypeApply) {
        let c_args = node(parsed, child(parsed, contract, 1u32))
        for pos in c_args.children.begin..c_args.children.end {
            let raw = node(parsed, parsed.children[pos as usize])
            if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
            if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 { continue }
            let success(actual) = capture generic_type_argument(parsed, parsed.children[pos as usize]) else { continue }
            if !actual.kind.is(NodeKind.TypeApply) || resolve_pattern_pointee(store, sources, declarations, mounts, libraries,
                ext_owner, substitutions, const_subs, actual).is_present() { continue }
            let head = node(parsed, child(parsed, actual, 0u32))
            if !head.kind.is(NodeKind.TypeName) { continue }
            let success(present(NominalType.Product(origin))) = capture annotation_nominal(sources, declarations,
                module_mounts, libraries, ext_owner, head) else { continue }
            var registered = false
            for owner in 0usize..declarations.len() {
                for index in 0usize..declarations[owner].products.len() {
                    let present(app) = declarations[owner].products[index].application.as_view() else { continue }
                    if !app.origin.is(origin) { continue }
                    let present(identity) = store.find_identity_named(Pointee.Product(ProductId(owner, index))) else { continue }
                    var trial = Map<List<u8>, TypeIdentity>()
                    for entry in substitutions { let _ = trial.insert(entry.key.as_slice().to_vec(), entry.value) }
                    var trial_consts = Map<List<u8>, u64>()
                    for entry in const_subs { let _ = trial_consts.insert(entry.key.as_slice().to_vec(), entry.value) }
                    if !match_type_pattern(store, sources, declarations, mounts, libraries, ext_owner, param_names,
                        actual, identity, mut trial, const_params, mut trial_consts) ||
                        !generic_parameter_bounds_match(store, sources, declarations, mounts, libraries, ext_owner,
                            gp_node, trial, trial_consts) { continue }
                    if finalize_generic_extension_witness(store, sources, mut declarations, mounts, libraries,
                        product, ext_owner, bound, contract, members, item.span, trial, trial_consts, mut defaults) {
                        registered = true
                    }
                }
            }
            return registered
        }
    }
    finalize_generic_extension_witness(store, sources, mut declarations, mounts, libraries,
        product, ext_owner, bound, contract, members, item.span, substitutions, const_subs, mut defaults)
}

fn register_blanket_owned_iterables(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read libraries: Map<List<u8>, usize>): Unit {
    let present(iter_id) = core_interface_id(sources, declarations, libraries, b"iter", b"Iterator") else { return }
    let present(owned_id) = core_interface_id(sources, declarations, libraries, b"iter", b"OwnedIterable") else { return }
    let iterators = declarations[iter_id.module_index].interfaces.product_instances_with_associated(iter_id.index, b"Item".to_vec())
    let zero_span = Span(0u32, 0u32, 0u32)
    for (product, item_pt) in iterators.as_slice() {
        var assoc = Map<List<u8>, Pointee>()
        let _ = assoc.insert(b"Item".to_vec(), item_pt)
        let _ = assoc.insert(b"IntoIter".to_vec(), Pointee.Product(product))
        let _ = declarations[owned_id.module_index].interfaces.register_generic_witness(
            owned_id.index, interfaces.Target.Product(product), List<Pointee>(), assoc, zero_span)
    }
}

fn register_blanket_owned_iterable_for(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read libraries: Map<List<u8>, usize>, product: ProductId): Unit {
    let present(iter_id) = core_interface_id(sources, declarations, libraries, b"iter", b"Iterator") else { return }
    let present(owned_id) = core_interface_id(sources, declarations, libraries, b"iter", b"OwnedIterable") else { return }
    let iter_target = interfaces.Target.Product(product)
    let present(inst) = declarations[iter_id.module_index].interfaces.instance_index_for(iter_id.index, iter_target) else { return }
    let success(item_slot) = capture declarations[iter_id.module_index].interfaces.associated_index(iter_id.index, b"Item".to_vec(), Span(0u32, 0u32, 0u32)) else { return }
    if declarations[iter_id.module_index].interfaces.deferred_associated_type(inst, item_slot).is_present() ||
        declarations[iter_id.module_index].interfaces.deferred_associated_default(inst, item_slot).is_present() {
        return
    }
    let item_pt = declarations[iter_id.module_index].interfaces.associated_type(inst, item_slot)
    var assoc = Map<List<u8>, Pointee>()
    let _ = assoc.insert(b"Item".to_vec(), item_pt)
    let _ = assoc.insert(b"IntoIter".to_vec(), Pointee.Product(product))
    let _ = declarations[owned_id.module_index].interfaces.register_generic_witness(
        owned_id.index, iter_target, List<Pointee>(), assoc, Span(0u32, 0u32, 0u32))
}

internal fn register_any_witnesses(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    mut declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>): Unit {
    let present(any_id) = core_interface_id(sources, declarations, libraries, b"any", b"Any") else { return }
    var any_erased = false
    for entry in declarations[0usize].erased_interfaces.as_slice() {
        if entry.0 == any_id.module_index && entry.1 == any_id.index { any_erased = true; break }
    }
    if !any_erased { return }
    let any_mod = any_id.module_index
    let present(type_id_entry) = declarations[any_mod].type_names.get(b"TypeId".to_vec()) else { return }
    let NominalType.Product(type_id_product) = *type_id_entry else { return }
    let type_id_data = store.product_data(type_id_product)
    let any_source = source_file(sources, any_mod)
    let any_parsed = read any_source.syntax
    let any_bytes = any_source.bytes.as_slice()
    let any_mounts = read mounts[sources[any_mod].package_index]
    var method_info: (NodeId, NodeId, Span)? = none
    for extension in declarations[any_mod].generic_extensions.as_slice() {
        let item = node(any_parsed, extension.id)
        if !item.kind.is(NodeKind.Extension) { continue }
        let marked_unsafe = interfaces.unsafe_extension(any_bytes, any_parsed, extension)
        let offset = extension.offset + (marked_unsafe as u32) + 1u32
        let total = item.children.end - item.children.begin
        if total < offset + 3u32 { continue }
        let contract = node(any_parsed, child(any_parsed, item, offset + 1u32))
        let success(present(NominalType.Interface(bound))) = capture annotation_nominal(sources, declarations,
            any_mounts, libraries, any_mod, contract) else { continue }
        if bound.module_index != any_mod || bound.index != any_id.index { continue }
        let members = node(any_parsed, child(any_parsed, item, total - 1u32))
        if !members.kind.is(NodeKind.Members) { continue }
        for pos in members.children.begin..members.children.end {
            let mid = any_parsed.children[pos as usize]
            let member = node(any_parsed, mid)
            if !member.kind.is(NodeKind.Function) { continue }
            if let success(mshape) = capture interfaces.method_shape(any_bytes, any_parsed, member),
                mshape.name.as_slice() == b"type_id",
                let present(body) = mshape.body {
                method_info = present((mid, body, member.span))
                break
            }
        }
        if method_info.is_present() { break }
    }
    let present((method_decl, method_body, method_span)) = method_info else { return }
    var targets = List<interfaces.Target>()
    let scalars = alloc.vec.from_array([Scalar.I8, Scalar.I16, Scalar.I32, Scalar.I64, Scalar.Isize,
        Scalar.U8, Scalar.U16, Scalar.U32, Scalar.U64, Scalar.Usize,
        Scalar.F32, Scalar.F64, Scalar.Bool, Scalar.Char, Scalar.Unit])
    for s in scalars.as_slice() { targets.push(interfaces.Target.Scalar(s)) }
    for owner in 0usize..declarations.len() {
        for idx in 0usize..declarations[owner].products.len() {
            let header = read declarations[owner].products[idx]
            if header.parameters.is_empty() && header.regions.is_empty() {
                targets.push(interfaces.Target.Product(ProductId(owner, idx)))
            }
        }
    }
    let empty_assoc = Map<List<u8>, Pointee>()
    for target in targets.as_slice() {
        let pointee = target.pointee()
        let present(ti) = store.find_identity_named(pointee) else { continue }
        let present(self_place) = store.find_place(pointee, PointerAccess.Read) else { continue }
        let present(witness) = declarations[any_mod].interfaces.register_generic_witness(
            any_id.index, target, List<Pointee>(), empty_assoc, method_span) else { continue }
        let fn_idx = declarations[any_mod].functions.len()
        let sub_key = fn_idx
        var subs = Map<List<u8>, TypeIdentity>()
        let _ = subs.insert(b"T".to_vec(), ti)
        let _ = declarations[any_mod].member_substitutions.insert(sub_key, take subs)
        let param_owner = declarations[any_mod].parameters.len()
        declarations[any_mod].parameter_owners.push(param_owner)
        var locals = Map<List<u8>, usize>()
        let _ = locals.insert(b"self".to_vec(), 0usize)
        declarations[any_mod].parameters.push(take locals)
        declarations[any_mod].functions.push(Function(method_decl, method_body, type_id_data,
            alloc.vec.from_array([DataType.Store(self_place)]), false, 0usize, InlineHint.Default, false,
            false, none, none, none, none, List<usize>()))
        let witness_fn = FunctionId(any_mod, fn_idx)
        declarations[any_mod].interfaces.add_typed_default(witness, b"type_id".to_vec(), witness_fn)
    }
}

internal fn register_generic_implementations_for(read store: nylon_types.TypeStore, read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, product: ProductId): Unit {
    let present(app) = declarations[product.module_index].products[product.index].application.as_view() else { return }
    let target_origin = app.origin
    var work = List<(usize, ActiveItem)>()
    for owner in 0usize..sources.len() {
        if declarations[owner].generic_extensions.is_empty() { continue }
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let module_mounts = read mounts[sources[owner].package_index]
        for extension in declarations[owner].generic_extensions.as_slice() {
            let item = node(parsed, extension.id)
            if !item.kind.is(NodeKind.Extension) { continue }
            let marked_unsafe = interfaces.unsafe_extension(bytes, parsed, extension)
            let offset = extension.offset + (marked_unsafe as u32) + 1u32
            if item.children.end - item.children.begin < offset + 3u32 { continue }
            let target_node = node(parsed, child(parsed, item, offset))
            let head = if target_node.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, target_node, 0u32)) } else { target_node }
            if !head.kind.is(NodeKind.TypeName) { continue }
            let success(present(NominalType.Product(origin))) = capture annotation_nominal(sources, declarations,
                module_mounts, libraries, owner, head) else { continue }
            if origin.is(target_origin) { work.push((owner, extension)) }
        }
    }
    var pending_defaults = List<InterfaceDefault>()
    for _ in 0usize..3usize {
        var changed = false
        for (ext_owner, extension) in work.as_slice() {
            if try_register_generic_extension(store, sources, mut declarations, mounts, libraries,
                product, ext_owner, extension, mut pending_defaults) {
                changed = true
            }
        }
        if !changed { break }
    }
    for req in pending_defaults.as_slice() {
        let _ = capture materialize_interface_default(store, sources, mut declarations, layouts, mounts, libraries, req)
    }
    register_blanket_owned_iterable_for(sources, mut declarations, libraries, product)
}

internal fn register_generic_implementations(read store: nylon_types.TypeStore, read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut defaults: List<InterfaceDefault>): Unit {
    var by_origin = Map<(usize, usize), List<(usize, ActiveItem)>>()
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let module_mounts = read mounts[sources[owner].package_index]
        for extension in declarations[owner].generic_extensions.as_slice() {
            let item = node(parsed, extension.id)
            if !item.kind.is(NodeKind.Extension) { continue }
            let marked_unsafe = interfaces.unsafe_extension(bytes, parsed, extension)
            let offset = extension.offset + (marked_unsafe as u32) + 1u32
            if item.children.end - item.children.begin < offset + 3u32 { continue }
            let target_node = node(parsed, child(parsed, item, offset))
            let head = if target_node.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, target_node, 0u32)) } else { target_node }
            if !head.kind.is(NodeKind.TypeName) { continue }
            let success(present(NominalType.Product(origin))) = capture annotation_nominal(sources, declarations,
                module_mounts, libraries, owner, head) else { continue }
            let key = (origin.module_index, origin.index)
            var entries = match take by_origin.remove(key) {
                present(existing) => take existing,
                none => List<(usize, ActiveItem)>()
            }
            entries.push((owner, extension))
            let _ = by_origin.insert(key, take entries)
        }
    }
    var work = List<(ProductId, usize, ActiveItem)>()
    for owner in 0usize..declarations.len() {
        for idx in 0usize..declarations[owner].products.len() {
            let header = read declarations[owner].products[idx]
            let key = if let present(app) = header.application.as_view() {
                (app.origin.module_index, app.origin.index)
            } else if header.parameters.is_empty() && !header.regions.is_empty() {
                (owner, idx)
            } else { continue }
            let present(exts) = by_origin.get(key) else { continue }
            for (ext_owner, ext) in exts.as_slice() {
                work.push((ProductId(owner, idx), ext_owner, ext))
            }
        }
    }
    for _ in 0usize..3usize {
        var changed = false
        for (product, ext_owner, extension) in work.as_slice() {
            if try_register_generic_extension(store, sources, mut declarations, mounts, libraries,
                product, ext_owner, extension, mut defaults) {
                changed = true
            }
        }
        if !changed { break }
    }
    register_blanket_owned_iterables(sources, mut declarations, libraries)
}

enum CoherenceTerm {
    Var(usize),
    Scalar(Scalar),
    Text,
    Product(usize, usize, List<usize>),
    Enum(usize, usize, List<usize>),
    Callable(u8, List<usize>, usize),
    Tuple(List<usize>),
    Slice(usize),
    Array(usize, List<u8>),
    Optional(usize),
    Pointer(u8, usize),
    Borrow(u8, usize),
    Opaque(List<u8>)
}

copy enum CoherenceBound {
    FunctionPointer,
    Copy,
    // The contract and the term of its first type argument (`U: From<T>`).
    Interface(usize, usize, usize?)
}

type CoherenceImpl {
    owner: usize
    span: Span
    is_library: bool
    var_begin: usize
    var_end: usize
    terms: List<usize>
}

fn coherence_add_bound_node(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, read params: Map<List<u8>, usize>, mut arena: List<CoherenceTerm>,
    bound: SyntaxNode, mut out: List<CoherenceBound>): Unit {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let head = if bound.kind.is(NodeKind.TypeApply) && bound.children.end > bound.children.begin {
        node(parsed, child(parsed, bound, 0u32))
    } else { bound }
    if !head.kind.is(NodeKind.TypeName) || head.children.end == head.children.begin { return }
    let seg_count = head.children.end - head.children.begin
    let last_seg = node(parsed, child(parsed, head, seg_count - 1u32))
    let last_raw = read bytes[last_seg.span.begin as usize..last_seg.span.end as usize]
    if last_raw == b"FunctionPointer" {
        out.push(CoherenceBound.FunctionPointer)
        return
    }
    if last_raw == b"Copy" {
        out.push(CoherenceBound.Copy)
        return
    }
    if last_raw == b"Send" || last_raw == b"Shareable" || last_raw == b"Unpin" || last_raw == b"Sized" {
        return
    }
    if let success(present(NominalType.Interface(iface_id))) = capture annotation_nominal(
        sources, declarations, mounts, libraries, owner, head) {
        var argument: usize? = none
        if bound.kind.is(NodeKind.TypeApply) && bound.children.end - bound.children.begin >= 2u32 {
            let applied = node(parsed, child(parsed, bound, 1u32))
            for pos in applied.children.begin..applied.children.end {
                let raw = node(parsed, parsed.children[pos as usize])
                if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 { continue }
                if let success(actual) = capture generic_type_argument(parsed, parsed.children[pos as usize]) {
                    argument = present(coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena, actual))
                }
                break
            }
        }
        out.push(CoherenceBound.Interface(iface_id.module_index, iface_id.index, argument))
    }
}

fn coherence_add_bounds(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, read params: Map<List<u8>, usize>, mut arena: List<CoherenceTerm>,
    item: SyntaxNode, mut out: List<CoherenceBound>): Unit {
    let parsed = read source_file(sources, owner).syntax
    if item.kind.is(NodeKind.Bounds) {
        for pos in item.children.begin..item.children.end {
            coherence_add_bound_node(sources, declarations, mounts, libraries, owner, params, mut arena,
                node(parsed, parsed.children[pos as usize]), mut out)
        }
        return
    }
    coherence_add_bound_node(sources, declarations, mounts, libraries, owner, params, mut arena, item, mut out)
}

copy enum CoherenceMatch { Proven, Disproven, Recursive, DepthLimit }

fn coherence_var_bounds_ok(read declarations: List<Declarations>, read arena: List<CoherenceTerm>,
    read subst: List<usize?>, read var_bounds: List<List<CoherenceBound>>,
    read by_contract: Map<(usize, usize), List<CoherenceImpl>>, vid: usize, mut visited: List<(usize, usize, usize)>): CoherenceMatch {
    if var_bounds[vid].is_empty() { return CoherenceMatch.Proven }
    let present(raw_tid) = subst[vid] else { return CoherenceMatch.Proven }
    let tid = coherence_deref(arena, subst, raw_tid)
    match read arena[tid] {
        CoherenceTerm.Var(_) => { return CoherenceMatch.Proven },
        _ => {}
    }
    var outcome = CoherenceMatch.Proven
    for bound in var_bounds[vid].as_slice() {
        match bound {
            CoherenceBound.FunctionPointer => {
                match read arena[tid] {
                    CoherenceTerm.Callable(_, _, _) => {},
                    _ => { return CoherenceMatch.Disproven }
                }
            },
            CoherenceBound.Copy => {
                match read arena[tid] {
                    CoherenceTerm.Product(pm, pi, _) => {
                        if !declarations[pm].products[pi].copyable { return CoherenceMatch.Disproven }
                    },
                    CoherenceTerm.Enum(em, ei, _) => {
                        if !declarations[em].enumerations[ei].copyable { return CoherenceMatch.Disproven }
                    },
                    CoherenceTerm.Slice(_) => { return CoherenceMatch.Disproven },
                    CoherenceTerm.Borrow(is_mut, _) => {
                        if is_mut != 0u8 { return CoherenceMatch.Disproven }
                    },
                    _ => {}
                }
            },
            CoherenceBound.Interface(bm, bi, argument) => {
                match read arena[tid] {
                    CoherenceTerm.Product(_, _, _) | CoherenceTerm.Enum(_, _, _) => {
                        match coherence_term_implements(declarations, arena, subst, var_bounds, by_contract, bm, bi, tid, argument, mut visited) {
                            CoherenceMatch.Proven => {},
                            CoherenceMatch.Recursive => {
                                if let CoherenceMatch.Proven = outcome { outcome = CoherenceMatch.Recursive }
                            },
                            CoherenceMatch.DepthLimit => { return CoherenceMatch.DepthLimit },
                            CoherenceMatch.Disproven => { return CoherenceMatch.Disproven }
                        }
                    },
                    _ => {}
                }
            }
        }
    }
    outcome
}

fn coherence_term_implements(read declarations: List<Declarations>, read arena: List<CoherenceTerm>,
    read subst: List<usize?>, read var_bounds: List<List<CoherenceBound>>,
    read by_contract: Map<(usize, usize), List<CoherenceImpl>>,
    bm: usize, bi: usize, target_tid: usize, argument: usize?, mut visited: List<(usize, usize, usize)>): CoherenceMatch {
    for seen in visited.as_slice() {
        if seen.0 == bm && seen.1 == bi && seen.2 == target_tid { return CoherenceMatch.Recursive }
    }
    if visited.len() >= 64usize { return CoherenceMatch.DepthLimit }
    visited.push((bm, bi, target_tid))
    let present(bucket) = by_contract.get((bm, bi)) else {
        let _ = visited.pop()
        return CoherenceMatch.Disproven
    }
    var saw_depth_limit = false
    for imp in bucket.as_slice() {
        if imp.terms.is_empty() { continue }
        var check_subst = with_capacity<usize?>(subst.len())
        for s in subst.as_slice() { check_subst.push(s) }
        var aliased = false
        for v in imp.var_begin..imp.var_end {
            if coherence_occurs(arena, subst, v, target_tid) {
                aliased = true
                break
            }
            check_subst[v] = none
        }
        if aliased {
            let _ = visited.pop()
            return CoherenceMatch.Recursive
        }
        if !coherence_unify(arena, mut check_subst, imp.terms[0], target_tid) { continue }
        if let present(wanted) = argument, imp.terms.len() >= 2usize,
            !coherence_unify(arena, mut check_subst, imp.terms[1], wanted) { continue }
        var imp_status = CoherenceMatch.Proven
        for v in imp.var_begin..imp.var_end {
            match coherence_var_bounds_ok(declarations, arena, check_subst, var_bounds, by_contract, v, mut visited) {
                CoherenceMatch.Proven => {},
                CoherenceMatch.Recursive => {
                    if let CoherenceMatch.Proven = imp_status { imp_status = CoherenceMatch.Recursive }
                },
                CoherenceMatch.DepthLimit => {
                    imp_status = CoherenceMatch.DepthLimit
                    break
                },
                CoherenceMatch.Disproven => {
                    imp_status = CoherenceMatch.Disproven
                    break
                }
            }
        }
        match imp_status {
            CoherenceMatch.Proven | CoherenceMatch.Recursive => {
                let _ = visited.pop()
                return imp_status
            },
            CoherenceMatch.DepthLimit => { saw_depth_limit = true },
            CoherenceMatch.Disproven => {}
        }
    }
    let _ = visited.pop()
    if saw_depth_limit { CoherenceMatch.DepthLimit } else { CoherenceMatch.Disproven }
}

fn coherence_bounds_satisfied(read declarations: List<Declarations>, read arena: List<CoherenceTerm>,
    read subst: List<usize?>, read var_bounds: List<List<CoherenceBound>>,
    read by_contract: Map<(usize, usize), List<CoherenceImpl>>): CoherenceMatch {
    var visited = List<(usize, usize, usize)>()
    var status = CoherenceMatch.Proven
    for vid in 0usize..var_bounds.len() {
        match coherence_var_bounds_ok(declarations, arena, subst, var_bounds, by_contract, vid, mut visited) {
            CoherenceMatch.Proven => {},
            CoherenceMatch.Recursive => {
                if let CoherenceMatch.Proven = status { status = CoherenceMatch.Recursive }
            },
            CoherenceMatch.DepthLimit => { status = CoherenceMatch.DepthLimit },
            CoherenceMatch.Disproven => { return CoherenceMatch.Disproven }
        }
    }
    status
}

fn extension_has_fallback(read bytes: [u8], read parsed: nylon_syntax.Parsed, extension: ActiveItem): bool {
    let item = node(parsed, extension.id)
    for i in 0u32..extension.offset {
        let attr = node(parsed, child(parsed, item, i))
        if !attr.kind.is(NodeKind.Attribute) || attr.children.end == attr.children.begin { continue }
        let head = node(parsed, child(parsed, attr, 0u32))
        if read bytes[head.span.begin as usize..head.span.end as usize] == b"fallback" { return true }
    }
    false
}

fn coherence_lower(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, read params: Map<List<u8>, usize>, mut arena: List<CoherenceTerm>,
    annotation: SyntaxNode): usize {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var cur = annotation
    while cur.kind.is(NodeKind.TypeGroup) || cur.kind.is(NodeKind.TypeSources) {
        if cur.children.end == cur.children.begin { break }
        cur = node(parsed, child(parsed, cur, 0u32))
    }
    if cur.kind.is(NodeKind.TypeName) {
        if cur.children.end - cur.children.begin == 1u32 {
            let raw = read bytes[cur.span.begin as usize..cur.span.end as usize]
            if let present(found) = params.get(raw.to_vec()) { return *found }
            if raw == b"Never" {
                let id = arena.len()
                arena.push(CoherenceTerm.Scalar(Scalar.Never))
                return id
            }
            if let present(s) = primitive_scalar(raw) {
                let id = arena.len()
                arena.push(CoherenceTerm.Scalar(s))
                return id
            }
        }
        if let success(present(nom)) = capture annotation_nominal(sources, declarations, mounts, libraries, owner, cur) {
            match nom {
                NominalType.Product(p) => {
                    let id = arena.len()
                    arena.push(CoherenceTerm.Product(p.module_index, p.index, List<usize>()))
                    return id
                },
                NominalType.Enumeration(e) => {
                    let id = arena.len()
                    arena.push(CoherenceTerm.Enum(e.module_index, e.index, List<usize>()))
                    return id
                },
                NominalType.Text => {
                    let id = arena.len()
                    arena.push(CoherenceTerm.Text)
                    return id
                },
                _ => {}
            }
        }
        let id = arena.len()
        arena.push(CoherenceTerm.Opaque(bytes[cur.span.begin as usize..cur.span.end as usize].to_vec()))
        return id
    }
    if cur.kind.is(NodeKind.TypeApply) && cur.children.end - cur.children.begin >= 2u32 {
        let head = node(parsed, child(parsed, cur, 0u32))
        let args_node = node(parsed, child(parsed, cur, 1u32))
        var args = List<usize>()
        for pos in args_node.children.begin..args_node.children.end {
            let raw = node(parsed, parsed.children[pos as usize])
            if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
            if let success(actual) = capture generic_type_argument(parsed, parsed.children[pos as usize]) {
                args.push(coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena, actual))
            } else {
                // A constant argument (`Key<18446744073709551616>`) distinguishes implementations by its value.
                args.push(arena.len())
                arena.push(CoherenceTerm.Opaque(bytes[raw.span.begin as usize..raw.span.end as usize].to_vec()))
            }
        }
        if let success(present(nom)) = capture annotation_nominal(sources, declarations, mounts, libraries, owner, head) {
            match nom {
                NominalType.Product(p) => {
                    let id = arena.len()
                    arena.push(CoherenceTerm.Product(p.module_index, p.index, take args))
                    return id
                },
                NominalType.Enumeration(e) => {
                    let id = arena.len()
                    arena.push(CoherenceTerm.Enum(e.module_index, e.index, take args))
                    return id
                },
                _ => {}
            }
        }
        let id = arena.len()
        arena.push(CoherenceTerm.Opaque(bytes[cur.span.begin as usize..cur.span.end as usize].to_vec()))
        return id
    }
    if cur.kind.is(NodeKind.TypeCallable) {
        let count = cur.children.end - cur.children.begin
        let off = if count > 0u32 && (node(parsed, child(parsed, cur, 0u32)).kind.is(NodeKind.TypeModifier) ||
            node(parsed, child(parsed, cur, 0u32)).kind.is(NodeKind.Modifier)) { 1u32 } else { 0u32 }
        if count >= off + 2u32 {
            let list = node(parsed, child(parsed, cur, off))
            var pterms = List<usize>()
            if list.kind.is(NodeKind.TypeParameters) {
                for pos in list.children.begin..list.children.end {
                    let param = node(parsed, parsed.children[pos as usize])
                    let pcount = param.children.end - param.children.begin
                    if pcount > 0u32 {
                        let ptype = node(parsed, child(parsed, param, pcount - 1u32))
                        pterms.push(coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena, ptype))
                    }
                }
            }
            let rnode = node(parsed, child(parsed, cur, off + 1u32))
            let rterm = coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena, rnode)
            let id = arena.len()
            arena.push(CoherenceTerm.Callable(if off > 0u32 { 1u8 } else { 0u8 }, take pterms, rterm))
            return id
        }
    }
    if cur.kind.is(NodeKind.TypeTuple) {
        var elems = List<usize>()
        for pos in cur.children.begin..cur.children.end {
            elems.push(coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena,
                node(parsed, parsed.children[pos as usize])))
        }
        let id = arena.len()
        arena.push(CoherenceTerm.Tuple(take elems))
        return id
    }
    if cur.kind.is(NodeKind.TypeSlice) && cur.children.end > cur.children.begin {
        let inner = coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena,
            node(parsed, child(parsed, cur, 0u32)))
        let id = arena.len()
        arena.push(CoherenceTerm.Slice(inner))
        return id
    }
    if cur.kind.is(NodeKind.TypeArray) && cur.children.end - cur.children.begin >= 2u32 {
        let inner = coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena,
            node(parsed, child(parsed, cur, 0u32)))
        let len_node = node(parsed, child(parsed, cur, 1u32))
        let id = arena.len()
        arena.push(CoherenceTerm.Array(inner, bytes[len_node.span.begin as usize..len_node.span.end as usize].to_vec()))
        return id
    }
    if cur.kind.is(NodeKind.TypeOptional) && cur.children.end > cur.children.begin {
        let inner = coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena,
            node(parsed, child(parsed, cur, 0u32)))
        let id = arena.len()
        arena.push(CoherenceTerm.Optional(inner))
        return id
    }
    if (cur.kind.is(NodeKind.TypePointer) || cur.kind.is(NodeKind.TypeBorrow)) && cur.children.end > cur.children.begin {
        let raw = read bytes[cur.span.begin as usize..cur.span.end as usize]
        let is_mut: u8 = if raw.len() >= 3usize && raw[0usize] == b'm' && raw[1usize] == b'u' && raw[2usize] == b't' { 1u8 } else { 0u8 }
        let inner = coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena,
            node(parsed, child(parsed, cur, 0u32)))
        let id = arena.len()
        if cur.kind.is(NodeKind.TypePointer) { arena.push(CoherenceTerm.Pointer(is_mut, inner)) }
        else { arena.push(CoherenceTerm.Borrow(is_mut, inner)) }
        return id
    }
    let id = arena.len()
    arena.push(CoherenceTerm.Opaque(bytes[cur.span.begin as usize..cur.span.end as usize].to_vec()))
    id
}

fn coherence_deref(read arena: List<CoherenceTerm>, read subst: List<usize?>, start: usize): usize {
    var cur = start
    for _ in 0usize..64usize {
        match read arena[cur] {
            CoherenceTerm.Var(v) => {
                if v < subst.len(), let present(next) = subst[v] { cur = next } else { break }
            },
            _ => { break }
        }
    }
    cur
}

fn coherence_occurs(read arena: List<CoherenceTerm>, read subst: List<usize?>, target: usize, term: usize): bool {
    let cur = coherence_deref(arena, subst, term)
    match read arena[cur] {
        CoherenceTerm.Var(v) => v == target,
        CoherenceTerm.Product(_, _, args) => {
            for a in args.as_slice() {
                if coherence_occurs(arena, subst, target, a) { return true }
            }
            false
        },
        CoherenceTerm.Enum(_, _, args) => {
            for a in args.as_slice() {
                if coherence_occurs(arena, subst, target, a) { return true }
            }
            false
        },
        CoherenceTerm.Callable(_, params, ret) => {
            for p in params.as_slice() {
                if coherence_occurs(arena, subst, target, p) { return true }
            }
            coherence_occurs(arena, subst, target, ret)
        },
        CoherenceTerm.Tuple(elems) => {
            for e in elems.as_slice() {
                if coherence_occurs(arena, subst, target, e) { return true }
            }
            false
        },
        CoherenceTerm.Slice(inner) => coherence_occurs(arena, subst, target, inner),
        CoherenceTerm.Array(inner, _) => coherence_occurs(arena, subst, target, inner),
        CoherenceTerm.Optional(inner) => coherence_occurs(arena, subst, target, inner),
        CoherenceTerm.Pointer(_, inner) => coherence_occurs(arena, subst, target, inner),
        CoherenceTerm.Borrow(_, inner) => coherence_occurs(arena, subst, target, inner),
        _ => false
    }
}

fn coherence_unify(read arena: List<CoherenceTerm>, mut subst: List<usize?>, left: usize, right: usize): bool {
    let a = coherence_deref(arena, subst, left)
    let b = coherence_deref(arena, subst, right)
    if a == b { return true }
    match read arena[a] {
        CoherenceTerm.Var(v) => {
            if coherence_occurs(arena, subst, v, b) { return false }
            subst[v] = present(b)
            return true
        },
        _ => {}
    }
    match read arena[b] {
        CoherenceTerm.Var(v) => {
            if coherence_occurs(arena, subst, v, a) { return false }
            subst[v] = present(a)
            return true
        },
        _ => {}
    }
    match read arena[a] {
        CoherenceTerm.Scalar(x) => {
            match read arena[b] {
                CoherenceTerm.Scalar(y) => x.is(y),
                _ => false
            }
        },
        CoherenceTerm.Text => {
            match read arena[b] {
                CoherenceTerm.Text => true,
                _ => false
            }
        },
        CoherenceTerm.Product(m1, i1, args1) => {
            match read arena[b] {
                CoherenceTerm.Product(m2, i2, args2) => {
                    if m1 != m2 || i1 != i2 || args1.len() != args2.len() { return false }
                    for idx in 0usize..args1.len() {
                        if !coherence_unify(arena, mut subst, args1[idx], args2[idx]) { return false }
                    }
                    true
                },
                _ => false
            }
        },
        CoherenceTerm.Enum(m1, i1, args1) => {
            match read arena[b] {
                CoherenceTerm.Enum(m2, i2, args2) => {
                    if m1 != m2 || i1 != i2 || args1.len() != args2.len() { return false }
                    for idx in 0usize..args1.len() {
                        if !coherence_unify(arena, mut subst, args1[idx], args2[idx]) { return false }
                    }
                    true
                },
                _ => false
            }
        },
        CoherenceTerm.Callable(f1, p1, r1) => {
            match read arena[b] {
                CoherenceTerm.Callable(f2, p2, r2) => {
                    if f1 != f2 || p1.len() != p2.len() { return false }
                    for idx in 0usize..p1.len() {
                        if !coherence_unify(arena, mut subst, p1[idx], p2[idx]) { return false }
                    }
                    coherence_unify(arena, mut subst, r1, r2)
                },
                _ => false
            }
        },
        CoherenceTerm.Tuple(e1) => {
            match read arena[b] {
                CoherenceTerm.Tuple(e2) => {
                    if e1.len() != e2.len() { return false }
                    for idx in 0usize..e1.len() {
                        if !coherence_unify(arena, mut subst, e1[idx], e2[idx]) { return false }
                    }
                    true
                },
                _ => false
            }
        },
        CoherenceTerm.Slice(x) => {
            match read arena[b] {
                CoherenceTerm.Slice(y) => coherence_unify(arena, mut subst, x, y),
                _ => false
            }
        },
        CoherenceTerm.Array(x, l1) => {
            match read arena[b] {
                CoherenceTerm.Array(y, l2) => {
                    if l1.as_slice() != l2.as_slice() { return false }
                    coherence_unify(arena, mut subst, x, y)
                },
                _ => false
            }
        },
        CoherenceTerm.Optional(x) => {
            match read arena[b] {
                CoherenceTerm.Optional(y) => coherence_unify(arena, mut subst, x, y),
                _ => false
            }
        },
        CoherenceTerm.Pointer(m1, x) => {
            match read arena[b] {
                CoherenceTerm.Pointer(m2, y) => m1 == m2 && coherence_unify(arena, mut subst, x, y),
                _ => false
            }
        },
        CoherenceTerm.Borrow(m1, x) => {
            match read arena[b] {
                CoherenceTerm.Borrow(m2, y) => m1 == m2 && coherence_unify(arena, mut subst, x, y),
                _ => false
            }
        },
        CoherenceTerm.Opaque(x) => {
            match read arena[b] {
                CoherenceTerm.Opaque(y) => x.as_slice() == y.as_slice(),
                _ => false
            }
        },
        _ => false
    }
}

fn collect_coherence_impl(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>,
    owner: usize, is_library: bool, extension: ActiveItem, is_generic: bool,
    clone_iface: (usize, usize)?, mut arena: List<CoherenceTerm>, mut var_bounds: List<List<CoherenceBound>>,
    mut next_var: usize, mut by_contract: Map<(usize, usize), List<CoherenceImpl>>): Unit throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let item = node(parsed, extension.id)
    if item.kind.is(NodeKind.NegativeExtension) { return }
    if extension_has_fallback(bytes, parsed, extension) { return }
    let marked_unsafe = interfaces.unsafe_extension(bytes, parsed, extension)
    let total = item.children.end - item.children.begin
    let mut_off = extension.offset + (marked_unsafe as u32)
    let var_begin = next_var
    var params = Map<List<u8>, usize>()
    let target_offset = if is_generic {
        if mut_off >= total { return }
        let gp = node(parsed, child(parsed, item, mut_off))
        if gp.kind.is(NodeKind.GenericParameters) {
            for pos in gp.children.begin..gp.children.end {
                let param = node(parsed, parsed.children[pos as usize])
                let pcount = param.children.end - param.children.begin
                if pcount == 0u32 { continue }
                if let success(pname) = take capture name(bytes, parsed, node(parsed, child(parsed, param, 0u32))) {
                    let vid = next_var
                    next_var += 1usize
                    let tid = arena.len()
                    arena.push(CoherenceTerm.Var(vid))
                    let _ = params.insert(pname.as_slice().to_vec(), tid)
                    var bounds = List<CoherenceBound>()
                    for bpos in 1u32..pcount {
                        coherence_add_bounds(sources, declarations, mounts, libraries, owner, params, mut arena,
                            node(parsed, child(parsed, param, bpos)), mut bounds)
                    }
                    var_bounds.push(take bounds)
                }
            }
            mut_off + 1u32
        } else { mut_off }
    } else { mut_off }
    if total < target_offset + 3u32 { return }
    let target_node = node(parsed, child(parsed, item, target_offset))
    let contract_node = node(parsed, child(parsed, item, target_offset + 1u32))
    let c_head = if contract_node.kind.is(NodeKind.TypeApply) {
        node(parsed, child(parsed, contract_node, 0u32))
    } else { contract_node }
    if !c_head.kind.is(NodeKind.TypeName) { return }
    let success(present(NominalType.Interface(iface_id))) = capture annotation_nominal(
        sources, declarations, mounts, libraries, owner, c_head) else { return }
    if let present((cm, ci)) = clone_iface, iface_id.module_index == cm && iface_id.index == ci {
        var unwrapped = target_node
        while unwrapped.kind.is(NodeKind.TypeGroup) && unwrapped.children.end > unwrapped.children.begin {
            unwrapped = node(parsed, child(parsed, unwrapped, 0u32))
        }
        if unwrapped.kind.is(NodeKind.TypeCallable) {
            throw CheckError(CheckPhase.Type, item.span, "overlapping implementations cannot be selected by order")
        }
    }
    if target_offset + 3u32 < total {
        let maybe_clause = node(parsed, child(parsed, item, target_offset + 2u32))
        if maybe_clause.kind.is(NodeKind.Constraints) {
            for pos in maybe_clause.children.begin..maybe_clause.children.end {
                let entry = node(parsed, parsed.children[pos as usize])
                if !entry.kind.is(NodeKind.Constraint) || entry.children.end - entry.children.begin != 2u32 { continue }
                let lhs = node(parsed, child(parsed, entry, 0u32))
                let rhs = node(parsed, child(parsed, entry, 1u32))
                if rhs.kind.is(NodeKind.Bounds) {
                    if lhs.kind.is(NodeKind.TypeName) && lhs.children.end - lhs.children.begin == 1u32 {
                        let lname = bytes[lhs.span.begin as usize..lhs.span.end as usize].to_vec()
                        if let present(tid) = params.get(lname) {
                            let target_tid = *tid
                            var variable: usize? = none
                            match read arena[target_tid] {
                                CoherenceTerm.Var(vid) => { variable = present(vid) },
                                _ => {}
                            }
                            if let present(vid) = variable {
                                coherence_add_bounds(sources, declarations, mounts, libraries, owner, params, mut arena, rhs,
                                    mut var_bounds[vid])
                            }
                        }
                    }
                    continue
                }
                if lhs.kind.is(NodeKind.TypeName) && lhs.children.end - lhs.children.begin == 1u32 {
                    let lname = bytes[lhs.span.begin as usize..lhs.span.end as usize].to_vec()
                    if params.contains_key(lname) {
                        let rhs_term = coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena, rhs)
                        let _ = params.insert(take lname, rhs_term)
                    }
                }
            }
        }
    }
    var terms = List<usize>()
    terms.push(coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena, target_node))
    if contract_node.kind.is(NodeKind.TypeApply) && contract_node.children.end - contract_node.children.begin >= 2u32 {
        let c_args = node(parsed, child(parsed, contract_node, 1u32))
        for pos in c_args.children.begin..c_args.children.end {
            let raw = node(parsed, parsed.children[pos as usize])
            if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
            if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 { continue }
            if let success(actual) = capture generic_type_argument(parsed, parsed.children[pos as usize]) {
                terms.push(coherence_lower(sources, declarations, mounts, libraries, owner, params, mut arena, actual))
            }
        }
    }
    let key = (iface_id.module_index, iface_id.index)
    let entry = CoherenceImpl(owner, item.span, is_library, var_begin, next_var, take terms)
    let present(bucket) = by_contract.get_mut(key) else {
        var bucket = List<CoherenceImpl>()
        bucket.push(take entry)
        let _ = by_contract.insert(key, take bucket)
        return
    }
    bucket.push(take entry)
}

internal fn check_implementation_coherence(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    var library_packages = Set<usize>()
    for pkg_name in [b"core".to_vec(), b"alloc".to_vec(), b"std".to_vec()] {
        if let present(root) = libraries.get(pkg_name) {
            let _ = library_packages.insert(sources[*root].package_index)
        }
    }
    let clone_iface: (usize, usize)? = if let present(core) = libraries.get(b"core".to_vec()),
        let present(clone_mod) = declared_module(sources, *core, b"clone".to_vec()),
        let present(found) = declarations[clone_mod.index].type_names.get(b"Clone".to_vec()),
        let NominalType.Interface(cid) = *found {
        present((cid.module_index, cid.index))
    } else { none }
    var arena = List<CoherenceTerm>()
    var var_bounds = List<List<CoherenceBound>>()
    var next_var = 0usize
    var by_contract = Map<(usize, usize), List<CoherenceImpl>>()
    for owner in 0usize..sources.len() {
        let package_index = sources[owner].package_index
        let is_lib = library_packages.contains(package_index)
        let module_mounts = read mounts[package_index]
        for index in 0usize..declarations[owner].nominal_implementations.len() {
            try collect_coherence_impl(sources, declarations, module_mounts, libraries, owner, is_lib,
                declarations[owner].nominal_implementations[index], false, clone_iface, mut arena, mut var_bounds,
                mut next_var, mut by_contract)
        }
        for index in 0usize..declarations[owner].generic_extensions.len() {
            try collect_coherence_impl(sources, declarations, module_mounts, libraries, owner, is_lib,
                declarations[owner].generic_extensions[index], true, clone_iface, mut arena, mut var_bounds,
                mut next_var, mut by_contract)
        }
    }
    for key in by_contract.keys() {
        let present(bucket) = by_contract.get(key) else { continue }
        if bucket.len() < 2usize { continue }
        for i in 0usize..bucket.len() {
            for j in (i + 1usize)..bucket.len() {
                let a = read bucket[i]
                let b = read bucket[j]
                if a.is_library && b.is_library { continue }
                if a.terms.len() != b.terms.len() { continue }
                var subst = with_capacity<usize?>(next_var)
                for _ in 0usize..next_var { subst.push(none) }
                var unified = true
                for k in 0usize..a.terms.len() {
                    if !coherence_unify(arena, mut subst, a.terms[k], b.terms[k]) {
                        unified = false
                        break
                    }
                }
                if unified {
                    let bound_status = coherence_bounds_satisfied(declarations, arena, subst, var_bounds, by_contract)
                    let report = if a.is_library { b.span }
                        else if b.is_library { a.span }
                        else if a.span.source == b.span.source {
                            if b.span.begin >= a.span.begin { b.span } else { a.span }
                        } else if b.owner > a.owner { b.span } else { a.span }
                    match bound_status {
                        CoherenceMatch.Proven | CoherenceMatch.Recursive =>
                            throw CheckError(CheckPhase.Type, report, "overlapping implementations cannot be selected by order"),
                        CoherenceMatch.DepthLimit =>
                            throw CheckError(CheckPhase.Type, report, "coherence check exceeded recursion depth limit"),
                        CoherenceMatch.Disproven => {}
                    }
                }
            }
        }
    }
}
