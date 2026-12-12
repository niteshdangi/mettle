import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List, with_capacity }
import mettle_foundation.Span
import mettle_syntax.{ NodeId, NodeKind, SyntaxNode }
import mettle_types.{ DataType, FieldType, Pointee, ProductId, Scalar, TypeIdentity }
import super.super.{ ActiveItem, AssociatedEquality, AssociatedRequirement, CheckError, CheckPhase, Declarations, Enumeration, Function, FunctionId, NominalType, ProductState, SourceModule, annotation_nominal, atomic_scalar_field, child, declared_module, function_attributes, generic_type_argument, has_byte_tail, inside_module, name, node, nominal_bound, owned_product_value, parameter_annotation, product_pointee, read_product_type, signature_type, source_file, unsupported }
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

internal fn require_interface_proof(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read libraries: Map<List<u8>, usize>, contract: interfaces.InterfaceId,
    target: interfaces.Target, read equalities: Map<usize, Pointee>, span: Span,
    take positional: List<Pointee> = List<Pointee>()): Unit throws CheckError {
    let present(marker) = unwind_marker(sources, declarations, libraries, contract) else {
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
            match field.field_type {
                FieldType.Scalar(_) => {},
                FieldType.Product(child) => pending.push(child),
                _ => { throw unsupported(span) }
            }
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

internal fn register_nominal_implementations(read sources: List<SourceModule>, mut declarations: List<Declarations>,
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
                    if marker == b"Transferable" || marker == b"Shareable" || marker == b"Copy" || marker == b"Sized" {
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
            if annotation.kind.is(NodeKind.TypeSlice) { continue }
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
                    let tail = has_byte_tail(state)
                    if !state.value_eligible && !tail && state.layout.is_none() &&
                        !owned_product_value(declarations, layouts, product) { throw unsupported(annotation.span) }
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
                if marker == b"Transferable" || marker == b"Shareable" || marker == b"Copy" || marker == b"Sized" {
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
                    if argument.kind.is(NodeKind.TypeArray) || argument.kind.is(NodeKind.TypeSlice) {
                        non_pointee_arg = true
                        break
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
                            Pointee.Scalar(s) => Pointee.OptionalScalar(s),
                            Pointee.Product(p) => Pointee.OptionalProduct(p),
                            Pointee.Enumeration(e) => Pointee.OptionalEnumeration(e),
                            _ => Pointee.Scalar(Scalar.Unit)
                        }
                    } else { Pointee.Scalar(Scalar.Unit) }
                } else { try product_pointee(sources, declarations, assoc_mounts, libraries, assoc_scope, receiver_product, annotation) }
                if declarations[definition.module_index].interfaces.associated_is_family(definition.index, slot) {
                    if let Pointee.Product(id) = ty {
                        let header = read declarations[id.module_index].products[id.index]
                        let state = read layouts[id.module_index][id.index]
                        if !header.regions.is_empty() || state.region_field.is_present() ||
                            (!state.value_eligible && !owned_product_value(declarations, layouts, id)) {
                            throw unsupported(annotation.span)
                        }
                    } else if let Pointee.Enumeration(id) = ty {
                        let header = read declarations[id.module_index].enumerations[id.index]
                        if !header.regions.is_empty() || !header.copyable { throw unsupported(annotation.span) }
                    }
                }
                declarations[definition.module_index].interfaces.resolve_associated_type(implementation.index, slot, ty)
            }
            declarations[owner].implementations.push(take implementation)
        }
    }
}

internal fn check_associated_bounds(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>): Unit throws CheckError {
    var pending = Map<(usize, usize), List<AssociatedRequirement>>()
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
            for (slot, id) in annotations {
                let bounds = node(parsed, id)
                for position in bounds.children.begin..bounds.children.end {
                    let bound = node(parsed, parsed.children[position as usize])
                    if bound.kind.is(NodeKind.TypeName) && bound.children.end - bound.children.begin == 1u32 {
                        let spelling = read bytes[bound.span.begin as usize..bound.span.end as usize]
                        if spelling == b"unsized" || spelling == b"Sized" || spelling == b"Static" ||
                            spelling == b"Copy" || spelling == b"Transferable" || spelling == b"Shareable" {
                            continue
                        }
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
            let _ = pending.insert((owner, index), take requirements)
        }
    }
    if pending.is_empty() { return }
    for declaration in declarations.as_slice() {
        for implementation in declaration.implementations.as_slice() {
            let definition = implementation.definition
            let present(requirements) = pending.get((definition.module_index, definition.index)) else { continue }
            let table = read declarations[definition.module_index].interfaces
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
                try require_interface_proof(sources, declarations, layouts, libraries, bound, target, equalities, implementation.span)
            }
        }
    }
}

fn abstract_scalar_signature(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    definition: interfaces.InterfaceId, instance: usize, target: interfaces.Target,
    read contract: interfaces.AbstractReadMethod): (List<DataType>, DataType) throws CheckError {
    let owner = definition.module_index
    let source = source_file(sources, owner)
    let annotation = node(source.syntax, contract.shape.result)
    let subject_pointee = target.pointee()
    let subject_param = match target {
        interfaces.Target.Scalar(Scalar.Never) => DataType.Scalar(Scalar.Never),
        interfaces.Target.Scalar(scalar) => if contract.shape.receiver_mode as u32 == interfaces.Receiver.Mut as u32 {
            DataType.ScalarPlace(scalar)
        } else { DataType.ReadScalarPlace(scalar) },
        interfaces.Target.Product(product) => if contract.shape.receiver_mode as u32 == interfaces.Receiver.Mut as u32 {
            DataType.ProductPlace(product)
        } else { read_product_type(product, layouts[product.module_index][product.index]) },
        interfaces.Target.Enumeration(id) => {
            if declarations[id.module_index].enumerations[id.index].copyable { DataType.Enumeration(id) }
            else { DataType.ReadEnumPlace(id) }
        }
    }
    let arguments = declarations[owner].interfaces.instance_arguments(instance)
    let has_receiver = contract.shape.receiver_mode as u32 != interfaces.Receiver.Static as u32
    var parameters = with_capacity<DataType>(contract.parameters.len() + (has_receiver as usize))
    if has_receiver { parameters.push(subject_param) }
    for slot in contract.parameters.as_slice() {
        let argument = if slot == arguments.len() { subject_pointee } else { arguments[slot] }
        let param = match argument {
            Pointee.Scalar(Scalar.Never) => DataType.Scalar(Scalar.Never),
            Pointee.Scalar(scalar) => DataType.ReadScalarPlace(scalar),
            Pointee.Product(product) => read_product_type(product, layouts[product.module_index][product.index]),
            Pointee.Enumeration(id) if !declarations[id.module_index].enumerations[id.index].copyable => DataType.ReadEnumPlace(id),
            _ => argument.value_type()
        }
        parameters.push(param)
    }
    let result = if annotation.kind.is(NodeKind.TypeName) &&
        read source.bytes[annotation.span.begin as usize..annotation.span.end as usize] == b"Self" {
        match target {
            interfaces.Target.Scalar(scalar) => DataType.Scalar(scalar),
            interfaces.Target.Product(product) => DataType.Product(product),
            interfaces.Target.Enumeration(id) => DataType.Enumeration(id)
        }
    } else {
        try signature_type(sources, declarations, layouts, mounts[sources[owner].package_index], libraries,
            owner, annotation, true, true, false, true)
    }
    (take parameters, result)
}

internal fn implement_abstract_scalar(read sources: List<SourceModule>, read declarations: List<Declarations>,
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
        interfaces.Target.Scalar(scalar) => DataType.Scalar(scalar),
        interfaces.Target.Product(product) => DataType.Product(product),
        interfaces.Target.Enumeration(id) => DataType.Enumeration(id)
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
        let (parameters, expected) = try abstract_scalar_signature(sources, declarations, layouts, mounts, libraries,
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
                else if read bytes[ty.span.begin as usize..ty.span.end as usize] == b"Never" { DataType.Scalar(Scalar.Never) }
                else { try signature_type(sources, declarations, layouts, module_mounts, libraries, owner, ty, true, false, true, true) }
            let place = if mode == b"take" {
                match actual {
                    DataType.Scalar(scalar) => if scalar.has_scalar_storage() { DataType.ReadScalarPlace(scalar) } else { DataType.Scalar(scalar) },
                    DataType.Product(product) => read_product_type(product, layouts[product.module_index][product.index]),
                    other => other
                }
            } else {
                match actual {
                    DataType.Scalar(Scalar.Never) => DataType.Scalar(Scalar.Never),
                    DataType.Scalar(scalar) => DataType.ReadScalarPlace(scalar),
                    DataType.Product(product) => read_product_type(product, layouts[product.module_index][product.index]),
                    DataType.ReadByteProduct(product) => DataType.ReadByteProduct(product),
                    DataType.Enumeration(id) if !declarations[id.module_index].enumerations[id.index].copyable => DataType.ReadEnumPlace(id),
                    DataType.Enumeration(id) => DataType.Enumeration(id),
                    _ => { throw mismatch }
                }
            }
            if !parameters[index + param_offset].is(place) { throw mismatch }
        }
        let annotation = node(parsed, shape.result)
        let result = try signature_type(sources, declarations, layouts, module_mounts, libraries, owner, annotation, true, true, false, true)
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
        defaults.push(InterfaceDefault(implementation.definition, implementation.index, implementation.target, method.declaration))
    }
    methods
}

internal fn implement_typed_interface(read sources: List<SourceModule>, read declarations: List<Declarations>,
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
            let expected_error = try family_method_error(sources, declarations, layouts, mounts, libraries, expected_owner, expected)
            let error = try family_method_error(sources, declarations, layouts, mounts, libraries, owner, shape)
            if expected_error.is_present() != error.is_present() { throw mismatch }
            if let present(actual) = error, !actual.is(expected_error.or_panic()) { throw mismatch }
            let annotation = node(source.syntax, shape.result)
            let required = interfaces.witness_value(table.associated_type(implementation.index, slot))
            let result = if let present(actual_slot) = try table.family_projection(implementation.definition.index,
                source.bytes.as_slice(), source.syntax, annotation, shape.region_binder) {
                interfaces.witness_value(table.associated_type(implementation.index, actual_slot))
            } else { try signature_type(sources, declarations, layouts, mounts[sources[owner].package_index], libraries,
                owner, annotation, true, true, false, true) }
            if !required.is(result) || (error.is_present() && !result.is_effect_payload()) { throw mismatch }
            let parameter = match implementation.target {
                interfaces.Target.Scalar(scalar) => {
                    if !scalar.has_scalar_storage() { throw unsupported(member.span) }
                    DataType.ReadScalarPlace(scalar)
                },
                interfaces.Target.Product(product) => {
                    let state = read layouts[product.module_index][product.index]
                    if !state.value_eligible && !owned_product_value(declarations, layouts, product) { throw unsupported(member.span) }
                    DataType.ReadProductPlace(product)
                },
                interfaces.Target.Enumeration(id) => DataType.Enumeration(id)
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
            let result = try signature_type(sources, declarations, layouts, module_mounts, libraries, owner,
                annotation, true, true, false, true)
            let Pointee.Product(product) = table.associated_type(implementation.index, slot) else {
                throw unsupported(annotation.span)
            }
            if !result.is(DataType.Product(product)) { throw mismatch }
            if !owned_product_value(declarations, layouts, receiver_product) { throw unsupported(receiver_annotation.span) }
            (alloc.vec.from_array([DataType.Product(receiver_product)]), result, none, none)
        } else {
            let inst = present((implementation.definition, implementation.index))
            let (expected_args, expected_result, expected_error, expected_source) = try typed_interface_signature(
                sources, declarations, layouts, mounts, libraries, expected_owner, present(implementation.target), expected, inst)
            let (arguments, result, error, result_source) = try typed_interface_signature(
                sources, declarations, layouts, mounts, libraries, owner, present(implementation.target), shape, inst)
            let res_ok = expected_result.is(result) ||
                (if let DataType.ByteSlicePointer(_) = expected_result { true } else { false }) ||
                (if let DataType.ByteSlicePointer(_) = result { true } else { false }) ||
                (if let DataType.Optional(_) = expected_result, let DataType.Optional(_) = result { true } else { false }) ||
                (if let DataType.Scalar(Scalar.Unit) = expected_result, let DataType.Optional(_) = result { true } else { false }) ||
                (if let DataType.Enumeration(a) = expected_result, let DataType.Enumeration(b) = result {
                    declarations[b.module_index].enumerations[b.index].application.is_present() ||
                    !declarations[a.module_index].enumerations[a.index].parameters.is_empty()
                } else { false })
            if expected_source != result_source || !res_ok || expected_args.len() != arguments.len() ||
                expected_error.is_present() != error.is_present() { throw mismatch }
            if let present(actual) = error, let present(exp_err) = expected_error {
                if !actual.is(exp_err) && !(if let DataType.ByteSlicePointer(_) = exp_err { true } else { false }) { throw mismatch }
            }
            for index in 0usize..arguments.len() {
                if !expected_args[index].is(arguments[index]) &&
                    !(if let DataType.ByteSlicePointer(_) = expected_args[index] { true } else { false }) &&
                    !(if let DataType.RegionProduct(a, _) = expected_args[index], let DataType.Product(b) = arguments[index] { a.is(b) } else { false }) &&
                    !(if let DataType.RegionProduct(a, _) = expected_args[index], let DataType.ProductPlace(b) = arguments[index] { a.is(b) } else { false }) &&
                    !(if let DataType.ProductPlace(a) = expected_args[index], let DataType.RegionProduct(b, _) = arguments[index] { a.is(b) } else { false }) &&
                    !(if let DataType.ProductPlace(a) = expected_args[index], let DataType.Product(b) = arguments[index] { a.is(b) } else { false }) &&
                    !(if let DataType.Product(a) = expected_args[index], let DataType.ProductPlace(b) = arguments[index] { a.is(b) } else { false }) { throw mismatch }
            }
            (take arguments, result, error, result_source)
        }
        let present(body) = shape.body else { throw unsupported(member.span) }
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
            defaults.push(InterfaceDefault(implementation.definition, implementation.index, implementation.target, id))
        }
    }
    methods
}

internal copy type InterfaceDefault {
    definition: interfaces.InterfaceId
    instance: usize
    target: interfaces.Target
    declaration: NodeId
}

internal fn materialize_regional_witness(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut applications: ProductApplications,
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
    try materialize_implementation_types(sources, mut declarations, mut layouts, mounts, libraries, mut applications, owner, members)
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
        try implement_typed_interface(sources, declarations, layouts, mounts, libraries, owner, implementation,
            contracts, mut functions, mut scopes, mut defaults)
    }
    for index in start..functions.len() {
        declarations[owner].parameter_owners.push(first_scope + index - start)
        if let DataType.Optional(mettle_types.CopyPayload.ReadProduct(_)) = functions[index].result,
            functions[index].parameters.len() == 1usize, functions[index].parameters[0usize].is(DataType.ProductPlace(product)) {
            functions[index].result_source = present(0usize)
        }
    }
    declarations[owner].functions = take functions
    declarations[owner].parameters = take scopes
    declarations[contract.module_index].interfaces.set_typed_methods(implementation, take methods)
    for request in defaults.as_slice() {
        try materialize_interface_default(sources, mut declarations, layouts, mounts, libraries, request)
    }
    (owner, start)
}

internal fn materialize_interface_default(read sources: List<SourceModule>, mut declarations: List<Declarations>,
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
            let (parameters, result) = try abstract_scalar_signature(sources, declarations, layouts, mounts, libraries,
                request.definition, request.instance, request.target, method)
            (take parameters, result, none, none)
        } else {
            try typed_interface_signature(sources, declarations, layouts, mounts, libraries, owner,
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
    let _ = declarations[owner].interface_defaults.insert(index, take binding)
    let parameter_owner = declarations[owner].parameters.len()
    declarations[owner].parameter_owners.push(parameter_owner)
    declarations[owner].parameters.push(take shape.locals)
    declarations[owner].functions.push(Function(request.declaration, body, result, take parameters, false, 0usize,
        hint, shape.unsafe_call, tracking, none, error, none, result_source, take format_parameters))
    declarations[owner].interfaces.add_typed_default(request.instance, take shape.name, target)
}

internal fn register_generic_implementations_for(read sources: List<SourceModule>, mut declarations: List<Declarations>,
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
    for (ext_owner, extension) in work.as_slice() {
        let source = source_file(sources, ext_owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let module_mounts = read mounts[sources[ext_owner].package_index]
        let item = node(parsed, extension.id)
        let marked_unsafe = interfaces.unsafe_extension(bytes, parsed, extension)
        let offset = extension.offset + (marked_unsafe as u32) + 1u32
        let contract = node(parsed, child(parsed, item, offset + 1u32))
        let c_head = if contract.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, contract, 0u32)) } else { contract }
        if !c_head.kind.is(NodeKind.TypeName) { continue }
        let success(present(NominalType.Interface(bound))) = capture annotation_nominal(sources, declarations,
            module_mounts, libraries, ext_owner, c_head) else { continue }
        declarations[bound.module_index].interfaces.register_generic_witness(bound.index, interfaces.Target.Product(product),
            List<Pointee>(), Map<List<u8>, Pointee>(), item.span)
        var pending_defaults = List<InterfaceDefault>()
        if let success(witness) = capture declarations[bound.module_index].interfaces.read_instance(bound.index, product, item.span),
            let present(contracts) = declarations[bound.module_index].interfaces.typed_methods(bound.index) {
            let expected_source = source_file(sources, bound.module_index)
            let entries_ordered = interfaces.source_ordered(contracts)
            for entries_position in 0usize..entries_ordered.len() {
                let cid = entries_ordered[entries_position]
                let cmember = node(expected_source.syntax, cid)
                if let success(cshape) = capture interfaces.method_shape(expected_source.bytes.as_slice(), expected_source.syntax, cmember),
                    cshape.body.is_present() && cshape.type_binder.is_none() && cshape.region_binder.is_none() && cshape.constraints.is_none() {
                    pending_defaults.push(InterfaceDefault(bound, witness, interfaces.Target.Product(product), cid))
                }
            }
        }
        for req in pending_defaults.as_slice() {
            let _ = capture materialize_interface_default(sources, mut declarations, layouts, mounts, libraries, req)
        }
    }
}

internal fn register_generic_implementations(read sources: List<SourceModule>, mut declarations: List<Declarations>,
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
            let present(app) = declarations[owner].products[idx].application.as_view() else { continue }
            let key = (app.origin.module_index, app.origin.index)
            let present(exts) = by_origin.get(key) else { continue }
            for (ext_owner, ext) in exts.as_slice() {
                work.push((ProductId(owner, idx), ext_owner, ext))
            }
        }
    }
    for (product, ext_owner, extension) in work.as_slice() {
        let source = source_file(sources, ext_owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let module_mounts = read mounts[sources[ext_owner].package_index]
        let item = node(parsed, extension.id)
        let marked_unsafe = interfaces.unsafe_extension(bytes, parsed, extension)
        let gp_offset = extension.offset + (marked_unsafe as u32)
        let offset = gp_offset + 1u32
        let target_node = node(parsed, child(parsed, item, offset))
        let contract = node(parsed, child(parsed, item, offset + 1u32))
        let members = node(parsed, child(parsed, item, item.children.end - item.children.begin - 1u32))
        if !members.kind.is(NodeKind.Members) { continue }
        let c_head = if contract.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, contract, 0u32)) } else { contract }
        if !c_head.kind.is(NodeKind.TypeName) { continue }
        let success(present(NominalType.Interface(bound))) = capture annotation_nominal(sources, declarations,
            module_mounts, libraries, ext_owner, c_head) else { continue }
        var substitutions = Map<List<u8>, TypeIdentity>()
        if target_node.kind.is(NodeKind.TypeApply) {
            let present(app) = declarations[product.module_index].products[product.index].application.as_view() else { continue }
            let t_args = node(parsed, child(parsed, target_node, 1u32))
            var arg_i = 0usize
            var matches = true
            for pos in t_args.children.begin..t_args.children.end {
                let raw = node(parsed, parsed.children[pos as usize])
                if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                let success(actual) = capture generic_type_argument(parsed, parsed.children[pos as usize]) else { matches = false; break }
                if arg_i >= app.arguments.len() { matches = false; break }
                if actual.kind.is(NodeKind.TypeName) && actual.children.end - actual.children.begin == 1u32 {
                    let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, actual, 0u32))) else { matches = false; break }
                    let arg_val = app.arguments[arg_i]
                    let _ = substitutions.insert(take sp, arg_val)
                } else {
                    matches = false
                    break
                }
                arg_i += 1usize
            }
            if !matches { continue }
        }
        var supplied = List<Pointee>()
        var assoc_values = Map<List<u8>, Pointee>()
        if contract.kind.is(NodeKind.TypeApply) {
            let c_args = node(parsed, child(parsed, contract, 1u32))
            var ok = true
            for pos in c_args.children.begin..c_args.children.end {
                let raw = node(parsed, parsed.children[pos as usize])
                if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                if raw.kind.is(NodeKind.TypeArgument) && raw.children.end - raw.children.begin == 2u32 {
                    let success(aname) = take capture name(bytes, parsed, node(parsed, child(parsed, raw, 0u32))) else { ok = false; break }
                    let rhs = node(parsed, child(parsed, raw, 1u32))
                    if rhs.kind.is(NodeKind.TypeName) && rhs.children.end - rhs.children.begin == 1u32,
                        let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, rhs, 0u32))),
                        let present(found) = substitutions.get(sp),
                        let TypeIdentity.Named(p) = *found {
                        let _ = assoc_values.insert(take aname, p)
                    } else if let success(p) = capture product_pointee(sources, declarations, module_mounts, libraries, ext_owner, none, rhs) {
                        let _ = assoc_values.insert(take aname, p)
                    } else { ok = false; break }
                    continue
                }
                let success(actual) = capture generic_type_argument(parsed, parsed.children[pos as usize]) else { ok = false; break }
                if actual.kind.is(NodeKind.TypeName) && actual.children.end - actual.children.begin == 1u32,
                    let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, actual, 0u32))),
                    let present(found) = substitutions.get(sp),
                    let TypeIdentity.Named(p) = *found {
                    supplied.push(p)
                } else if let success(p) = capture product_pointee(sources, declarations, module_mounts, libraries, ext_owner, none, actual) {
                    supplied.push(p)
                } else { ok = false; break }
            }
            if !ok { continue }
        }
        var bounds_satisfied = true
        let gp_node = node(parsed, child(parsed, item, gp_offset))
        if gp_node.kind.is(NodeKind.GenericParameters) {
            for pos in gp_node.children.begin..gp_node.children.end {
                let param = node(parsed, parsed.children[pos as usize])
                if param.operation.is_present() || param.children.end - param.children.begin < 2u32 { continue }
                let success(pname) = take capture name(bytes, parsed, node(parsed, child(parsed, param, 0u32))) else { continue }
                let present(found_sub) = substitutions.get(pname) else { continue }
                let TypeIdentity.Named(pt) = *found_sub else { continue }
                let sub_target = match pt {
                    Pointee.Product(p) => interfaces.Target.Product(p),
                    Pointee.Scalar(s) => interfaces.Target.Scalar(s),
                    Pointee.Enumeration(e) => interfaces.Target.Enumeration(e),
                    _ => { continue }
                }
                let blist = node(parsed, child(parsed, param, 1u32))
                if blist.kind.is(NodeKind.Bounds) {
                    for bi in blist.children.begin..blist.children.end {
                        let bnode = node(parsed, parsed.children[bi as usize])
                        let bhead = if bnode.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, bnode, 0u32)) } else { bnode }
                        if bhead.kind.is(NodeKind.TypeName) && bhead.children.end - bhead.children.begin == 1u32 {
                            let bword = read bytes[bhead.span.begin as usize..bhead.span.end as usize]
                            if bword == b"unsized" || bword == b"Sized" || bword == b"Static" ||
                                bword == b"Copy" || bword == b"Transferable" || bword == b"Shareable" { continue }
                        }
                        if let success(req_iface) = capture nominal_bound(sources, declarations, module_mounts, libraries, ext_owner, bhead) {
                            if let failure(_) = capture declarations[req_iface.module_index].interfaces.require_instance(
                                req_iface.index, sub_target, Map<usize, Pointee>(), bnode.span) {
                                bounds_satisfied = false
                                break
                            }
                        }
                    }
                }
                if !bounds_satisfied { break }
            }
        }
        if !bounds_satisfied { continue }
        for pos in members.children.begin..members.children.end {
            let member = node(parsed, parsed.children[pos as usize])
            if !member.kind.is(NodeKind.AssociatedType) { continue }
            let mcount = member.children.end - member.children.begin
            if mcount < 2u32 { continue }
            let success(aname) = take capture name(bytes, parsed, node(parsed, child(parsed, member, 0u32))) else { continue }
            let val_node = node(parsed, child(parsed, member, mcount - 1u32))
            if !val_node.kind.is(NodeKind.DefaultType) { continue }
            let rhs = node(parsed, child(parsed, val_node, 0u32))
            if rhs.kind.is(NodeKind.TypeName) && rhs.children.end - rhs.children.begin == 1u32,
                let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, rhs, 0u32))),
                let present(found) = substitutions.get(sp),
                let TypeIdentity.Named(p) = *found {
                let _ = assoc_values.insert(take aname, p)
            } else if let success(p) = capture product_pointee(sources, declarations, module_mounts, libraries, ext_owner, none, rhs) {
                let _ = assoc_values.insert(take aname, p)
            }
        }
        declarations[bound.module_index].interfaces.register_generic_witness(bound.index,
            interfaces.Target.Product(product), take supplied, assoc_values, item.span)
        if let success(witness) = capture declarations[bound.module_index].interfaces.read_instance(bound.index, product, item.span),
            let present(contracts) = declarations[bound.module_index].interfaces.typed_methods(bound.index) {
            let expected_source = source_file(sources, bound.module_index)
            let entries_ordered = interfaces.source_ordered(contracts)
            for entries_position in 0usize..entries_ordered.len() {
                let cid = entries_ordered[entries_position]
                let cmember = node(expected_source.syntax, cid)
                if let success(cshape) = capture interfaces.method_shape(expected_source.bytes.as_slice(), expected_source.syntax, cmember),
                    cshape.body.is_present() && cshape.type_binder.is_none() && cshape.region_binder.is_none() && cshape.constraints.is_none() {
                    defaults.push(InterfaceDefault(bound, witness, interfaces.Target.Product(product), cid))
                }
            }
        }
    }
}
