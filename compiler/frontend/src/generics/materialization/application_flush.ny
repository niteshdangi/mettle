import alloc.hash_map.Map
import alloc.vec.{ List, with_capacity }
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode }
import nylon_types.{ DataType, EnumId, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement }
import nylon_types.TypeIdentity
import nylon_types.TypeStore
import super.super.super.declaration.declaration_syntax.scalar_array_annotation
import super.super.super.interface_solving.interface_conformance.generic_extensions.{ register_generic_enum_implementations_for, register_generic_implementations_for }
import super.super.super.types.type_resolution.{ TypeBindings, TypeWork, resolve_concrete_type }
import super.super.super.types.layouts.{ LayoutWork, finish_product_layouts, product_application_fields }
import super.super.super.{ CheckError, CheckPhase, CheckReason, Declarations, Enumeration, InherentOwner, NominalType, ProductApplications, ProductHeader, ProductState, SourceModule, child, has_byte_tail, name, node, source_file, unsupported_reason }
import super.super.super.types.nominal_types.{ annotation_nominal }
import super.super.super.types.type_registry.{ TypeRegistry, pointer_identity }
import super.super.applications.{ collect_application_roots, collect_implementation_roots, intern_enum_application, intern_product_application, resolve_application_fields, resolve_enum_application_variants }
import super.super.super.declaration.declaration_syntax.{ thin_pointer_access }
import super.super.super.declaration.declaration_signatures.{ register_product_destructor }
import super.super.generic_bodies.body_helpers.{ generic_type_argument }
import super.super.super.resolution.name_lookup.{ declared_module, implicit_module, imported_module, parent_scope }
import super.type_encoding.{ resolve_substituted_target_type }

internal fn materialize_implementation_types(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut registry: TypeRegistry, mut applications: ProductApplications, owner: usize, members: SyntaxNode): Unit throws CheckError {
    let source = source_file(sources, owner)
    var roots = List<SyntaxNode>()
    collect_implementation_roots(source.bytes.as_slice(), source.syntax, members, mut roots)
    let (uses, enum_uses) = try collect_application_roots(sources, mut declarations, mounts, libraries, mut registry, mut applications, owner, take roots)
    try flush_new_applications(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications)
    for entry in uses { let _ = declarations[owner].product_applications.insert(entry.key, entry.value) }
    for entry in enum_uses { let _ = declarations[owner].enum_applications.insert(entry.key, entry.value) }
}

pub parent fn flush_new_applications(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, mut applications: ProductApplications): Unit throws CheckError {
    while !applications.fields.is_empty() || !applications.enum_variants.is_empty() {
        while let present((id, depth)) = applications.fields.pop() {
            try resolve_application_fields(sources, mut declarations, mounts, libraries, mut registry, mut applications, id, depth)
        }
        while let present((id, depth)) = applications.enum_variants.pop() {
            try resolve_enum_application_variants(sources, mut declarations, mounts, libraries, mut registry, mut applications, id, depth)
        }
    }
    var work = List<LayoutWork>()
    var destructors = List<ProductId>()
    var new_products = List<ProductId>()
    var new_enums = List<EnumId>()
    for owner in 0usize..applications.pending.len() {
        let pending = core.mem.replace(mut applications.pending[owner], List<ProductHeader>())
        let parsed = read source_file(sources, owner).syntax
        for header in take pending {
            let id = ProductId(owner, declarations[owner].products.len())
            var h = take header
            let fields = if h.application.is_present() {
                product_application_fields(mut h)
            } else {
                core.mem.replace(mut h.tuple_fields, none).or_panic()
            }
            let copyable = h.copyable && !h.c_layout && h.regions.len() <= 1usize
            let readable = h.readable_storage()
            let span = node(parsed, h.declaration).span
            if let present(app) = h.application.as_view(), !app.arguments.is_empty() {
                let trailing_defaults = super.super.applications.matches_trailing_defaults(sources, declarations, mounts, libraries, mut registry, app)
                if app.arguments.len() == 1usize || trailing_defaults {
                    let unary_id = id
                    let _ = declarations[owner].unary_product_instances.insert(
                        (app.origin.index, app.arguments[0usize].key()), unary_id)
                }
                if app.arguments.len() == 2usize,
                    let nylon_types.TypeIdentity.Store(first_id) = app.arguments[0usize],
                    let nylon_types.TypeIdentity.Store(second_id) = app.arguments[1usize] {
                    let bin_id = id
                    let _ = declarations[owner].binary_product_store_instances.insert(
                        (app.origin.index, first_id.index, second_id.index), bin_id)
                }
            }
            if h.destructor.is_present() {
                let destructor_owner = id
                destructors.push(destructor_owner)
            }
            if h.application.is_present() {
                let registered_product = id
                new_products.push(registered_product)
            }
            declarations[owner].products.push(take h)
            layouts[owner].push(ProductState(take fields, none, false, copyable, readable, none))
            work.push(LayoutWork.StartProduct(id, span))
        }
    }
    for owner in 0usize..applications.enum_pending.len() {
        let pending = core.mem.replace(mut applications.enum_pending[owner], List<Enumeration>())
        let parsed = read source_file(sources, owner).syntax
        for item in take pending {
            let id = EnumId(owner, declarations[owner].enumerations.len())
            let span = node(parsed, item.declaration).span
            let has_p = item.has_payloads
            if let present(app) = item.application.as_view(), app.arguments.len() == 1usize {
                let enum_id = id
                let _ = declarations[owner].unary_enum_instances.insert(
                    (app.origin.index, app.arguments[0usize].key()), enum_id)
            }
            if item.application.is_present() {
                let registered_enum = id
                new_enums.push(registered_enum)
            }
            declarations[owner].enumerations.push(take item)
            if has_p { work.push(LayoutWork.StartEnum(id, span)) }
        }
    }
    if !work.is_empty() {
        var enum_entered = List<List<bool>>()
        for owner in 0usize..declarations.len() {
            var entered = List<bool>()
            for _ in 0usize..declarations[owner].enumerations.len() { entered.push(false) }
            enum_entered.push(take entered)
        }
        try finish_product_layouts(sources, mut declarations, mounts, libraries, mut registry.store, mut layouts, mut enum_entered, mut work)
    }
    registry.store.intern_native_views()
    for product in destructors.as_slice() {
        register_product_destructor(registry.store, source_file(sources, product.module_index).syntax, mut declarations, layouts, product)
    }
    for product in new_products.as_slice() {
        register_generic_implementations_for(registry.store, sources, mut declarations, layouts, mounts, libraries, product)
    }
    for enumeration in new_enums.as_slice() {
        register_generic_enum_implementations_for(registry.store, sources, mut declarations, layouts, mounts, libraries, enumeration)
    }
}

internal fn materialize_generic_apply_product(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, mut applications: ProductApplications,
    scope: usize, callee_id: NodeId, span: Span,
    read outer_env: Map<List<u8>, TypeIdentity>): Unit throws CheckError {
    let source = source_file(sources, scope)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let callee = node(parsed, callee_id)
    // A bare name (`Defaulted.Empty`) applies only declared defaults.
    let bare = callee.kind.is(NodeKind.Name)
    let path = if bare { callee } else { node(parsed, child(parsed, callee, 0u32)) }
    let actuals = if bare { callee } else { node(parsed, child(parsed, callee, 1u32)) }
    let module_mounts = read mounts[sources[scope].package_index]
    let target = if path.kind.is(NodeKind.Name) {
        let sp = try name(bytes, parsed, path)
        if let present(t) = declarations[scope].type_names.get(sp) { present(*t) }
        else if let present(imp) = declarations[scope].imports.get(sp) { imp.nominal }
        else { none }
    } else if path.kind.is(NodeKind.Field) {
        var comps = List<SyntaxNode>()
        var cur = path
        while cur.kind.is(NodeKind.Field) {
            comps.push(node(parsed, child(parsed, cur, 1u32)))
            cur = node(parsed, child(parsed, cur, 0u32))
        }
        comps.push(cur)
        comps.reverse()
        var m_scope = scope
        var rel = true
        for ci in 0usize..(comps.len() - 1usize) {
            let sp = try name(bytes, parsed, comps[ci])
            if ci == 0usize, let present(mount) = implicit_module(sources, declarations, scope, module_mounts, libraries, sp) {
                m_scope = mount
                rel = false
                continue
            }
            if rel && sp.as_slice() == b"super" { m_scope = try parent_scope(sources, m_scope, span); continue }
            rel = false
            let link = if let present(l) = declared_module(sources, m_scope, sp) { present(l) }
                else { imported_module(declarations, m_scope, sp) }
            let present(l) = link else { throw unsupported_reason(span, CheckReason.UnsupportedGenericApplicationTarget) }
            m_scope = l.index
        }
        let leaf = try name(bytes, parsed, comps[comps.len() - 1usize])
        if let present(t) = declarations[m_scope].type_names.get(leaf) { present(*t) }
        else if let present(imp) = declarations[m_scope].imports.get(leaf) { imp.nominal }
        else { none }
    } else {
        try annotation_nominal(sources, declarations, module_mounts, libraries, scope, path)
    }
    let (is_enum, prod_origin, enum_origin) = match target {
        present(NominalType.Product(origin)) => (false, present(origin), none),
        present(NominalType.Enumeration(origin)) => (true, none, present(origin)),
        _ => { throw unsupported_reason(span, CheckReason.UnsupportedGenericApplicationTarget) }
    }
    let param_count = if is_enum {
        let eo = enum_origin
        let e = eo.or_panic()
        declarations[e.module_index].enumerations[e.index].parameters.len()
    } else {
        let po = prod_origin
        let p = po.or_panic()
        declarations[p.module_index].products[p.index].parameters.len()
    }
    if param_count == 0usize {
        if is_enum {
            let eo = enum_origin
            let _ = declarations[scope].enum_applications.insert(callee.span.begin, eo.or_panic())
        } else {
            let po = prod_origin
            let _ = declarations[scope].product_applications.insert(callee.span.begin, po.or_panic())
        }
        return
    }
    let mode = if outer_env.is_empty() { TypeBindings.Empty } else { TypeBindings.Outer }
    var args = with_capacity<TypeIdentity>(param_count)
    var supplied_count = 0usize
    let first_actual = if bare { actuals.children.end } else { actuals.children.begin }
    for pos in first_actual..actuals.children.end {
        let raw = node(parsed, parsed.children[pos as usize])
        if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
        let actual = try generic_type_argument(parsed, parsed.children[pos as usize])
        let identity = if actual.kind.is(NodeKind.TypeOptional) {
            if outer_env.is_empty(), let present(tid) = declarations[scope].typed_annotations.get(actual.span.begin) {
                TypeIdentity.Store(*tid)
            } else {
                let pt = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                    mut applications, outer_env, TypeWork.Target(scope, actual, mode, 0usize, false))
                registry.store.identity_named(pt)
            }
        } else if actual.kind.is(NodeKind.TypePointer) {
            let acc = try thin_pointer_access(bytes, parsed, actual)
            let pt = node(parsed, child(parsed, actual, 0u32))
            if pt.kind.is(NodeKind.TypeSlice) {
                // `ptr<[T]>`: a byte-slice pointer for `[u8]`; other elements use the annotation's TypeStore id.
                let elem = node(parsed, child(parsed, pt, 0u32))
                let element = if let success(found) = capture resolve_concrete_type(sources, mut declarations, mounts, libraries,
                    mut registry, mut applications, outer_env, TypeWork.Target(scope, elem, mode, 0usize, false)) { present(found) } else { none }
                let byte_element = if let present(Pointee.Scalar(Scalar.U8)) = element { true } else { false }
                if byte_element {
                    TypeIdentity.Store(pointer_identity(sources, declarations, libraries, mut registry, acc, Pointee.Scalar(Scalar.U8)))
                } else if let present(tid) = declarations[scope].typed_annotations.get(actual.span.begin) {
                    TypeIdentity.Store(*tid)
                } else {
                    throw unsupported_reason(actual.span, CheckReason.UnsupportedGenericPointerArgument)
                }
            }
            else {
                let resolved_pt = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                    mut applications, outer_env, TypeWork.Target(scope, pt, mode, 0usize, false))
                TypeIdentity.Store(pointer_identity(sources, declarations, libraries, mut registry, acc, resolved_pt))
            }
        } else if actual.kind.is(NodeKind.TypeSlice) {
            let elem = node(parsed, child(parsed, actual, 0u32))
            let element = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                mut applications, outer_env, TypeWork.Target(scope, elem, mode, 0usize, false))
            if SliceElement.from_pointee(element).is_none() { throw unsupported_reason(actual.span, CheckReason.UnsupportedGenericSliceElement) }
            registry.store.identity_slice(element)
        } else if actual.kind.is(NodeKind.TypeArray) {
            if let success(arr) = capture scalar_array_annotation(bytes, parsed, actual) {
                registry.store.identity_named(Pointee.Array(arr))
            } else if let present(tid) = declarations[scope].typed_annotations.get(actual.span.begin) {
                TypeIdentity.Store(*tid)
            } else {
                let resolved = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                    mut applications, outer_env, TypeWork.Target(scope, actual, mode, 0usize, false))
                registry.store.identity_named(resolved)
            }
        } else if actual.kind.is(NodeKind.TypeApply) && declarations[scope].product_applications.contains_key(actual.span.begin) {
            let pid = *declarations[scope].product_applications.get(actual.span.begin).or_panic()
            registry.store.identity_named(Pointee.Product(pid))
        } else if actual.kind.is(NodeKind.TypeApply) && declarations[scope].enum_applications.contains_key(actual.span.begin) {
            let eid = *declarations[scope].enum_applications.get(actual.span.begin).or_panic()
            registry.store.identity_named(Pointee.Enumeration(eid))
        } else if actual.kind.is(NodeKind.TypeErased) {
            if let present(shape) = super.super.super.types.nominal_types.erased_view(declarations, parsed, scope, actual) {
                registry.store.identity_erased(shape)
            } else { TypeIdentity.unknown() }
        } else if actual.kind.is(NodeKind.TypeName) && actual.children.end - actual.children.begin == 1u32,
            let success(aname) = take capture name(bytes, parsed, node(parsed, child(parsed, actual, 0u32))),
            let present(found_id) = outer_env.get(aname) {
            *found_id
        } else if actual.kind.is(NodeKind.TypeName),
            let success(present(NominalType.Text)) = capture annotation_nominal(sources, declarations, module_mounts, libraries, scope, actual) {
            registry.store.identity_text()
        } else if actual.kind.is(NodeKind.TypeName),
            let success(aname) = take capture name(bytes, parsed, actual),
            let present(found_id) = outer_env.get(aname) {
            *found_id
        } else {
            let resolved_pt = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
                mut applications, outer_env, TypeWork.Target(scope, actual, mode, 0usize, false))
            registry.store.identity_named(resolved_pt)
        }
        args.push(identity)
        supplied_count += 1usize
    }
    var env = Map<List<u8>, TypeIdentity>()
    for i in 0usize..supplied_count {
        let v = args[i]
        let pname = if is_enum {
            let eo = enum_origin
            let e = eo.or_panic()
            declarations[e.module_index].enumerations[e.index].parameters[i].name.as_slice().to_vec()
        } else {
            let po = prod_origin
            let p = po.or_panic()
            declarations[p.module_index].products[p.index].parameters[i].name.as_slice().to_vec()
        }
        let _ = env.insert(pname, v)
    }
    for i in supplied_count..param_count {
        let (def_mod, def_ty_opt, pname) = if is_enum {
            let eo = enum_origin
            let e = eo.or_panic()
            let p = read declarations[e.module_index].enumerations[e.index].parameters[i]
            (e.module_index, p.default_type, p.name.as_slice().to_vec())
        } else {
            let po = prod_origin
            let p = po.or_panic()
            let pr = read declarations[p.module_index].products[p.index].parameters[i]
            (p.module_index, pr.default_type, pr.name.as_slice().to_vec())
        }
        let present(def_ty) = def_ty_opt else {
            throw CheckError(CheckPhase.Type, actuals.span, "missing generic type argument")
        }
        let resolved = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry,
            mut applications, env, TypeWork.Target(def_mod, def_ty, TypeBindings.Outer, 0usize, false))
        let id_val = registry.store.identity_named(resolved)
        let id_copy = id_val
        let _ = env.insert(pname, id_val)
        args.push(id_copy)
    }
    if is_enum {
        let eo = enum_origin
        let origin = eo.or_panic()
        let id = intern_enum_application(sources, declarations, libraries, mut registry, mut applications, origin, take args, span, 0usize)
        try flush_new_applications(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications)
        if let present(app) = declarations[id.module_index].enumerations[id.index].application.as_view() {
            for i in 0usize..supplied_count {
                if i < declarations[origin.module_index].enumerations[origin.index].parameters.len() && i < app.arguments.len(),
                    let present(bounds) = declarations[origin.module_index].enumerations[origin.index].parameters[i].bound {
                    try super.super.obligations.require_nominal_argument_bounds(registry.store, sources, declarations, mounts, libraries,
                        origin.module_index, bounds, app.arguments[i], callee.span)
                }
            }
        }
        let _ = declarations[scope].enum_applications.insert(callee.span.begin, id)
        return
    }
    let po = prod_origin
    let origin = po.or_panic()
    let id = intern_product_application(sources, declarations, libraries, mut registry, mut applications, origin, take args, span, 0usize)
    try flush_new_applications(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications)
    register_generic_implementations_for(registry.store, sources, mut declarations, layouts, mounts, libraries, id)
    if let present(app) = declarations[id.module_index].products[id.index].application.as_view() {
        for i in 0usize..supplied_count {
            if i < declarations[origin.module_index].products[origin.index].parameters.len() && i < app.arguments.len(),
                let present(bounds) = declarations[origin.module_index].products[origin.index].parameters[i].bound {
                try super.super.obligations.require_nominal_argument_bounds(registry.store, sources, declarations, mounts, libraries,
                    origin.module_index, bounds, app.arguments[i], callee.span)
            }
        }
    }
    let _ = declarations[scope].product_applications.insert(callee.span.begin, id)
}

pub parent fn identity_to_data(mut store: nylon_types.TypeStore, identity: TypeIdentity, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read access: [u8], span: Span): DataType throws CheckError {
    if identity.is_unknown() {
        throw unsupported_reason(span, CheckReason.UnsupportedGenericIdentity)
    }
    if store.identity_is_text(identity) {
        return if read access == b"mut" { store.mutable_bytes(SliceBacking.Anonymous) } else { store.text_data(SliceBacking.Anonymous) }
    }
    if let present(shape) = store.identity_erased_shape(identity) {
        return store.erased_data(shape)
    }
    if let present(pt) = store.identity_slice_element(identity) {
        let slice_tid = identity.id()
        if read access == b"mut" {
            if let Pointee.Scalar(Scalar.U8) = pt {
                return store.mutable_bytes(SliceBacking.Anonymous)
            }
            return DataType.Store(store.view_type(slice_tid, nylon_types.store.records.ParameterMode.Mut))
        }
        if let present(se) = SliceElement.from_pointee(pt) {
            return store.backing_view(SliceBacking.Anonymous, se)
        }
        return DataType.Store(store.view_type(slice_tid, nylon_types.store.records.ParameterMode.Read))
    }
    if let present(cp) = store.identity_optional_payload(identity) {
        return store.optional_data(cp)
    }
    if let present(pt) = store.identity_pointee(identity) {
        return match pt {
            Pointee.Scalar(s) => {
                if read access == b"read" && s.has_scalar_storage() { store.place(Pointee.Scalar(s), PointerAccess.Read) }
                else if read access == b"mut" && s.has_scalar_storage() { store.place(Pointee.Scalar(s), PointerAccess.Mut) }
                else { DataType.from_scalar(s) }
            },
            Pointee.Product(p) => {
                if has_byte_tail(store, layouts[p.module_index][p.index]) { store.read_byte_product(p) }
                else if read access == b"read" { store.place(Pointee.Product(p), PointerAccess.Read) }
                else if read access == b"mut" { store.place(Pointee.Product(p), PointerAccess.Mut) }
                else { store.product_data(p) }
            },
            Pointee.Enumeration(e) =>
                if read access == b"read" && !declarations[e.module_index].enumerations[e.index].copyable { store.place(Pointee.Enumeration(e), PointerAccess.Read) }
                else { store.enumeration_data(e) },
            other => store.pointee_value_type(other)
        }
    }
    DataType.Store(identity.id())
}

// The region named by a single region argument, as in `P<region r>`.
pub parent fn single_region_argument(read parsed: Parsed, annotation: SyntaxNode): SyntaxNode? {
    if !annotation.kind.is(NodeKind.TypeApply) { return none }
    let arguments = node(parsed, child(parsed, annotation, 1u32))
    if arguments.children.end - arguments.children.begin != 1u32 { return none }
    let actual = node(parsed, child(parsed, arguments, 0u32))
    if !actual.kind.is(NodeKind.TypeRegionArgument) || actual.children.end - actual.children.begin != 1u32 { return none }
    present(node(parsed, child(parsed, actual, 0u32)))
}

// Whether `origin` names the member's own region binder or a region parameter of its extension.
pub parent fn member_binds_region(read bytes: [u8], read parsed: Parsed, extension: NodeId, member_binder: NodeId?,
    origin: SyntaxNode): bool throws CheckError {
    if !origin.kind.is(NodeKind.Name) { return false }
    let spelling = read bytes[origin.span.begin as usize..origin.span.end as usize]
    if spelling == b"static" || spelling == b"self" { return false }
    if let present(binder) = member_binder {
        if (try name(bytes, parsed, node(parsed, binder))).as_slice() == spelling { return true }
    }
    let ext_node = node(parsed, extension)
    for ci in ext_node.children.begin..ext_node.children.end {
        let ch = node(parsed, parsed.children[ci as usize])
        if !ch.kind.is(NodeKind.GenericParameters) { continue }
        for gi in ch.children.begin..ch.children.end {
            let param = node(parsed, parsed.children[gi as usize])
            let present(token) = param.operation else { continue }
            let marker = parsed.tokens[token as usize].span
            if read bytes[marker.begin as usize..marker.end as usize] != b"region" || param.children.end == param.children.begin { continue }
            if (try name(bytes, parsed, node(parsed, child(parsed, param, 0u32)))).as_slice() == spelling { return true }
        }
    }
    false
}

pub parent fn resolve_substituted_type(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, mut applications: ProductApplications,
    owner: usize, product: ProductId, read substitutions: Map<List<u8>, TypeIdentity>,
    annotation: SyntaxNode, read access: [u8], is_result: bool): DataType throws CheckError {
    try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry,
        mut applications, owner, InherentOwner.Product(product), substitutions, annotation, access, is_result)
}
