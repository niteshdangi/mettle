import alloc.hash_map.{ Map, Set }
import alloc.vec.{ List }
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind }
import nylon_types.{ Pointee, PointerAccess, ProductId, Scalar, TypeIdentity }
import nylon_types.TypeStore
import super.super.super.types.type_registry.TypeRegistry
import super.super.super.types.nominal_types.ensure_field_type
import super.super.super.{ ActiveItem, CheckError, CheckPhase, CheckReason, Declarations, Enumeration, Function, FunctionId, NominalType, ProductState, SourceModule, annotation_nominal, child, function_attributes, name, node, owned_product_value, parameter_annotation, product_pointee, signature_type, source_file }
import super.super.super.syntax_access.{ unsupported_reason }
import super.super.interfaces
import super.super.super.{ ProductApplications, sourced_borrow }
import super.super.super.generics.materialization.application_flush.{ materialize_implementation_types }
import super.super.interface_signatures.{ consuming_associated_slot, family_method_error, typed_interface_signature }
import super.{ InterfaceDefault }
import super.markers_bounds.{ abstract_scalar_signature }
import super.registration.{ require_implementation_owner }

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
                    if !scalar.has_scalar_storage() { throw unsupported_reason(member.span, CheckReason.UnsupportedWitnessScalarStorage) }
                    store.place(Pointee.Scalar(scalar), PointerAccess.Read)
                },
                interfaces.Target.Product(product) => {
                    let state = read layouts[product.module_index][product.index]
                    if !state.value_eligible && !state.read_eligible && !owned_product_value(store, declarations, layouts, product) { throw unsupported_reason(member.span, CheckReason.UnsupportedWitnessProductStorage) }
                    store.place(Pointee.Product(product), PointerAccess.Read)
                },
                interfaces.Target.Enumeration(id) => store.enumeration_data(id)
            }
            (alloc.vec.from_array([parameter]), result, error, none)
        } else if let interfaces.Receiver.Take = expected.receiver_mode,
            let present(slot) = try consuming_associated_slot(expected_source, table, implementation.definition.index, expected) {
            let interfaces.Target.Product(receiver_product) = implementation.target else { throw unsupported_reason(member.span, CheckReason.UnsupportedWitnessAssociatedReceiver) }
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
                throw unsupported_reason(annotation.span, CheckReason.UnsupportedWitnessAssociatedResult)
            }
            if !result.is(store.product_data(product)) { throw mismatch }
            if !owned_product_value(store, declarations, layouts, receiver_product) { throw unsupported_reason(receiver_annotation.span, CheckReason.UnsupportedWitnessReceiverStorage) }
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
        let present(body) = shape.body else { throw unsupported_reason(member.span, CheckReason.UnsupportedWitnessMethodBody) }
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
        let present(contracts) = declarations[contract.module_index].interfaces.typed_methods(contract.index) else { throw unsupported_reason(span, CheckReason.UnsupportedRegionalWitnessMethods) }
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

fn ancestor_instances(read declarations: List<Declarations>, definition: interfaces.InterfaceId, target: interfaces.Target,
    read arguments: [Pointee]): List<(interfaces.InterfaceId, List<Pointee>)> {
    var ancestors = List<(interfaces.InterfaceId, List<Pointee>)>()
    var queue = List<(interfaces.InterfaceId, List<Pointee>)>()
    var seen = Set<(usize, usize, List<(usize, usize, usize)>)>()
    for edge in declarations[definition.module_index].interfaces.parents(definition.index) {
        if let present(resolved) = interfaces.parent_instance_arguments(edge, target, arguments,
            declarations[definition.module_index].interfaces.self_slot(definition.index)) {
            let owned = interfaces.copy_interface_arguments(resolved.as_slice())
            queue.push((edge.contract, take owned))
        }
    }
    var cursor = 0usize
    while cursor < queue.len() {
        let current = queue[cursor].0
        let supplied = interfaces.copy_interface_arguments(queue[cursor].1.as_slice())
        cursor += 1usize
        if !seen.insert((current.module_index, current.index, interfaces.interface_argument_key(supplied))) { continue }
        ancestors.push((current, interfaces.copy_interface_arguments(supplied.as_slice())))
        for edge in declarations[current.module_index].interfaces.parents(current.index) {
            if let present(resolved) = interfaces.parent_instance_arguments(edge, target, supplied,
                declarations[current.module_index].interfaces.self_slot(current.index)) {
                let owned = interfaces.copy_interface_arguments(resolved.as_slice())
                queue.push((edge.contract, take owned))
            }
        }
    }
    ancestors
}

fn pull_inherited_methods(mut declarations: List<Declarations>, definition: interfaces.InterfaceId,
    instance: usize, target: interfaces.Target): Unit {
    var inherited = List<(List<u8>, FunctionId)>()
    let ancestors = ancestor_instances(declarations, definition, target,
        declarations[definition.module_index].interfaces.instance_arguments(instance))
    for (parent, arguments) in ancestors.as_slice() {
        if let present(p_inst) = declarations[parent.module_index].interfaces.find_instance(parent.index, target,
            interfaces.copy_interface_arguments(arguments.as_slice())) {
            let p_methods = read declarations[parent.module_index].interfaces.instance_methods(p_inst)
            for entry in p_methods {
                inherited.push((entry.key.as_slice().to_vec(), entry.value))
            }
            let p_inherited = read declarations[parent.module_index].interfaces.instance_inherited_methods(p_inst)
            for entry in p_inherited {
                inherited.push((entry.key.as_slice().to_vec(), entry.value))
            }
        }
    }
    for i in 0usize..inherited.len() {
        declarations[definition.module_index].interfaces.add_inherited_method(instance, inherited[i].0.as_slice().to_vec(), inherited[i].1)
    }
}

fn propagate_inherited_methods(mut declarations: List<Declarations>, definition: interfaces.InterfaceId,
    instance: usize, target: interfaces.Target, read method_name: [u8], fn_id: FunctionId): Unit {
    pull_inherited_methods(mut declarations, definition, instance, target)
    var sub_targets = List<(usize, usize)>()
    let expected = interfaces.interface_argument_key(declarations[definition.module_index].interfaces.instance_arguments(instance))
    for mod_idx in 0usize..declarations.len() {
        let count = declarations[mod_idx].interfaces.declaration_count()
        for sub_idx in 0usize..count {
            if mod_idx == definition.module_index && sub_idx == definition.index { continue }
            for (sub_target, sub_inst) in declarations[mod_idx].interfaces.registered_instances(sub_idx).as_slice() {
                if !interfaces.same_associated_type(target.pointee(), sub_target.pointee()) { continue }
                let sub_definition = interfaces.InterfaceId(mod_idx, sub_idx)
                let ancestors = ancestor_instances(declarations, sub_definition, target,
                    declarations[mod_idx].interfaces.instance_arguments(sub_inst))
                for (ancestor, arguments) in ancestors.as_slice() {
                    if ancestor.module_index == definition.module_index && ancestor.index == definition.index &&
                        interfaces.interface_argument_key(arguments) == expected {
                        sub_targets.push((mod_idx, sub_inst))
                        break
                    }
                }
            }
        }
    }
    for (sub_mod, sub_inst) in sub_targets.as_slice() {
        declarations[sub_mod].interfaces.add_inherited_method(sub_inst, method_name.to_vec(), fn_id)
    }
}

internal fn propagate_registered_methods(mut declarations: List<Declarations>): Unit {
    for owner in 0usize..declarations.len() {
        for index in 0usize..declarations[owner].interfaces.declaration_count() {
            for (target, instance) in declarations[owner].interfaces.registered_instances(index).as_slice() {
                let current = interfaces.InterfaceId(owner, index)
                pull_inherited_methods(mut declarations, current, instance, target)
                var methods = List<(List<u8>, FunctionId)>()
                let registered = read declarations[owner].interfaces.instance_methods(instance)
                for method in registered { methods.push((method.key.as_slice().to_vec(), method.value)) }
                for (name, function) in methods.as_slice() {
                    propagate_inherited_methods(mut declarations, current, instance, target, name, function)
                }
            }
        }
    }
}

pub parent fn find_instantiated_product(read declarations: List<Declarations>, origin: ProductId,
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
