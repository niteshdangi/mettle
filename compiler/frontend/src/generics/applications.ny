import alloc.hash_map.Map;
import alloc.vec.{ List, with_capacity };
import core.iter.Iterator;
import nylon_foundation.Span;
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode };
import nylon_types.{ CopyPayload, DataType, EnumId, FieldType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, TypeStore };
import nylon_types.TypeIdentity;
import super.super.types.type_registry.{ TypeRegistry, pointer_identity, register_application_enum, register_application_product, register_tuple_product };
import super.super.interface_solving.interface_signatures.consuming_result_origin;
import super.super.types.type_resolution.{ TypeBindings, TypeWork, copy_payload_from_pointee, resolve_concrete_type, store_type_copyable };
import super.super.declaration.constants;
import super.super.interface_solving.interfaces;
import super.super.interface_solving.interface_conformance.registration.interface_application;
import super.super.{ AliasId, AliasState, CheckError, CheckReason, Constant, ConstantType, Declarations, EnumApplication, EnumVariant, Enumeration,
    GenericType, ModuleVisibility, NominalType, ProductApplication, ProductApplications, ProductField, ProductHeader, ProductParameter,
    SourceModule, child, name, node, primitive_scalar, source_file, unsupported_reason };
import super.super.types.nominal_types.{ annotation_nominal, atomic_name, atomic_scalar_field, generic_alias_parameters, optional_cell_annotation,
    product_member, product_pointee, ref_cell_application, sourced_borrow };
import super.super.declaration.declaration_syntax.{ contains_generic_parameter, enumeration, parameter_annotation, scalar_array_annotation, thin_pointer_access };
import super.generic_bodies.body_helpers.{ generic_type_argument }
import super.super.resolution.name_lookup.{ declared_module, imported_module };
import super.super.resolution.intrinsics.operator_span;
import super.super.BinaryProductKey;

fn is_application_projection(read bytes: [u8], read parsed: Parsed, read substitutions: Map<List<u8>, TypeIdentity>,
    ann: SyntaxNode): bool {
    if ann.kind.is(NodeKind.TypeProjection) { return true }
    if ann.kind.is(NodeKind.TypeName) && ann.children.end - ann.children.begin == 2u32 {
        if let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, ann, 0u32))) {
            return substitutions.get(sp).is_present()
        }
    }
    false
}

fn pointee_to_projection_data(mut store: TypeStore, pt: Pointee): DataType? {
    match pt {
        Pointee.Scalar(Scalar.Never) => none,
        Pointee.Scalar(sc) => present(DataType.from_scalar(sc)),
        Pointee.Product(p) => present(store.product_data(p)),
        Pointee.Enumeration(e) => present(store.enumeration_data(e)),
        Pointee.Array(a) => present(store.array_data(a)),
        Pointee.Optional(cp) => present(store.optional_data(cp)),
        Pointee.Store(tid) => present(DataType.Store(tid))
    }
}

// `extend<I: Iterator> I implements OwnedIterable { type IntoIter = I }` is registered only after
// applications are collected, so a field written `U.IntoIter` for an iterator `U` resolves to `U` here.
fn blanket_owned_iterable(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, read applications: ProductApplications,
    contract: interfaces.InterfaceId?, product: ProductId): bool {
    let present(core_root) = libraries.get(b"core".to_vec()) else { return false }
    let present(iter_mod) = declared_module(sources, *core_root, b"iter".to_vec()) else { return false }
    let present(iter_nom) = declarations[iter_mod.index].type_names.get(b"Iterator".to_vec()) else { return false }
    let NominalType.Interface(iterator) = *iter_nom else { return false }
    if let present(requested) = contract {
        let present(owned_nom) = declarations[iter_mod.index].type_names.get(b"OwnedIterable".to_vec()) else { return false }
        let NominalType.Interface(owned) = *owned_nom else { return false }
        if requested.module_index != owned.module_index || requested.index != owned.index { return false }
    }
    let base = declarations[product.module_index].products.len()
    var origin = product
    if product.index < base {
        if let present(app) = declarations[product.module_index].products[product.index].application.as_view() { origin = app.origin }
    } else {
        let present(app) = applications.pending[product.module_index][product.index - base].application.as_view() else { return false }
        origin = app.origin
    }
    for mod_idx in 0usize..sources.len() {
        let ext_src = source_file(sources, mod_idx)
        let ext_parsed = read ext_src.syntax
        let ext_bytes = ext_src.bytes.as_slice()
        let ext_mounts = read mounts[sources[mod_idx].package_index]
        let scope = read declarations[mod_idx]
        for pass in 0u8..2u8 {
            let extensions = if pass == 0u8 { scope.generic_extensions.as_slice() } else { scope.nominal_implementations.as_slice() }
            for ext in extensions {
                let item = node(ext_parsed, ext.id)
                if item.kind.is(NodeKind.NegativeExtension) { continue }
                let binder_index = ext.offset + (interfaces.unsafe_extension(ext_bytes, ext_parsed, ext) as u32)
                let has_binder = item.children.end - item.children.begin > binder_index &&
                    node(ext_parsed, child(ext_parsed, item, binder_index)).kind.is(NodeKind.GenericParameters)
                let offset = binder_index + (has_binder as u32)
                if item.children.end - item.children.begin < offset + 3u32 { continue }
                let target_node = node(ext_parsed, child(ext_parsed, item, offset))
                let head = if target_node.kind.is(NodeKind.TypeApply) { node(ext_parsed, child(ext_parsed, target_node, 0u32)) } else { target_node }
                if !head.kind.is(NodeKind.TypeName) { continue }
                let contract_node = node(ext_parsed, child(ext_parsed, item, offset + 1u32))
                let contract_head = if contract_node.kind.is(NodeKind.TypeApply) {
                    node(ext_parsed, child(ext_parsed, contract_node, 0u32))
                } else { contract_node }
                if !contract_head.kind.is(NodeKind.TypeName) { continue }
                let success(present(NominalType.Interface(ic))) = capture annotation_nominal(sources, declarations,
                    ext_mounts, libraries, mod_idx, contract_head) else { continue }
                if ic.module_index != iterator.module_index || ic.index != iterator.index { continue }
                if let success(present(NominalType.Product(tp))) = capture annotation_nominal(sources, declarations,
                    ext_mounts, libraries, mod_idx, head), tp.is(origin) {
                    return true
                }
            }
        }
    }
    false
}

internal fn resolve_application_projection(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry,
    mut applications: ProductApplications, owner: usize, read substitutions: Map<List<u8>, TypeIdentity>,
    proj: SyntaxNode, depth: usize): DataType? {
    let definition = source_file(sources, owner)
    let parsed = read definition.syntax
    let bytes = definition.bytes.as_slice()
    var arg_opt: TypeIdentity? = none
    var assoc_name = List<u8>()
    var contract_opt: interfaces.InterfaceId? = none
    var supplied = List<Pointee>()
    if proj.kind.is(NodeKind.TypeProjection) && proj.children.end - proj.children.begin == 3u32 {
        let base = node(parsed, child(parsed, proj, 0u32))
        let iface_node = node(parsed, child(parsed, proj, 1u32))
        let assoc_node = node(parsed, child(parsed, proj, 2u32))
        let success(parsed_assoc) = take capture name(bytes, parsed, assoc_node) else { return none }
        assoc_name = parsed_assoc.as_slice().to_vec()
        let module_mounts = read mounts[sources[owner].package_index]
        let iface_head = if iface_node.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, iface_node, 0u32)) } else { iface_node }
        let success(present(NominalType.Interface(contract))) = capture annotation_nominal(sources, declarations,
            module_mounts, libraries, owner, iface_head) else { return none }
        contract_opt = present(contract)
        if iface_node.kind.is(NodeKind.TypeApply) {
            let arguments = node(parsed, child(parsed, iface_node, 1u32))
            for position in arguments.children.begin..arguments.children.end {
                let raw = node(parsed, parsed.children[position as usize])
                if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                let success(argument) = capture generic_type_argument(parsed, parsed.children[position as usize]) else { return none }
                let success(pointee) = capture resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                    mut applications, substitutions, TypeWork.Target(owner, argument, TypeBindings.Empty, depth + 1usize, false)) else { return none }
                supplied.push(pointee)
            }
        }
        if base.kind.is(NodeKind.TypeName) && base.children.end - base.children.begin == 1u32 {
            if let success(sp) = take capture name(bytes, parsed, node(parsed, child(parsed, base, 0u32))) {
                if let present(found) = substitutions.get(sp) {
                    arg_opt = present(*found)
                }
            }
            if arg_opt.is_none(),
                let success(pointee) = capture resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                    mut applications, substitutions, TypeWork.Target(owner, base, TypeBindings.Empty, depth + 1usize, false)) {
                arg_opt = present(registry.store.identity_named(pointee))
            }
        } else if base.kind.is(NodeKind.TypeProjection) || base.kind.is(NodeKind.TypeName) && base.children.end - base.children.begin == 2u32 {
            if depth >= 32usize { return none }
            if let present(dt) = resolve_application_projection(sources, mut declarations, mounts, libraries, mut registry,
                mut applications, owner, substitutions, base, depth + 1usize) {
                arg_opt = present(TypeIdentity.Store(dt.id()))
            }
        } else if base.kind.is(NodeKind.TypeApply) {
            if depth >= 32usize { return none }
            if let success(pointee) = capture resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                mut applications, substitutions, TypeWork.Target(owner, base, TypeBindings.Empty, depth + 1usize, false)) {
                arg_opt = present(registry.store.identity_named(pointee))
            }
        }
    } else if proj.kind.is(NodeKind.TypeName) && proj.children.end - proj.children.begin == 2u32 {
        let base_ident = node(parsed, child(parsed, proj, 0u32))
        let assoc_node = node(parsed, child(parsed, proj, 1u32))
        let success(parsed_assoc) = take capture name(bytes, parsed, assoc_node) else { return none }
        assoc_name = parsed_assoc.as_slice().to_vec()
        if let success(sp) = take capture name(bytes, parsed, base_ident) {
            if let present(found) = substitutions.get(sp) {
                arg_opt = present(*found)
            }
        }
    } else {
        return none
    }
    let present(arg) = arg_opt else { return none }
    if registry.store.identity_is_text(arg) && assoc_name.as_slice() == b"Owned" {
        if let present(alloc_root) = libraries.get(b"alloc".to_vec()) {
            if let present(str_mod) = declared_module(sources, *alloc_root, b"string".to_vec()) {
                if let present(str_nom) = declarations[str_mod.index].type_names.get(b"String".to_vec()) {
                    if let NominalType.Product(str_prod) = *str_nom {
                        return present(registry.store.product_data(str_prod))
                    }
                }
            }
        }
        return none
    }
    if let present(elem_id) = registry.store.identity_slice_element(arg) {
        if assoc_name.as_slice() == b"Owned" {
            if let present(alloc_root) = libraries.get(b"alloc".to_vec()) {
                if let present(vec_mod) = declared_module(sources, *alloc_root, b"vec".to_vec()) {
                    if let present(list_nom) = declarations[vec_mod.index].type_names.get(b"List".to_vec()) {
                        if let NominalType.Product(list_origin) = *list_nom {
                            var list_args = List<TypeIdentity>()
                            list_args.push(registry.store.identity_named(elem_id))
                            if declarations[list_origin.module_index].products[list_origin.index].parameters.len() > 1usize {
                                if let present(alloc_mod) = declared_module(sources, *alloc_root, b"alloc".to_vec()) {
                                    if let present(glob_nom) = declarations[alloc_mod.index].type_names.get(b"Global".to_vec()) {
                                        if let NominalType.Product(glob_prod) = *glob_nom {
                                            list_args.push(registry.store.identity_named(Pointee.Product(glob_prod)))
                                        }
                                    }
                                }
                            }
                            if list_args.len() == declarations[list_origin.module_index].products[list_origin.index].parameters.len() {
                                let app_id = intern_product_application(sources, declarations, libraries, mut registry,
                                    mut applications, list_origin, take list_args, proj.span, depth + 1usize)
                                return present(registry.store.product_data(app_id))
                            }
                        }
                    }
                }
            }
            return none
        }
    }
    let target_opt: interfaces.Target? = if let present(pt) = registry.store.identity_pointee(arg) {
        match pt {
            Pointee.Product(p) => present(interfaces.Target.Product(p)),
            Pointee.Enumeration(e) => present(interfaces.Target.Enumeration(e)),
            Pointee.Scalar(s) => present(interfaces.Target.Scalar(s)),
            _ => none
        }
    } else { none }
    if let present(target) = target_opt {
        if let present(contract) = contract_opt {
            let table = read declarations[contract.module_index].interfaces
            if let success(assoc_slot) = capture table.associated_index(contract.index, assoc_name, proj.span),
                let present(instance) = table.find_instance(contract.index, target, interfaces.copy_interface_arguments(supplied.as_slice())) {
                if !table.deferred_associated_type(instance, assoc_slot).is_present() &&
                    !table.deferred_associated_default(instance, assoc_slot).is_present() {
                    let pt = table.associated_type(instance, assoc_slot)
                    if let present(dt) = pointee_to_projection_data(mut registry.store, pt) {
                        return present(dt)
                    }
                }
            }
        } else {
            for module_index in 0usize..declarations.len() {
                let table = read declarations[module_index].interfaces
                for contract_index in 0usize..table.declaration_count() {
                    if let success(assoc_slot) = capture table.associated_index(contract_index, assoc_name, proj.span),
                        let success(instance) = capture table.erasure_instance(contract_index, target, proj.span) {
                        if !table.deferred_associated_type(instance, assoc_slot).is_present() &&
                            !table.deferred_associated_default(instance, assoc_slot).is_present() {
                            let pt = table.associated_type(instance, assoc_slot)
                            if let present(dt) = pointee_to_projection_data(mut registry.store, pt) {
                                return present(dt)
                            }
                        }
                    }
                }
            }
        }
        // Fallback AST lookup for nominal_implementations (needed before register_nominal_implementations runs).
        for mod_idx in 0usize..sources.len() {
            let ext_count = declarations[mod_idx].nominal_implementations.len()
            if ext_count == 0usize { continue }
            let ext_src = source_file(sources, mod_idx)
            let ext_parsed = read ext_src.syntax
            let ext_bytes = ext_src.bytes.as_slice()
            let ext_mounts = read mounts[sources[mod_idx].package_index]
            for ext_idx in 0usize..ext_count {
                let extension = declarations[mod_idx].nominal_implementations[ext_idx]
                let item = node(ext_parsed, extension.id)
                if item.kind.is(NodeKind.NegativeExtension) { continue }
                let offset = extension.offset + (interfaces.unsafe_extension(ext_bytes, ext_parsed, extension) as u32)
                if item.children.end - item.children.begin < offset + 3u32 { continue }
                let target_node_raw = node(ext_parsed, child(ext_parsed, item, offset))
                let target_node = if target_node_raw.kind.is(NodeKind.TypeApply) {
                    node(ext_parsed, child(ext_parsed, target_node_raw, 0u32))
                } else { target_node_raw }
                let matched_target = match target {
                    interfaces.Target.Product(p) => {
                        if let success(present(NominalType.Product(tp))) = capture annotation_nominal(sources, declarations,
                            ext_mounts, libraries, mod_idx, target_node) {
                            tp.module_index == p.module_index && tp.index == p.index
                        } else { false }
                    },
                    interfaces.Target.Enumeration(e) => {
                        if let success(present(NominalType.Enumeration(te))) = capture annotation_nominal(sources, declarations,
                            ext_mounts, libraries, mod_idx, target_node) {
                            te.module_index == e.module_index && te.index == e.index
                        } else { false }
                    },
                    interfaces.Target.Scalar(s) => {
                        if target_node.kind.is(NodeKind.TypeName) && target_node.children.end - target_node.children.begin == 1u32 {
                            if let present(sc) = primitive_scalar(read ext_bytes[target_node.span.begin as usize..target_node.span.end as usize]) {
                                sc.is(s)
                            } else { false }
                        } else { false }
                    }
                }
                if !matched_target { continue }
                if let present(contract) = contract_opt {
                    let iface_ann = node(ext_parsed, child(ext_parsed, item, offset + 1u32))
                    let iface_head = if iface_ann.kind.is(NodeKind.TypeApply) { node(ext_parsed, child(ext_parsed, iface_ann, 0u32)) } else { iface_ann }
                    let matched_iface = if let success(present(NominalType.Interface(ic))) = capture annotation_nominal(sources, declarations,
                        ext_mounts, libraries, mod_idx, iface_head) {
                        ic.module_index == contract.module_index && ic.index == contract.index
                    } else { false }
                    if !matched_iface { continue }
                    let success((_, implementation_arguments)) = capture interface_application(sources, declarations,
                        ext_mounts, libraries, mod_idx, iface_ann) else { continue }
                    let table = read declarations[contract.module_index].interfaces
                    let present(requested) = table.complete_instance_arguments(contract.index, target, interfaces.copy_interface_arguments(supplied.as_slice())) else { continue }
                    let present(implemented) = table.complete_instance_arguments(contract.index, target, take implementation_arguments) else { continue }
                    if interfaces.interface_argument_key(requested) != interfaces.interface_argument_key(implemented) { continue }
                }
                let members = node(ext_parsed, child(ext_parsed, item, offset + 2u32))
                if !members.kind.is(NodeKind.Members) { continue }
                for mpos in members.children.begin..members.children.end {
                    let member = node(ext_parsed, ext_parsed.children[mpos as usize])
                    if !member.kind.is(NodeKind.AssociatedType) { continue }
                    let mcount = member.children.end - member.children.begin
                    if mcount < 2u32 { continue }
                    if let success(aname) = take capture name(ext_bytes, ext_parsed, node(ext_parsed, child(ext_parsed, member, 0u32))),
                        aname.as_slice() == assoc_name.as_slice() {
                        let written = node(ext_parsed, child(ext_parsed, member, mcount - 1u32))
                        let rhs = if written.kind.is(NodeKind.DefaultType) {
                            node(ext_parsed, child(ext_parsed, written, 0u32))
                        } else { written }
                        let empty = Map<List<u8>, TypeIdentity>()
                        if let success(rhs_pt) = capture resolve_concrete_type(sources, mut declarations, mounts, libraries,
                            mut registry, mut applications, empty, TypeWork.Target(mod_idx, rhs, TypeBindings.Empty, depth + 1usize, false)) {
                            if let present(dt) = pointee_to_projection_data(mut registry.store, rhs_pt) {
                                return present(dt)
                            }
                        }
                    }
                }
            }
        }
        if assoc_name.as_slice() == b"IntoIter", let interfaces.Target.Product(product) = target,
            blanket_owned_iterable(sources, declarations, mounts, libraries, applications, contract_opt, product) {
            return present(registry.store.product_data(product))
        }
    }
    if assoc_name.as_slice() == b"Owned" {
        if let present(pt) = registry.store.identity_pointee(arg) {
            return pointee_to_projection_data(mut registry.store, pt)
        }
        if !arg.is_unknown() && !registry.store.identity_is_text(arg) &&
            registry.store.identity_slice_element(arg).is_none() && !registry.store.identity_is_erased(arg) {
            return present(DataType.Store(arg.id()))
        }
    }
    none
}

fn data_type_to_copy_payload(read store: TypeStore, dt: DataType): CopyPayload {
    if let present(sc) = dt.scalar() { return CopyPayload.Scalar(sc) }
    if let present(p) = store.product_of(dt) { return CopyPayload.Product(p) }
    if let present(e) = store.enumeration_of(dt) { return CopyPayload.Enumeration(e) }
    CopyPayload.Store(dt.id())
}

internal fn intern_enum_application(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, mut applications: ProductApplications,
    origin: EnumId, take arguments: List<TypeIdentity>, span: Span, depth: usize): EnumId {
    var keys = with_capacity<(usize, usize, usize)>(arguments.len())
    for argument in arguments.as_slice() { keys.push(argument.key()) }
    let key = (origin.module_index, origin.index, take keys)
    if let present(existing) = applications.enum_indices.get(key) { return *existing }
    let owner = origin.module_index
    let slot = applications.enum_pending[owner].len()
    let id = EnumId(owner, declarations[owner].enumerations.len() + slot)
    let stored = id
    let _ = applications.enum_indices.insert(take key, take stored)
    let template = read declarations[owner].enumerations[origin.index]
    var variants = with_capacity<EnumVariant>(template.variants.len())
    for variant in template.variants.as_slice() {
        variants.push(EnumVariant(variant.name.as_slice().to_vec(), variant.discriminant_bits, variant.fields, List<DataType>(), variant.field_names.as_slice().to_vec()))
    }
    var variant_indices = Map<List<u8>, usize>()
    for ordinal in 0usize..variants.len() {
        let _ = variant_indices.insert(variants[ordinal].name.as_slice().to_vec(), ordinal)
    }
    register_application_enum(sources, declarations, libraries, mut registry, id, origin, arguments.as_slice())
    applications.enum_pending[owner].push(Enumeration(template.declaration, template.name.as_slice().to_vec(),
        take variants, template.representation, template.copyable, template.visibility, take variant_indices,
        template.has_payloads, none, !template.has_payloads && template.copyable && !template.variants.is_empty(),
        Map<List<u8>, usize>(), none, List<ProductParameter>(),
        present(EnumApplication(origin, take arguments, span))))
    let queued = id
    applications.enum_variants.push((queued, depth))
    id
}

internal fn resolve_enum_application_variants(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry,
    mut applications: ProductApplications, id: EnumId, depth: usize): Unit throws CheckError {
    let owner = id.module_index
    let slot = id.index - declarations[owner].enumerations.len()
    var substitutions = Map<List<u8>, TypeIdentity>()
    let definition = source_file(sources, owner)
    let parsed = read definition.syntax
    let origin = {
        let application = applications.enum_pending[owner][slot].application.as_view().or_panic()
        let template = read declarations[owner].enumerations[application.origin.index]
        for index in 0usize..template.parameters.len() {
            let argument = application.arguments[index]
            let _ = substitutions.insert(template.parameters[index].name.as_slice().to_vec(), take argument)
        }
        application.origin
    }
    let variant_count = declarations[owner].enumerations[origin.index].variants.len()
    var copyable = declarations[owner].enumerations[origin.index].copyable
    for ordinal in 0usize..variant_count {
        let range = declarations[owner].enumerations[origin.index].variants[ordinal].fields
        var types = with_capacity<DataType>((range.end - range.begin) as usize)
        for field_pos in range.begin..range.end {
            let annotation = node(parsed, parsed.children[field_pos as usize])
            let ty = if annotation.kind.is(NodeKind.TypePointer) {
                let operator = try operator_span(parsed, annotation)
                let access = if read definition.bytes[operator.begin as usize..operator.end as usize] == b"mut" {
                    PointerAccess.Mut
                } else { PointerAccess.Read }
                let target = node(parsed, child(parsed, annotation, 0u32))
                if target.kind.is(NodeKind.TypeSlice) {
                    registry.store.byte_slice_pointer(access)
                } else {
                    let pointee = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                        mut applications, substitutions, TypeWork.Target(owner, target, TypeBindings.Outer, depth + 1usize, false))
                    DataType.Store(pointer_identity(sources, declarations, libraries, mut registry, access, pointee))
                }
            } else if annotation.kind.is(NodeKind.TypeOptional) {
                let inner = node(parsed, child(parsed, annotation, 0u32))
                let pointee = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                    mut applications, substitutions, TypeWork.Target(owner, inner, TypeBindings.Outer, depth + 1usize, false))
                registry.store.optional_data(try copy_payload_from_pointee(pointee, inner.span))
            } else if let present((pointee, _)) = try sourced_borrow(definition.bytes.as_slice(), parsed, annotation, b"read") {
                if pointee.kind.is(NodeKind.TypeSlice) {
                    registry.store.byte_slice_pointer(PointerAccess.Read)
                } else if pointee.kind.is(NodeKind.TypeName) && pointee.children.end - pointee.children.begin == 1u32,
                    let present(argument) = substitutions.get((try name(definition.bytes.as_slice(), parsed, node(parsed, child(parsed, pointee, 0u32))))) {
                    let arg = *argument
                    if arg.is_unknown() || registry.store.identity_is_text(arg) || registry.store.identity_slice_element(arg).is_present() {
                        registry.store.byte_slice_pointer(PointerAccess.Read)
                    } else if let present(pt) = registry.store.identity_pointee(arg) {
                        if let Pointee.Product(prod) = pt,
                            declarations[prod.module_index].products[prod.index].name.as_slice() == b"CStr" ||
                            declarations[prod.module_index].products[prod.index].name.as_slice() == b"OsStr" ||
                            declarations[prod.module_index].products[prod.index].name.as_slice() == b"Path" {
                            registry.store.byte_slice_pointer(PointerAccess.Read)
                        } else {
                            DataType.Store(pointer_identity(sources, declarations, libraries, mut registry, PointerAccess.Read, pt))
                        }
                    } else {
                        DataType.Store(pointer_identity(sources, declarations, libraries, mut registry, PointerAccess.Read, Pointee.Store(arg.id())))
                    }
                } else if let success(pt) = capture resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                    mut applications, substitutions, TypeWork.Target(owner, pointee, TypeBindings.Outer, depth + 1usize, false)) {
                    DataType.Store(pointer_identity(sources, declarations, libraries, mut registry, PointerAccess.Read, pt))
                } else {
                    registry.store.byte_slice_pointer(PointerAccess.Read)
                }
            } else if let present((pointee, _)) = try sourced_borrow(definition.bytes.as_slice(), parsed, annotation, b"mut") {
                if pointee.kind.is(NodeKind.TypeSlice) {
                    registry.store.byte_slice_pointer(PointerAccess.Mut)
                } else if let success(pt) = capture resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                    mut applications, substitutions, TypeWork.Target(owner, pointee, TypeBindings.Outer, depth + 1usize, false)) {
                    DataType.Store(pointer_identity(sources, declarations, libraries, mut registry, PointerAccess.Mut, pt))
                } else {
                    registry.store.byte_slice_pointer(PointerAccess.Mut)
                }
            } else if is_application_projection(definition.bytes.as_slice(), parsed, substitutions, annotation) {
                let present(proj_dt) = resolve_application_projection(sources, mut declarations, mounts, libraries, mut registry,
                    mut applications, owner, substitutions, annotation, depth) else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericProjection) }
                if let present(product) = registry.store.product_of(proj_dt) {
                    let base = declarations[product.module_index].products.len()
                    let p_copy = if product.index < base { declarations[product.module_index].products[product.index].copyable }
                        else { applications.pending[product.module_index][product.index - base].copyable }
                    copyable = copyable && p_copy
                } else if let present(enumeration) = registry.store.enumeration_of(proj_dt) {
                    let base = declarations[enumeration.module_index].enumerations.len()
                    let e_copy = if enumeration.index < base { declarations[enumeration.module_index].enumerations[enumeration.index].copyable }
                        else { applications.enum_pending[enumeration.module_index][enumeration.index - base].copyable }
                    copyable = copyable && e_copy
                }
                proj_dt
            } else if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32,
                let present(argument) = substitutions.get((try name(definition.bytes.as_slice(), parsed, node(parsed, child(parsed, annotation, 0u32))))) {
                let ident = *argument
                if let present(cp) = registry.store.identity_optional_payload(ident) {
                    registry.store.optional_data(cp)
                } else if let present(pt) = registry.store.identity_pointee(ident) {
                    match pt {
                        Pointee.Scalar(scalar) => DataType.from_scalar(scalar),
                        Pointee.Product(product) => {
                            let base = declarations[product.module_index].products.len()
                            let p_copy = if product.index < base { declarations[product.module_index].products[product.index].copyable }
                                else { applications.pending[product.module_index][product.index - base].copyable }
                            copyable = copyable && p_copy
                            registry.store.product_data(product)
                        },
                        Pointee.Enumeration(enumeration) => {
                            let base = declarations[enumeration.module_index].enumerations.len()
                            let e_copy = if enumeration.index < base { declarations[enumeration.module_index].enumerations[enumeration.index].copyable }
                                else { applications.enum_pending[enumeration.module_index][enumeration.index - base].copyable }
                            copyable = copyable && e_copy
                            registry.store.enumeration_data(enumeration)
                        },
                        other => registry.store.pointee_value_type(other)
                    }
                } else if !ident.is_unknown() && !registry.store.identity_is_text(ident) &&
                    registry.store.identity_slice_element(ident).is_none() && !registry.store.identity_is_erased(ident) {
                    DataType.Store(ident.id())
                } else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericVariantType) }
            } else {
                match try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                    mut applications, substitutions, TypeWork.Target(owner, annotation, TypeBindings.Outer, depth + 1usize, false)) {
                    Pointee.Scalar(Scalar.Never) => { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericVariantType) },
                    Pointee.Scalar(scalar) => DataType.from_scalar(scalar),
                    Pointee.Product(product) => {
                        let base = declarations[product.module_index].products.len()
                        let p_copy = if product.index < base { declarations[product.module_index].products[product.index].copyable }
                            else { applications.pending[product.module_index][product.index - base].copyable }
                        copyable = copyable && p_copy
                        registry.store.product_data(product)
                    },
                    Pointee.Enumeration(enumeration) => {
                        let base = declarations[enumeration.module_index].enumerations.len()
                        let e_copy = if enumeration.index < base { declarations[enumeration.module_index].enumerations[enumeration.index].copyable }
                            else { applications.enum_pending[enumeration.module_index][enumeration.index - base].copyable }
                        copyable = copyable && e_copy
                        registry.store.enumeration_data(enumeration)
                    },
                    Pointee.Store(tid) => {
                        copyable = copyable && store_type_copyable(declarations, applications, registry.store, tid)
                        DataType.Store(tid)
                    },
                    _ => { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericVariantType) }
                }
            }
            types.push(ty)
        }
        applications.enum_pending[owner][slot].variants[ordinal].types = take types
    }
    applications.enum_pending[owner][slot].copyable = copyable
}

internal fn ref_cell_header(mut store: nylon_types.TypeStore, read sources: List<SourceModule>, core: usize, payload: Pointee): ProductHeader {
    let parsed = read source_file(sources, core).syntax
    let root = parsed.root
    let declaration = root.or_panic()
    let fields = alloc.vec.from_array([
        ProductField(List<u8>(), FieldType.Store(DataType.from_scalar(Scalar.Isize).id()), 0u64, false, declaration),
        ProductField(List<u8>(), match payload {
            Pointee.Scalar(scalar) => FieldType.Store(DataType.from_scalar(scalar).id()),
            Pointee.Product(product) => FieldType.Store(store.product_data(product).id()),
            Pointee.Enumeration(enumeration) => FieldType.Store(store.enumeration_data(enumeration).id()),
            Pointee.Array(array) => FieldType.Store(store.array_data(array).id()),
            Pointee.Optional(cp) => FieldType.Store(store.optional_data(cp).id()),
            Pointee.Store(tid) => FieldType.Store(tid)
        }, 0u64, false, declaration)
    ])
    ProductHeader(declaration, b"core.cell.RefCell".to_vec(), node(parsed, declaration), Map<List<u8>, usize>(),
        List<ProductParameter>(), none, none, false, false, ModuleVisibility.Public, none, present(take fields), 0u8)
}

internal fn intern_ref_cell(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, mut applications: ProductApplications,
    core: usize, payload: Pointee): ProductId {
    let norm = match payload {
        Pointee.Store(tid) => {
            let dt = DataType.Store(tid)
            if let present(s) = dt.scalar() { Pointee.Scalar(s) }
            else if let present(p) = registry.store.product_of(dt) { Pointee.Product(p) }
            else if let present(e) = registry.store.enumeration_of(dt) { Pointee.Enumeration(e) }
            else if registry.store.array_parts(tid).is_present() { registry.store.pointee_form(tid) }
            else { payload }
        },
        _ => payload
    }
    let key = norm.identity_key()
    if let present(existing) = declarations[core].ref_cells.get(key) { return *existing }
    let id = ProductId(core, declarations[core].products.len() + applications.pending[core].len())
    let entry = id
    let _ = declarations[core].ref_cells.insert(take key, entry)
    var header = ref_cell_header(mut registry.store, sources, core, norm)
    register_tuple_product(sources, declarations, libraries, mut registry, id, header.tuple_fields.as_view().or_panic().as_slice())
    applications.pending[core].push(take header)
    id
}

internal fn intern_product_application(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, mut applications: ProductApplications,
    origin: ProductId, take arguments: List<TypeIdentity>, span: Span, depth: usize): ProductId {
    var keys = with_capacity<(usize, usize, usize)>(arguments.len())
    for argument in arguments.as_slice() { keys.push(argument.key()) }
    let key = (origin.module_index, origin.index, take keys)
    if let present(existing) = applications.indices.get(key) { return *existing }
    let owner = origin.module_index
    let slot = applications.pending[owner].len()
    let id = ProductId(owner, declarations[owner].products.len() + slot)
    let unchanged_id = id
    let _ = applications.indices.insert(take key, take unchanged_id)
    register_application_product(sources, declarations, libraries, mut registry, id, origin, arguments.as_slice())
    applications.pending[owner].push(product_application_header(declarations[owner].products[origin.index],
        ProductApplication(origin, take arguments, List<ProductField>(), span)))
    let queued = id
    let task = (queued, depth)
    applications.fields.push(take task)
    id
}

fn product_application_header(read template: ProductHeader, take application: ProductApplication): ProductHeader {
    ProductHeader(template.declaration, template.name.as_slice().to_vec(), template.members,
        Map<List<u8>, usize>(), List<ProductParameter>(), template.destructor, none, false, template.copyable, template.visibility,
        present(take application), none, 0u8)
}

internal fn binary_product_key(origin: ProductId, first: Pointee, second: Pointee): BinaryProductKey {
    (origin.index, first.identity_key(), second.identity_key())
}

internal fn resolve_application_fields(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry,
    mut applications: ProductApplications, id: ProductId, depth: usize): Unit throws CheckError {
    let owner = id.module_index
    let slot = id.index - declarations[owner].products.len()
    var substitutions = Map<List<u8>, TypeIdentity>()
    let definition = source_file(sources, owner)
    let members = {
        let application = applications.pending[owner][slot].application.as_view().or_panic()
        let header = read declarations[owner].products[application.origin.index]
        for index in 0usize..header.parameters.len() {
            let argument = application.arguments[index]
            let _ = substitutions.insert(header.parameters[index].name.as_slice().to_vec(), take argument)
        }
        header.members
    }
    var fields = List<ProductField>()
    if members.kind.is(NodeKind.Module) {
        let application = applications.pending[owner][slot].application.as_view().or_panic()
        let header = read declarations[owner].products[application.origin.index]
        if header.name.as_slice() == b"RefCell" {
            fields.push(ProductField(b"borrow".to_vec(), FieldType.Store(DataType.from_scalar(Scalar.Isize).id()), 0u64, false, header.declaration))
        }
        let payload = if !application.arguments.is_empty() {
            let arg0 = application.arguments[0usize]
            if let present(cp) = registry.store.identity_optional_payload(arg0) {
                FieldType.Store(registry.store.optional_data(cp).id())
            } else if let present(pt) = registry.store.identity_pointee(arg0) {
                match pt {
                    Pointee.Scalar(scalar) => FieldType.Store(DataType.from_scalar(scalar).id()),
                    Pointee.Product(product) => FieldType.Store(registry.store.product_data(product).id()),
                    Pointee.Enumeration(enumeration) => FieldType.Store(registry.store.enumeration_data(enumeration).id()),
                    Pointee.Array(array) => FieldType.Store(registry.store.array_data(array).id()),
                    Pointee.Optional(cp) => FieldType.Store(registry.store.optional_data(cp).id()),
                    Pointee.Store(tid) => FieldType.Store(tid)
                }
            } else if arg0.is_unknown() || registry.store.identity_is_text(arg0) ||
                registry.store.identity_slice_element(arg0).is_present() || registry.store.identity_is_erased(arg0) {
                FieldType.Store(DataType.from_scalar(Scalar.Unit).id())
            } else { FieldType.Store(arg0.id()) }
        } else { FieldType.Store(DataType.from_scalar(Scalar.Unit).id()) }
        fields.push(ProductField(b"value".to_vec(), payload, 0u64, false, header.declaration))
        if header.name.as_slice() == b"MaybeUninit" && !application.arguments.is_empty() {
            let arg0 = application.arguments[0usize]
            let copyable = if let present(cp) = registry.store.identity_optional_payload(arg0) {
                match cp {
                    nylon_types.CopyPayload.Scalar(_) => true,
                    nylon_types.CopyPayload.Product(product) => {
                        let base = declarations[product.module_index].products.len()
                        if product.index < base { declarations[product.module_index].products[product.index].copyable }
                        else { applications.pending[product.module_index][product.index - base].copyable }
                    },
                    nylon_types.CopyPayload.Enumeration(enumeration) => {
                        let base = declarations[enumeration.module_index].enumerations.len()
                        if enumeration.index < base { declarations[enumeration.module_index].enumerations[enumeration.index].copyable }
                        else { applications.enum_pending[enumeration.module_index][enumeration.index - base].copyable }
                    },
                    _ => false
                }
            } else if let present(pt) = registry.store.identity_pointee(arg0) {
                match pt {
                    Pointee.Product(product) => {
                        let base = declarations[product.module_index].products.len()
                        if product.index < base { declarations[product.module_index].products[product.index].copyable }
                        else { applications.pending[product.module_index][product.index - base].copyable }
                    },
                    Pointee.Enumeration(enumeration) => {
                        let base = declarations[enumeration.module_index].enumerations.len()
                        if enumeration.index < base { declarations[enumeration.module_index].enumerations[enumeration.index].copyable }
                        else { applications.enum_pending[enumeration.module_index][enumeration.index - base].copyable }
                    },
                    Pointee.Store(tid) => registry.store.is_copy(tid),
                    _ => true
                }
            } else if arg0.is_unknown() || registry.store.identity_is_text(arg0) ||
                registry.store.identity_slice_element(arg0).is_present() || registry.store.identity_is_erased(arg0) {
                false
            } else { registry.store.is_copy(arg0.id()) }
            applications.pending[owner][slot].copyable = copyable
        }
        let application = core.mem.replace(mut applications.pending[owner][slot].application, none).or_panic()
        applications.pending[owner][slot].application = present(ProductApplication(application.origin,
            take application.arguments, take fields, application.span))
        return
    }
    for position in members.children.begin..members.children.end {
        let field_id = definition.syntax.children[position as usize]
        let field = node(definition.syntax, field_id)
        if field.kind.is(NodeKind.Destructor) || field.kind.is(NodeKind.Function) { continue }
        let (spelling, annotation, exported) = try product_member(definition.bytes.as_slice(), definition.syntax, field)
        let ty = if annotation.kind.is(NodeKind.TypePointer) {
            let operator = try operator_span(definition.syntax, annotation)
            let access = if read definition.bytes[operator.begin as usize..operator.end as usize] == b"mut" {
                PointerAccess.Mut
            } else { PointerAccess.Read }
            let target = node(definition.syntax, child(definition.syntax, annotation, 0u32))
            let spelling = read definition.bytes[target.span.begin as usize..target.span.end as usize]
            if let present(argument) = substitutions.get(spelling.to_vec()) {
                let arg = *argument
                if let present(shape) = registry.store.identity_erased_shape(arg) {
                    registry.store.field_erased_pointer(access, shape)
                } else if arg.is_unknown() || registry.store.identity_is_text(arg) || registry.store.identity_slice_element(arg).is_present() {
                    FieldType.Store(registry.store.byte_slice_pointer(access).id())
                } else if let present(pointee) = registry.store.identity_pointee(arg) {
                    FieldType.Store(pointer_identity(sources, declarations, libraries, mut registry, access, pointee))
                } else {
                    FieldType.Store(pointer_identity(sources, declarations, libraries, mut registry, access, Pointee.Store(arg.id())))
                }
            } else if target.kind.is(NodeKind.TypeSlice) {
                FieldType.Store(registry.store.byte_slice_pointer(access).id())
            } else if target.kind.is(NodeKind.TypePointer) {
                let inner_access = try thin_pointer_access(definition.bytes.as_slice(), definition.syntax, target)
                let inner_target = node(definition.syntax, child(definition.syntax, target, 0u32))
                let inner_pointee = if inner_target.kind.is(NodeKind.TypeName) && inner_target.children.end - inner_target.children.begin == 1u32,
                    let present(argument) = substitutions.get((try name(definition.bytes.as_slice(), definition.syntax, node(definition.syntax, child(definition.syntax, inner_target, 0u32))))) {
                    let arg = *argument
                    if let present(pt) = registry.store.identity_pointee(arg) { pt } else { Pointee.Store(arg.id()) }
                } else {
                    try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                        mut applications, substitutions, TypeWork.Target(owner, inner_target, TypeBindings.Outer, depth + 1usize, false))
                }
                let inner_ptr = pointer_identity(sources, declarations, libraries, mut registry, inner_access, inner_pointee)
                FieldType.Store(pointer_identity(sources, declarations, libraries, mut registry, access, Pointee.Store(inner_ptr)))
            } else {
                let pointee = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                    mut applications, substitutions, TypeWork.Target(owner, target, TypeBindings.Outer, depth + 1usize, false))
                FieldType.Store(pointer_identity(sources, declarations, libraries, mut registry, access, pointee))
            }
        } else if annotation.kind.is(NodeKind.TypeOptional) {
            var inner = node(definition.syntax, child(definition.syntax, annotation, 0u32))
            while inner.kind.is(NodeKind.TypeGroup) { inner = node(definition.syntax, child(definition.syntax, inner, 0u32)) }
            let borrowed_inner = if let present((pt, _)) = try sourced_borrow(definition.bytes.as_slice(), definition.syntax, inner, b"read") { present(pt) }
                else if let present((pt, _)) = try sourced_borrow(definition.bytes.as_slice(), definition.syntax, inner, b"mut") { present(pt) }
                else { none }
            if let present(pointee) = borrowed_inner {
                if pointee.kind.is(NodeKind.TypeSlice) {
                    let slice_id = if pointee.children.end - pointee.children.begin == 1u32 {
                        let elem_node = node(definition.syntax, child(definition.syntax, pointee, 0u32))
                        if let success(elem_pt) = capture resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                            mut applications, substitutions, TypeWork.Target(owner, elem_node, TypeBindings.Outer, depth + 1usize, false)),
                            !(if let Pointee.Scalar(Scalar.U8) = elem_pt { true } else { false }),
                            nylon_types.SliceElement.from_pointee(elem_pt).is_present() {
                            registry.store.field_slice(elem_pt, SliceBacking.Parameter(1usize)).id()
                        } else {
                            registry.store.byte_slice_pointer(PointerAccess.Read).id()
                        }
                    } else {
                        registry.store.byte_slice_pointer(PointerAccess.Read).id()
                    }
                    FieldType.Store(registry.store.optional_data(nylon_types.CopyPayload.Store(slice_id)).id())
                } else {
                    match try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                        mut applications, substitutions, TypeWork.Target(owner, pointee, TypeBindings.Outer, depth + 1usize, false)) {
                        Pointee.Scalar(Scalar.Never) => { throw unsupported_reason(inner.span, CheckReason.UnsupportedGenericOptionalField) },
                        Pointee.Scalar(scalar) => FieldType.Store(registry.store.optional_data(nylon_types.CopyPayload.Scalar(scalar)).id()),
                        Pointee.Product(product) => FieldType.Store(registry.store.optional_data(nylon_types.CopyPayload.ReadProduct(product)).id()),
                        Pointee.Enumeration(enumeration) => FieldType.Store(registry.store.optional_data(nylon_types.CopyPayload.Enumeration(enumeration)).id()),
                        _ => { throw unsupported_reason(inner.span, CheckReason.UnsupportedGenericOptionalField) }
                    }
                }
            } else if inner.kind.is(NodeKind.TypeOptional) {
                var inner2 = node(definition.syntax, child(definition.syntax, inner, 0u32))
                while inner2.kind.is(NodeKind.TypeGroup) { inner2 = node(definition.syntax, child(definition.syntax, inner2, 0u32)) }
                let inner_dt: DataType = if is_application_projection(definition.bytes.as_slice(), definition.syntax, substitutions, inner2) {
                    let present(pdt) = resolve_application_projection(sources, mut declarations, mounts, libraries, mut registry,
                        mut applications, owner, substitutions, inner2, depth) else { throw unsupported_reason(inner2.span, CheckReason.UnsupportedGenericProjection) }
                    registry.store.optional_data(data_type_to_copy_payload(registry.store, pdt))
                } else if inner2.kind.is(NodeKind.TypeName) && inner2.children.end - inner2.children.begin == 1u32,
                    let present(argument) = substitutions.get((try name(definition.bytes.as_slice(), definition.syntax, node(definition.syntax, child(definition.syntax, inner2, 0u32))))) {
                    let arg = *argument
                    if let present(cp) = registry.store.identity_optional_payload(arg) { registry.store.optional_data(cp) }
                    else if let present(pt) = registry.store.identity_pointee(arg) {
                        registry.store.optional_data(try copy_payload_from_pointee(pt, inner2.span))
                    } else { throw unsupported_reason(inner2.span, CheckReason.UnsupportedGenericOptionalField) }
                } else {
                    let pt = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                        mut applications, substitutions, TypeWork.Target(owner, inner2, TypeBindings.Outer, depth + 1usize, false))
                    registry.store.optional_data(try copy_payload_from_pointee(pt, inner2.span))
                }
                FieldType.Store(registry.store.optional_data(CopyPayload.Store(inner_dt.id())).id())
            } else if is_application_projection(definition.bytes.as_slice(), definition.syntax, substitutions, inner) {
                let present(pdt) = resolve_application_projection(sources, mut declarations, mounts, libraries, mut registry,
                    mut applications, owner, substitutions, inner, depth) else { throw unsupported_reason(inner.span, CheckReason.UnsupportedGenericProjection) }
                FieldType.Store(registry.store.optional_data(data_type_to_copy_payload(registry.store, pdt)).id())
            } else if inner.kind.is(NodeKind.TypeName) && inner.children.end - inner.children.begin == 1u32,
                let present(argument) = substitutions.get((try name(definition.bytes.as_slice(), definition.syntax, node(definition.syntax, child(definition.syntax, inner, 0u32))))) {
                let arg = *argument
                if let present(cp) = registry.store.identity_optional_payload(arg) {
                    FieldType.Store(registry.store.optional_data(cp).id())
                } else if let present(pointee) = registry.store.identity_pointee(arg) {
                    if let Pointee.Store(tid) = pointee, registry.store.is_pointer(tid) { FieldType.Store(tid) }
                    else { FieldType.Store(registry.store.optional_data(try copy_payload_from_pointee(pointee, inner.span)).id()) }
                } else { throw unsupported_reason(inner.span, CheckReason.UnsupportedGenericOptionalField) }
            } else {
                match try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                    mut applications, substitutions, TypeWork.Target(owner, inner, TypeBindings.Outer, depth + 1usize, false)) {
                    Pointee.Scalar(Scalar.Never) => { throw unsupported_reason(inner.span, CheckReason.UnsupportedGenericOptionalField) },
                    Pointee.Scalar(scalar) => FieldType.Store(registry.store.optional_data(nylon_types.CopyPayload.Scalar(scalar)).id()),
                    Pointee.Product(product) => FieldType.Store(registry.store.optional_data(nylon_types.CopyPayload.Product(product)).id()),
                    Pointee.Enumeration(enumeration) => FieldType.Store(registry.store.optional_data(nylon_types.CopyPayload.Enumeration(enumeration)).id()),
                    _ => { throw unsupported_reason(inner.span, CheckReason.UnsupportedGenericOptionalField) }
                }
            }
        } else if let present((pointee, origin)) = try sourced_borrow(definition.bytes.as_slice(), definition.syntax, annotation, b"read") {
            let app = applications.pending[owner][slot].application.as_view().or_panic()
            let template = read declarations[owner].products[app.origin.index]
            // A read view field is a view of its region, as in a declared product; with a destructor,
            // layout keeps the instance an owned value holding a read place (`read_view_owner`).
            let binder = if template.regions.len() == 1usize && !template.c_layout {
                let spelling = try name(definition.bytes.as_slice(), definition.syntax, origin)
                if let present(index) = template.regions.get(spelling) { present(*index) } else { none }
            } else { none }
            let is_text = if pointee.kind.is(NodeKind.TypeName),
                let present(NominalType.Text) = try annotation_nominal(sources, declarations, mounts[sources[owner].package_index], libraries, owner, pointee) {
                true
            } else { false }
            if pointee.kind.is(NodeKind.TypeSlice) {
                if pointee.children.end - pointee.children.begin == 1u32 {
                    let elem_node = node(definition.syntax, child(definition.syntax, pointee, 0u32))
                    if let success(elem_pt) = capture resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                        mut applications, substitutions, TypeWork.Target(owner, elem_node, TypeBindings.Outer, depth + 1usize, false)),
                        !(if let Pointee.Scalar(Scalar.U8) = elem_pt { true } else { false }),
                        nylon_types.SliceElement.from_pointee(elem_pt).is_present() {
                        registry.store.field_slice(elem_pt, SliceBacking.Parameter(1usize))
                    } else {
                        FieldType.Store(registry.store.byte_slice_pointer(PointerAccess.Read).id())
                    }
                } else {
                    FieldType.Store(registry.store.byte_slice_pointer(PointerAccess.Read).id())
                }
            } else if pointee.kind.is(NodeKind.TypeErased) || is_text {
                FieldType.Store(registry.store.byte_slice_pointer(PointerAccess.Read).id())
            } else if pointee.kind.is(NodeKind.TypeName) && pointee.children.end - pointee.children.begin == 1u32,
                let present(argument) = substitutions.get((try name(definition.bytes.as_slice(), definition.syntax, node(definition.syntax, child(definition.syntax, pointee, 0u32))))) {
                let arg = *argument
                if let present(shape) = registry.store.identity_erased_shape(arg) {
                    registry.store.field_erased_pointer(PointerAccess.Read, shape)
                } else if arg.is_unknown() || registry.store.identity_is_text(arg) || registry.store.identity_slice_element(arg).is_present() {
                    FieldType.Store(registry.store.byte_slice_pointer(PointerAccess.Read).id())
                } else if let present(Pointee.Product(product)) = registry.store.identity_pointee(arg) {
                    if let present(index) = binder { registry.store.field_region_product(product, index, PointerAccess.Read) }
                    else { FieldType.Store(pointer_identity(sources, declarations, libraries, mut registry, PointerAccess.Read, Pointee.Product(product))) }
                } else if let present(pt) = registry.store.identity_pointee(arg) {
                    FieldType.Store(pointer_identity(sources, declarations, libraries, mut registry, PointerAccess.Read, pt))
                } else {
                    FieldType.Store(pointer_identity(sources, declarations, libraries, mut registry, PointerAccess.Read, Pointee.Store(arg.id())))
                }
            } else if let success(pt) = capture resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                mut applications, substitutions, TypeWork.Target(owner, pointee, TypeBindings.Outer, depth + 1usize, false)) {
                if let Pointee.Product(product) = pt, let present(index) = binder {
                    registry.store.field_region_product(product, index, PointerAccess.Read)
                } else { FieldType.Store(pointer_identity(sources, declarations, libraries, mut registry, PointerAccess.Read, pt)) }
            } else {
                FieldType.Store(pointer_identity(sources, declarations, libraries, mut registry, PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
            }
        } else if let present((pointee, origin)) = try sourced_borrow(definition.bytes.as_slice(), definition.syntax, annotation, b"mut") {
            let app = applications.pending[owner][slot].application.as_view().or_panic()
            let template = read declarations[owner].products[app.origin.index]
            let binder = if template.regions.len() == 1usize && !template.c_layout && !template.copyable {
                let spelling = try name(definition.bytes.as_slice(), definition.syntax, origin)
                if let present(index) = template.regions.get(spelling) { present(*index) } else { none }
            } else { none }
            if pointee.kind.is(NodeKind.TypeSlice) || pointee.kind.is(NodeKind.TypeErased) {
                FieldType.Store(registry.store.byte_slice_pointer(PointerAccess.Mut).id())
            } else if pointee.kind.is(NodeKind.TypeName) && pointee.children.end - pointee.children.begin == 1u32,
                let present(argument) = substitutions.get((try name(definition.bytes.as_slice(), definition.syntax, node(definition.syntax, child(definition.syntax, pointee, 0u32))))) {
                let arg = *argument
                if let present(shape) = registry.store.identity_erased_shape(arg) {
                    registry.store.field_erased_pointer(PointerAccess.Mut, shape)
                } else if arg.is_unknown() || registry.store.identity_is_text(arg) || registry.store.identity_slice_element(arg).is_present() {
                    FieldType.Store(registry.store.byte_slice_pointer(PointerAccess.Mut).id())
                } else if let present(Pointee.Product(product)) = registry.store.identity_pointee(arg) {
                    if let present(index) = binder { registry.store.field_region_product(product, index, PointerAccess.Mut) }
                    else { FieldType.Store(pointer_identity(sources, declarations, libraries, mut registry, PointerAccess.Mut, Pointee.Product(product))) }
                } else if let present(pt) = registry.store.identity_pointee(arg) {
                    FieldType.Store(pointer_identity(sources, declarations, libraries, mut registry, PointerAccess.Mut, pt))
                } else {
                    FieldType.Store(pointer_identity(sources, declarations, libraries, mut registry, PointerAccess.Mut, Pointee.Store(arg.id())))
                }
            } else if let success(pt) = capture resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                mut applications, substitutions, TypeWork.Target(owner, pointee, TypeBindings.Outer, depth + 1usize, false)) {
                if let Pointee.Product(product) = pt, let present(index) = binder {
                    registry.store.field_region_product(product, index, PointerAccess.Mut)
                } else { FieldType.Store(pointer_identity(sources, declarations, libraries, mut registry, PointerAccess.Mut, pt)) }
            } else {
                FieldType.Store(pointer_identity(sources, declarations, libraries, mut registry, PointerAccess.Mut, Pointee.Scalar(Scalar.U8)))
            }
        } else if annotation.kind.is(NodeKind.TypeArray) {
            let pointee = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                mut applications, substitutions, TypeWork.Target(owner, annotation, TypeBindings.Outer, depth + 1usize, false))
            match pointee {
                Pointee.Array(array) => FieldType.Store(registry.store.array_data(array).id()),
                Pointee.Store(tid) => FieldType.Store(tid),
                _ => { throw unsupported_reason(annotation.span, CheckReason.UnsupportedArrayField) }
            }
        } else if annotation.kind.is(NodeKind.TypeCallable) {
            FieldType.Store(pointer_identity(sources, declarations, libraries, mut registry, PointerAccess.Read, Pointee.Scalar(Scalar.U8)))
        } else if let present(scalar) = try atomic_scalar_field(sources, declarations, mounts[sources[owner].package_index], libraries, owner, annotation) {
            FieldType.Store(DataType.from_scalar(scalar).id())
        } else if is_application_projection(definition.bytes.as_slice(), definition.syntax, substitutions, annotation) {
            let present(pdt) = resolve_application_projection(sources, mut declarations, mounts, libraries, mut registry,
                mut applications, owner, substitutions, annotation, depth) else { throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericProjection) }
            FieldType.Store(pdt.id())
        } else if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32,
            let present(argument) = substitutions.get((try name(definition.bytes.as_slice(), definition.syntax, node(definition.syntax, child(definition.syntax, annotation, 0u32))))) {
            let arg = *argument
            if let present(cp) = registry.store.identity_optional_payload(arg) {
                FieldType.Store(registry.store.optional_data(cp).id())
            } else if let present(pt) = registry.store.identity_pointee(arg) {
                match pt {
                    Pointee.Scalar(scalar) => FieldType.Store(DataType.from_scalar(scalar).id()),
                    Pointee.Product(product) => FieldType.Store(registry.store.product_data(product).id()),
                    Pointee.Enumeration(enumeration) => FieldType.Store(registry.store.enumeration_data(enumeration).id()),
                    Pointee.Array(array) => FieldType.Store(registry.store.array_data(array).id()),
                    Pointee.Optional(cp) => FieldType.Store(registry.store.optional_data(cp).id()),
                    Pointee.Store(tid) => FieldType.Store(tid)
                }
            } else if arg.is_unknown() || registry.store.identity_is_text(arg) ||
                registry.store.identity_slice_element(arg).is_present() || registry.store.identity_is_erased(arg) {
                throw unsupported_reason(annotation.span, CheckReason.UnsupportedGenericFieldType)
            } else { FieldType.Store(arg.id()) }
        } else {
            match try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                mut applications, substitutions, TypeWork.Target(owner, annotation, TypeBindings.Outer, depth + 1usize, false)) {
                Pointee.Scalar(scalar) => FieldType.Store(DataType.from_scalar(scalar).id()),
                Pointee.Product(product) => FieldType.Store(registry.store.product_data(product).id()),
                Pointee.Enumeration(enumeration) => FieldType.Store(registry.store.enumeration_data(enumeration).id()),
                Pointee.Array(array) => FieldType.Store(registry.store.array_data(array).id()),
                Pointee.Optional(cp) => FieldType.Store(registry.store.optional_data(cp).id()),
                Pointee.Store(tid) => FieldType.Store(tid)
            }
        }
        // A direct type parameter makes Copy conditional on its concrete field type.
        if applications.pending[owner][slot].copyable && annotation.kind.is(NodeKind.TypeName) &&
            substitutions.contains_key(definition.bytes.as_slice()[annotation.span.begin as usize..annotation.span.end as usize].to_vec()) {
            let ty_id = ty.id()
            let field_copy = if let present(p) = registry.store.product_of(DataType.Store(ty_id)) {
                let base = declarations[p.module_index].products.len()
                if p.index < base { declarations[p.module_index].products[p.index].copyable }
                else { applications.pending[p.module_index][p.index - base].copyable }
            } else if let present(e) = registry.store.enumeration_of(DataType.Store(ty_id)) {
                let base = declarations[e.module_index].enumerations.len()
                if e.index < base { declarations[e.module_index].enumerations[e.index].copyable }
                else { applications.enum_pending[e.module_index][e.index - base].copyable }
            } else { true }
            if !field_copy { applications.pending[owner][slot].copyable = false }
        } else if applications.pending[owner][slot].copyable && annotation.kind.is(NodeKind.TypeArray) {
            if !store_type_copyable(declarations, applications, registry.store, ty.id()) {
                applications.pending[owner][slot].copyable = false
            }
        }
        fields.push(ProductField(take spelling, ty, 0u64, exported, field_id))
    }
    let application = core.mem.replace(mut applications.pending[owner][slot].application, none).or_panic()
    applications.pending[owner][slot].application = present(ProductApplication(application.origin,
        take application.arguments, take fields, application.span))
}

internal fn all_default_parameters(read parameters: List<ProductParameter>): bool {
    if parameters.is_empty() { return false }
    for parameter in parameters.as_slice() {
        if parameter.default_type.is_none() { return false }
    }
    true
}

internal fn collect_application_roots(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry,
    mut applications: ProductApplications, owner: usize, take roots: List<SyntaxNode>): (Map<u32, ProductId>, Map<u32, EnumId>) throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let module_mounts = read mounts[sources[owner].package_index]
    let empty = Map<List<u8>, TypeIdentity>()
    var uses = Map<u32, ProductId>()
    var enum_uses = Map<u32, EnumId>()
    var work = take roots
    work.reverse()
    while let present(annotation) = work.pop() {
        if annotation.kind.is(NodeKind.TypeOptional) && annotation.children.end > annotation.children.begin {
            work.push(node(parsed, child(parsed, annotation, 0u32)))
            continue
        }
        if annotation.kind.is(NodeKind.TypeOutcome) && annotation.children.end - annotation.children.begin == 2u32 {
            let args = node(parsed, child(parsed, annotation, 1u32))
            if args.kind.is(NodeKind.TypeArguments) {
                for pos in args.children.begin..args.children.end {
                    if let success(arg_ann) = capture generic_type_argument(parsed, parsed.children[pos as usize]) {
                        work.push(arg_ann)
                    }
                }
            }
            continue
        }
        if annotation.kind.is(NodeKind.TypeTuple) {
            var deferred = false
            for pos in annotation.children.begin..annotation.children.end {
                let child_node = node(parsed, parsed.children[pos as usize])
                if child_node.kind.is(NodeKind.TypeErased) || child_node.kind.is(NodeKind.TypePinned) ||
                    child_node.kind.is(NodeKind.TypeSlice) {
                    deferred = true
                    break
                }
            }
            if deferred { continue }
            let Pointee.Product(id) = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                mut applications, empty, TypeWork.Target(owner, annotation, TypeBindings.Empty, 0usize, true)) else {
                panic("tuple must resolve to a product")
            }
            let _ = uses.insert(annotation.span.begin, id)
            continue
        }
        if annotation.kind.is(NodeKind.TypeOwner) || (annotation.kind.is(NodeKind.TypePinned) &&
            node(parsed, child(parsed, annotation, 0u32)).kind.is(NodeKind.TypeOwner)) {
            let Pointee.Product(id) = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                mut applications, empty, TypeWork.Target(owner, annotation, TypeBindings.Empty, 0usize, false)) else {
                panic("owner type must resolve to a product")
            }
            let _ = uses.insert(annotation.span.begin, id)
            continue
        }
        if annotation.kind.is(NodeKind.TypeApply) || annotation.kind.is(NodeKind.GenericApply) {
            if (try ref_cell_application(sources, declarations, module_mounts, libraries, owner, annotation)).is_present() {
                let Pointee.Product(id) = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                    mut applications, empty, TypeWork.Target(owner, annotation, TypeBindings.Empty, 0usize, false)) else {
                    panic("cell application must resolve to a product")
                }
                let _ = uses.insert(annotation.span.begin, id)
                continue
            }
            let base = node(parsed, child(parsed, annotation, 0u32))
            if imported_module(declarations, owner, b"core".to_vec()).is_none() {
                if try atomic_name(sources, module_mounts, libraries, owner, base, b"AtomicPtr") { continue }
                if let present(payload) = try optional_cell_annotation(sources, module_mounts, libraries, owner, annotation) {
                    work.push(node(parsed, payload))
                    continue
                }
            }
            if base.kind.is(NodeKind.TypeName),
                let present(target) = try annotation_nominal(sources, declarations, module_mounts,
                    libraries, owner, base) {
                if let NominalType.Alias(alias_id) = target,
                    generic_alias_parameters(sources, declarations, alias_id).is_present() {
                    // A generic alias applied: its target with the arguments substituted.
                    let resolved = try resolve_concrete_type(sources, mut declarations, mounts, libraries,
                        mut registry, mut applications, empty, TypeWork.Target(owner, annotation, TypeBindings.Empty, 0usize, false))
                    match resolved {
                        Pointee.Product(id) => { let _ = uses.insert(annotation.span.begin, id) },
                        Pointee.Enumeration(id) => { let _ = enum_uses.insert(annotation.span.begin, id) },
                        _ => {}
                    }
                    continue
                }
                if let NominalType.Product(origin) = target,
                    !declarations[origin.module_index].products[origin.index].parameters.is_empty() {
                    let Pointee.Product(id) = try resolve_concrete_type(sources, mut declarations, mounts, libraries,
                        mut registry, mut applications, empty, TypeWork.Target(owner, annotation, TypeBindings.Empty, 0usize, false)) else {
                        panic("application must resolve to a product")
                    }
                    let _ = uses.insert(annotation.span.begin, id)
                    continue
                }
                if let NominalType.Enumeration(origin) = target,
                    !declarations[origin.module_index].enumerations[origin.index].parameters.is_empty() {
                    let Pointee.Enumeration(id) = try resolve_concrete_type(sources, mut declarations, mounts, libraries,
                        mut registry, mut applications, empty, TypeWork.Target(owner, annotation, TypeBindings.Empty, 0usize, false)) else {
                        panic("enum application must resolve to an enumeration")
                    }
                    let _ = enum_uses.insert(annotation.span.begin, id)
                    continue
                }
            }
        }
        if annotation.kind.is(NodeKind.TypeName) {
            if (try atomic_scalar_field(sources, declarations, module_mounts, libraries, owner, annotation)).is_present() { continue }
            if let present(NominalType.Product(origin)) = try annotation_nominal(sources, declarations, module_mounts,
                libraries, owner, annotation) {
                let header = read declarations[origin.module_index].products[origin.index]
                if all_default_parameters(header.parameters) && header.regions.is_empty() && !header.c_layout {
                    let Pointee.Product(id) = try resolve_concrete_type(sources, mut declarations, mounts, libraries,
                        mut registry, mut applications, empty, TypeWork.Target(owner, annotation, TypeBindings.Empty, 0usize, false)) else {
                        panic("default application must resolve to a product")
                    }
                    let _ = uses.insert(annotation.span.begin, id)
                    continue
                }
            }
        }
        for position in annotation.children.begin..annotation.children.end {
            work.push(node(parsed, parsed.children[position as usize]))
        }
    }
    (take uses, take enum_uses)
}

fn contains_self_name(read bytes: [u8], read parsed: Parsed, node_val: SyntaxNode): bool {
    var stack = alloc.vec.from_array([node_val])
    while let present(curr) = stack.pop() {
        if curr.kind.is(NodeKind.Name) &&
            read bytes[curr.span.begin as usize..curr.span.end as usize] == b"Self" {
            return true
        }
        for p in curr.children.begin..curr.children.end {
            stack.push(node(parsed, parsed.children[p as usize]))
        }
    }
    false
}

fn has_type_parameters(read bytes: [u8], read parsed: Parsed, member: SyntaxNode): bool {
    for part_pos in member.children.begin..member.children.end {
        let part = node(parsed, parsed.children[part_pos as usize])
        if !part.kind.is(NodeKind.GenericParameters) { continue }
        for p in part.children.begin..part.children.end {
            let param = node(parsed, parsed.children[p as usize])
            if let present(op) = param.operation {
                let sp = parsed.tokens[op as usize].span
                if read bytes[sp.begin as usize..sp.end as usize] == b"region" { continue }
            }
            return true
        }
    }
    false
}

fn owner_annotation(read parsed: Parsed, annotation: SyntaxNode): bool {
    if annotation.kind.is(NodeKind.TypeOwner) { return true }
    if (annotation.kind.is(NodeKind.TypePinned) || annotation.kind.is(NodeKind.TypeSources) ||
        annotation.kind.is(NodeKind.TypeGroup)) && annotation.children.end > annotation.children.begin {
        return owner_annotation(parsed, node(parsed, child(parsed, annotation, 0u32)))
    }
    false
}

internal fn collect_constant_root(read parsed: Parsed, member: SyntaxNode, mut roots: List<SyntaxNode>): Unit {
    var c_offset = 0u32
    let c_children = member.children.end - member.children.begin
    while c_offset < c_children {
        let part = node(parsed, child(parsed, member, c_offset))
        if !part.kind.is(NodeKind.Visibility) && !part.kind.is(NodeKind.Attribute) && !part.kind.is(NodeKind.Modifier) { break }
        c_offset += 1u32
    }
    if c_offset + 2u32 < c_children {
        roots.push(node(parsed, child(parsed, member, c_offset + 1u32)))
    }
}

internal fn collect_implementation_roots(read bytes: [u8], read parsed: Parsed, members: SyntaxNode, mut roots: List<SyntaxNode>): Unit {
    for position in members.children.begin..members.children.end {
        let member = node(parsed, parsed.children[position as usize])
        if member.kind.is(NodeKind.Constant) {
            collect_constant_root(parsed, member, mut roots)
        } else if member.kind.is(NodeKind.AssociatedType) {
            let mcount = member.children.end - member.children.begin
            if mcount < 2u32 { continue }
            let value = node(parsed, child(parsed, member, mcount - 1u32))
            if !value.kind.is(NodeKind.DefaultType) { continue }
            roots.push(node(parsed, child(parsed, value, 0u32)))
        } else if member.kind.is(NodeKind.Function) {
            if has_type_parameters(bytes, parsed, member) { continue }
            for part_pos in member.children.begin..member.children.end {
                let part = node(parsed, parsed.children[part_pos as usize])
                if part.kind.is(NodeKind.Parameters) {
                    for p in part.children.begin..part.children.end {
                        let param = node(parsed, parsed.children[p as usize])
                        if param.kind.is(NodeKind.Parameter) {
                            roots.push(node(parsed, child(parsed, param, parameter_annotation(parsed, param))))
                        }
                    }
                } else if part.kind.is(NodeKind.TypeEffect) {
                    roots.push(node(parsed, child(parsed, part, 0u32)))
                } else if part.kind.is(NodeKind.TypeApply) || part.kind.is(NodeKind.TypeTuple) ||
                    part.kind.is(NodeKind.TypeName) || part.kind.is(NodeKind.TypeOptional) ||
                    part.kind.is(NodeKind.TypeOutcome) {
                    roots.push(part)
                }
            }
        }
    }
}

internal fn collect_product_applications(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    read constants: List<Constant>, mut registry: TypeRegistry): ProductApplications throws CheckError {
    var applications = ProductApplications(Map<(usize, usize, List<(usize, usize, usize)>), ProductId>(),
        List<List<ProductHeader>>(), Map<List<u32>, ProductId>(), List<(ProductId, usize)>(),
        Map<(usize, usize, List<(usize, usize, usize)>), EnumId>(), List<List<Enumeration>>(), List<(EnumId, usize)>())
    for _ in 0usize..sources.len() {
        applications.pending.push(List<ProductHeader>())
        applications.enum_pending.push(List<Enumeration>())
    }
    let empty = Map<List<u8>, TypeIdentity>()
    for owner in 0usize..declarations.len() {
        for index in 0usize..declarations[owner].aliases.len() {
            // A generic alias resolves where it is applied, with its type arguments substituted.
            if generic_alias_parameters(sources, declarations, AliasId(owner, index)).is_present() { continue }
            if let AliasState.Unseen = declarations[owner].aliases[index].state {
                let _ = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry, mut applications,
                    empty, TypeWork.EnterAlias(AliasId(owner, index), 0usize))
            }
        }
    }
    var static_payloads = with_capacity<List<SyntaxNode>>(sources.len())
    for _ in 0usize..sources.len() { static_payloads.push(List<SyntaxNode>()) }
    for item in constants.as_slice() {
        if let ConstantType.StaticOptionalCell(payload, _) | ConstantType.Deferred(payload) | ConstantType.StaticProduct(payload, _, _) = item.ty {
            static_payloads[item.module_index].push(node(source_file(sources, item.module_index).syntax, payload))
        }
    }
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let scope = read declarations[owner]
        var roots = core.mem.replace(mut static_payloads[owner], List<SyntaxNode>())
        for header in scope.products.as_slice() {
            if !header.parameters.is_empty() { continue }
            for position in header.members.children.begin..header.members.children.end {
                let member = node(parsed, parsed.children[position as usize])
                if !member.kind.is(NodeKind.FieldDeclaration) { continue }
                roots.push(node(parsed, child(parsed, member, member.children.end - member.children.begin - 1u32)))
            }
        }
        for enumeration in scope.enumerations.as_slice() {
            if !enumeration.parameters.is_empty() { continue }
            for variant in enumeration.variants.as_slice() {
                for position in variant.fields.begin..variant.fields.end {
                    roots.push(node(parsed, parsed.children[position as usize]))
                }
            }
        }
        for (id, _) in scope.interfaces.nominal_result_annotations() {
            roots.push(node(parsed, id))
        }
        for iface_idx in 0usize..scope.interfaces.declaration_count() {
            if let present(methods) = scope.interfaces.typed_methods(iface_idx) {
                let iter_ordered = interfaces.source_ordered(methods)
                for iter_position in 0usize..iter_ordered.len() {
                    let method_id = iter_ordered[iter_position]
                    let member = node(parsed, method_id)
                    if has_type_parameters(source.bytes.as_slice(), parsed, member) { continue }
                    for part_pos in member.children.begin..member.children.end {
                        let part = node(parsed, parsed.children[part_pos as usize])
                        if part.kind.is(NodeKind.Parameters) {
                            for p in part.children.begin..part.children.end {
                                let param = node(parsed, parsed.children[p as usize])
                                if param.kind.is(NodeKind.Parameter) {
                                    let ann = node(parsed, child(parsed, param, parameter_annotation(parsed, param)))
                                    if (ann.kind.is(NodeKind.TypeApply) || ann.kind.is(NodeKind.TypeTuple)) &&
                                        !contains_self_name(source.bytes.as_slice(), parsed, ann) {
                                        roots.push(ann)
                                    }
                                }
                            }
                        } else if part.kind.is(NodeKind.TypeTuple) {
                            roots.push(part)
                        } else if part.kind.is(NodeKind.TypeOptional) &&
                            node(parsed, child(parsed, part, 0u32)).kind.is(NodeKind.TypeTuple) {
                            roots.push(node(parsed, child(parsed, part, 0u32)))
                        }
                    }
                }
            }
        }
        for implementation in scope.implementations.as_slice() {
            let members = implementation.members
            for position in members.children.begin..members.children.end {
                let member = node(parsed, parsed.children[position as usize])
                if member.kind.is(NodeKind.Constant) {
                    collect_constant_root(parsed, member, mut roots)
                    continue
                }
                if !member.kind.is(NodeKind.Function) || has_type_parameters(source.bytes.as_slice(), parsed, member) { continue }
                for part_pos in member.children.begin..member.children.end {
                    let part = node(parsed, parsed.children[part_pos as usize])
                    if part.kind.is(NodeKind.Parameters) {
                        for p in part.children.begin..part.children.end {
                            let param = node(parsed, parsed.children[p as usize])
                            if param.kind.is(NodeKind.Parameter) {
                                roots.push(node(parsed, child(parsed, param, parameter_annotation(parsed, param))))
                            }
                        }
                    } else if part.kind.is(NodeKind.TypeApply) || part.kind.is(NodeKind.TypeTuple) ||
                        part.kind.is(NodeKind.TypeOptional) || part.kind.is(NodeKind.TypeOutcome) {
                        roots.push(part)
                    }
                }
            }
        }
        for extension in scope.nominal_implementations.as_slice() {
            let item = node(parsed, extension.id)
            if !item.kind.is(NodeKind.Extension) { continue }
            let offset = extension.offset + (interfaces.unsafe_extension(source.bytes.as_slice(), parsed, extension) as u32)
            let total = item.children.end - item.children.begin
            if total >= offset + 2u32 {
                roots.push(node(parsed, child(parsed, item, offset)))
                roots.push(node(parsed, child(parsed, item, offset + 1u32)))
            }
            let members = node(parsed, child(parsed, item, total - 1u32))
            collect_implementation_roots(source.bytes.as_slice(), parsed, members, mut roots)
        }
        var bodies = List<NodeId>()
        var ext_members = List<SyntaxNode>()
        for extension in scope.inherent_extensions.as_slice() {
            let item = node(parsed, extension.id)
            roots.push(node(parsed, child(parsed, item, extension.offset)))
            ext_members.push(node(parsed, child(parsed, item, extension.offset + 1u32)))
        }
        for extension in scope.generic_extensions.as_slice() {
            let item = node(parsed, extension.id)
            let offset = extension.offset
            if !item.kind.is(NodeKind.Extension) || item.children.end - item.children.begin != offset + 3u32 { continue }
            let binder = node(parsed, child(parsed, item, offset))
            let members = node(parsed, child(parsed, item, offset + 2u32))
            if !binder.kind.is(NodeKind.GenericParameters) || !members.kind.is(NodeKind.Members) { continue }
            var regions_only = binder.children.end > binder.children.begin
            for p in binder.children.begin..binder.children.end {
                let param = node(parsed, parsed.children[p as usize])
                let present(op) = param.operation else { regions_only = false; break }
                let marker = parsed.tokens[op as usize].span
                if read source.bytes.as_slice()[marker.begin as usize..marker.end as usize] != b"region" {
                    regions_only = false
                    break
                }
            }
            if !regions_only { continue }
            roots.push(node(parsed, child(parsed, item, offset + 1u32)))
            ext_members.push(members)
        }
        for members in ext_members.as_slice() {
            for position in members.children.begin..members.children.end {
                let id = parsed.children[position as usize]
                let member = node(parsed, id)
                if member.kind.is(NodeKind.Constant) {
                    collect_constant_root(parsed, member, mut roots)
                    continue
                }
                if !member.kind.is(NodeKind.Function) { continue }
                var is_generic = false
                for part_pos in member.children.begin..member.children.end {
                    if node(parsed, parsed.children[part_pos as usize]).kind.is(NodeKind.GenericParameters) {
                        is_generic = true
                        break
                    }
                }
                if is_generic { continue }
                for part_pos in member.children.begin..member.children.end {
                    let part_id = parsed.children[part_pos as usize]
                    let part = node(parsed, part_id)
                    if part.kind.is(NodeKind.Block) { bodies.push(part_id) }
                    else if part.kind.is(NodeKind.Parameters) {
                        for p in part.children.begin..part.children.end {
                            let param = node(parsed, parsed.children[p as usize])
                            if param.kind.is(NodeKind.Parameter) {
                                roots.push(node(parsed, child(parsed, param, parameter_annotation(parsed, param))))
                            }
                        }
                    } else if part.kind.is(NodeKind.TypeEffect) {
                        roots.push(node(parsed, child(parsed, part, 0u32)))
                    } else if part.kind.is(NodeKind.TypeApply) || part.kind.is(NodeKind.TypeTuple) ||
                        part.kind.is(NodeKind.TypeOptional) || part.kind.is(NodeKind.TypeOutcome) ||
                        part.kind.is(NodeKind.TypePointer) || part.kind.is(NodeKind.TypeSources) {
                        roots.push(part)
                    }
                }
            }
        }
        for header in scope.function_headers.as_slice() {
            let result = node(parsed, header.result)
            if let present(generic) = header.generics.as_view() {
                if owner_annotation(parsed, result) &&
                    !(try contains_generic_parameter(source.bytes.as_slice(), parsed, result, generic.names)) {
                    let root = result
                    roots.push(root)
                }
                for id in header.parameters.as_slice() {
                    let parameter = node(parsed, id)
                    let annotation = node(parsed, child(parsed, parameter, parameter_annotation(parsed, parameter)))
                    if owner_annotation(parsed, annotation) &&
                        !(try contains_generic_parameter(source.bytes.as_slice(), parsed, annotation, generic.names)) {
                        let root = annotation
                        roots.push(root)
                    }
                }
                if let GenericType.TupleResult(_) = generic.result {
                    for position in result.children.begin..result.children.end {
                        let component = node(parsed, parsed.children[position as usize])
                        if !(try contains_generic_parameter(source.bytes.as_slice(), parsed, component, generic.names)) {
                            roots.push(component)
                        }
                    }
                } else if result.kind.is(NodeKind.TypeTuple) { roots.push(result) }
                continue
            }
            if header.c_symbol.is_none() || header.body.index != header.declaration.index { bodies.push(header.body) }
            roots.push(result)
            if let present(error) = header.error { roots.push(node(parsed, error)) }
            for id in header.parameters.as_slice() {
                let parameter = node(parsed, id)
                roots.push(node(parsed, child(parsed, parameter, parameter_annotation(parsed, parameter))))
            }
        }
        while let present(id) = bodies.pop() {
            let item = node(parsed, id)
            if item.kind.is(NodeKind.TypeApply),
                (try ref_cell_application(sources, declarations, mounts[sources[owner].package_index], libraries, owner, item)).is_present() {
                roots.push(item)
                continue
            }
            if item.kind.is(NodeKind.GenericApply) && item.children.end - item.children.begin >= 2u32 {
                let gbase = node(parsed, child(parsed, item, 0u32))
                if gbase.kind.is(NodeKind.Name),
                    let success(present(NominalType.Enumeration(origin))) = capture annotation_nominal(sources, declarations, mounts[sources[owner].package_index], libraries, owner, gbase),
                    !declarations[origin.module_index].enumerations[origin.index].parameters.is_empty() {
                    let root_item = item
                    roots.push(root_item)
                }
                let targs = node(parsed, child(parsed, item, 1u32))
                for pos in targs.children.begin..targs.children.end {
                    let arg_node = node(parsed, parsed.children[pos as usize])
                    let inner = if arg_node.kind.is(NodeKind.TypeArgument) && arg_node.children.end > arg_node.children.begin {
                        node(parsed, child(parsed, arg_node, 0u32))
                    } else { arg_node }
                    if inner.kind.is(NodeKind.TypeApply) || inner.kind.is(NodeKind.TypeTuple) ||
                        inner.kind.is(NodeKind.TypeOptional) || inner.kind.is(NodeKind.TypeOutcome) ||
                        inner.kind.is(NodeKind.TypeArray) || inner.kind.is(NodeKind.TypeSlice) ||
                        inner.kind.is(NodeKind.TypePointer) || inner.kind.is(NodeKind.TypeOwner) ||
                        inner.kind.is(NodeKind.TypePinned) || inner.kind.is(NodeKind.TypeGroup) {
                        roots.push(inner)
                    }
                }
            }
            if item.kind.is(NodeKind.Closure) && item.children.end - item.children.begin >= 2u32 {
                let count = item.children.end - item.children.begin
                let offset = if node(parsed, child(parsed, item, 0u32)).kind.is(NodeKind.Modifier) { 1u32 } else { 0u32 }
                if offset < count {
                    let inputs = node(parsed, child(parsed, item, offset))
                    if inputs.kind.is(NodeKind.Parameters) {
                        for pos in inputs.children.begin..inputs.children.end {
                            let param = node(parsed, parsed.children[pos as usize])
                            let pcount = param.children.end - param.children.begin
                            if pcount >= 2u32 {
                                roots.push(node(parsed, child(parsed, param, pcount - 1u32)))
                            }
                        }
                    }
                    if count == offset + 3u32 {
                        let ret_node = node(parsed, child(parsed, item, offset + 1u32))
                        if ret_node.kind.is(NodeKind.TypeEffect) {
                            for pos in ret_node.children.begin..ret_node.children.end {
                                roots.push(node(parsed, parsed.children[pos as usize]))
                            }
                        } else {
                            roots.push(ret_node)
                        }
                    }
                    bodies.push(child(parsed, item, count - 1u32))
                    continue
                }
            }
            if item.kind.is(NodeKind.Binding) {
                let count = item.children.end - item.children.begin
                let has_else = count >= 3u32 && node(parsed, child(parsed, item, count - 1u32)).kind.is(NodeKind.LetElse)
                if (!has_else && count == 3u32) || (has_else && count == 4u32) {
                    roots.push(node(parsed, child(parsed, item, 1u32)))
                }
                bodies.push(child(parsed, item, count - 1u32))
                if has_else { bodies.push(child(parsed, item, count - 2u32)) }
                continue
            }
            for position in item.children.begin..item.children.end {
                let nested = parsed.children[position as usize]
                bodies.push(nested)
            }
        }
        let (uses, enum_uses) = try collect_application_roots(sources, mut declarations, mounts, libraries, mut registry, mut applications, owner, take roots)
        declarations[owner].product_applications = take uses
        declarations[owner].enum_applications = take enum_uses
    }
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let package_mounts = read mounts[sources[owner].package_index]
        for extension in declarations[owner].nominal_implementations.as_slice() {
            let item = node(parsed, extension.id)
            if item.kind.is(NodeKind.NegativeExtension) { continue }
            let offset = extension.offset + (interfaces.unsafe_extension(source.bytes.as_slice(), parsed, extension) as u32)
            let contract = node(parsed, child(parsed, item, offset + 1u32))
            if !contract.kind.is(NodeKind.TypeName) { continue }
            let present(NominalType.Interface(bound)) = try annotation_nominal(
                sources, declarations, package_mounts, libraries, owner, contract) else { continue }
            let methods = declarations[bound.module_index].interfaces.consuming_methods(bound.index)
            if methods.is_empty() { continue }
            let annotation = node(parsed, child(parsed, item, offset))
            let definition = source_file(sources, bound.module_index)
            var receiver_type: ProductId? = none
            let entries_ordered = interfaces.source_ordered(methods)
            for entries_position in 0usize..entries_ordered.len() {
                let method = entries_ordered[entries_position]
                let shape = try interfaces.method_shape(definition.bytes.as_slice(), definition.syntax, node(definition.syntax, method))
                let result = node(definition.syntax, shape.result)
                if !result.kind.is(NodeKind.TypeApply) || !shape.parameters.is_empty() ||
                    shape.type_binder.is_present() || shape.receiver_annotation.is_none() { continue }
                let resolved_receiver = if let present(existing) = receiver_type {
                    existing
                } else {
                    if annotation.kind.is(NodeKind.TypeSlice) { break }
                    if annotation.kind.is(NodeKind.TypeName) &&
                        read source.bytes[annotation.span.begin as usize..annotation.span.end as usize] == b"Never" { break }
                    if annotation.kind.is(NodeKind.TypeName),
                        let present(NominalType.Text) = try annotation_nominal(sources, declarations, package_mounts, libraries, owner, annotation) { break }
                    let Pointee.Product(resolved) = try product_pointee(
                        sources, declarations, package_mounts, libraries, owner, none, annotation) else { break }
                    receiver_type = present(resolved)
                    resolved
                }
                let base = node(definition.syntax, child(definition.syntax, result, 0u32))
                if let present(NominalType.Product(origin)) = try annotation_nominal(sources, declarations,
                    mounts[sources[bound.module_index].package_index], libraries, bound.module_index, base) {
                    let wrapper = read declarations[origin.module_index].products[origin.index]
                    if wrapper.parameters.len() != 1usize || wrapper.parameters[0usize].bound.is_present() ||
                        wrapper.copyable || wrapper.destructor.is_present() { continue }
                }
                let origin = try consuming_result_origin(sources, declarations, mounts, libraries, bound.module_index, shape)
                let receiver_arg = registry.store.identity_named(Pointee.Product(resolved_receiver))
                let _ = intern_product_application(sources, declarations, libraries, mut registry, mut applications, origin,
                    alloc.vec.from_array([receiver_arg]), result.span, 0usize)
            }
        }
    }
    while !applications.fields.is_empty() || !applications.enum_variants.is_empty() {
        while let present((id, depth)) = applications.fields.pop() {
            try resolve_application_fields(sources, mut declarations, mounts, libraries, mut registry, mut applications, id, depth)
        }
        while let present((id, depth)) = applications.enum_variants.pop() {
            try resolve_enum_application_variants(sources, mut declarations, mounts, libraries, mut registry, mut applications, id, depth)
        }
    }
    for owner in 0usize..applications.pending.len() {
        let pending = core.mem.replace(mut applications.pending[owner], List<ProductHeader>())
        for header in take pending {
            if let present(application) = header.application.as_view() {
                let id = ProductId(owner, declarations[owner].products.len())
                if application.arguments.len() >= 1usize {
                    let trailing_defaults = matches_trailing_defaults(sources, declarations, mounts, libraries, mut registry, application)
                    if application.arguments.len() == 1usize || trailing_defaults {
                        let unary_id = id
                        let _ = declarations[owner].unary_product_instances.insert(
                            (application.origin.index, application.arguments[0usize].key()), unary_id)
                    }
                }
                if application.arguments.len() == 2usize {
                    if let present(first) = registry.store.identity_pointee(application.arguments[0usize]),
                        let present(second) = registry.store.identity_pointee(application.arguments[1usize]) {
                        let bin_id = id
                        let _ = declarations[owner].binary_product_instances.insert(
                            binary_product_key(application.origin, first, second), bin_id)
                    }
                    if let nylon_types.TypeIdentity.Store(first_id) = application.arguments[0usize],
                        let nylon_types.TypeIdentity.Store(second_id) = application.arguments[1usize] {
                        let store_id = id
                        let _ = declarations[owner].binary_product_store_instances.insert(
                            (application.origin.index, first_id.index, second_id.index), store_id)
                    }
                }
            }
            declarations[owner].products.push(take header)
        }
        let enum_pending = core.mem.replace(mut applications.enum_pending[owner], List<Enumeration>())
        for item in take enum_pending {
            let eid = EnumId(owner, declarations[owner].enumerations.len())
            if let present(application) = item.application.as_view(), application.arguments.len() == 1usize {
                let _ = declarations[owner].unary_enum_instances.insert(
                    (application.origin.index, application.arguments[0usize].key()), eid)
            }
            declarations[owner].enumerations.push(take item)
        }
    }
    take applications
}

internal fn matches_trailing_defaults(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut registry: TypeRegistry, read application: ProductApplication): bool {
    let origin_params = read declarations[application.origin.module_index].products[application.origin.index].parameters
    let def_mounts = read mounts[sources[application.origin.module_index].package_index]
    for pi in 1usize..origin_params.len() {
        let present(def_node) = origin_params[pi].default_type else { return false }
        if pi < application.arguments.len() {
            var scope = super.super.types.type_registry.TypeScope.empty()
            for bi in 0usize..pi {
                if bi < application.arguments.len() {
                    scope.bind(origin_params[bi].name.as_slice(), application.arguments[bi].id())
                }
            }
            let success(def_tid) = capture super.super.types.type_registry.resolve_type(
                sources, declarations, def_mounts, libraries, mut registry, application.origin.module_index, scope, def_node) else {
                return false
            }
            let actual_tid = application.arguments[pi].id()
            if actual_tid.is_unknown() || def_tid.is_unknown() || actual_tid.index != def_tid.index {
                return false
            }
        }
    }
    true
}
