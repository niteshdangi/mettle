import alloc.hash_map.Map
import alloc.vec.{ List, with_capacity }
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ EnumId, Pointee, PointerAccess, ProductId, TypeId }
import nylon_types.TypeIdentity
import super.super.super.interface_solving.interface_conformance.generic_extensions.{ register_generic_implementations_for }
import super.super.super.types.type_resolution.{ TypeBindings, TypeWork, intern_tuple, resolve_concrete_type, tuple_component_to_type_id }
import super.super.super.types.layouts.{ LayoutWork, finish_product_layouts }
import super.super.super.{ CheckError, CheckReason, Declarations, Enumeration, FunctionId, GenericArgument, InherentOwner, ProductApplications, ProductState, SourceModule, ValueType, child, name, node, source_file, unsupported_reason }
import super.super.super.types.type_registry.{ TypeRegistry, pointer_identity }
import super.super.applications.{ intern_enum_application, intern_product_application }
import super.super.super.declaration.declaration_syntax.{ thin_pointer_access }
import super.application_flush.{ flush_new_applications, materialize_generic_apply_product }

fn copy_member_sub_key(read subs: Map<List<u8>, TypeIdentity>, mut out: Map<List<u8>, TypeIdentity>, read key: [u8]) {
    if !out.contains_key(key.to_vec()) {
        if let present(found) = subs.get(key.to_vec()) {
            let v = *found
            let _ = out.insert(key.to_vec(), v)
        }
    }
}

internal fn prematerialize_specialized_body_types(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, mut applications: ProductApplications,
    id: FunctionId, read type_arguments: [GenericArgument]): bool {
    let owner = id.module_index
    let body_id = declarations[owner].functions[id.index].body
    let origin = declarations[owner].parameter_owners[id.index]
    var outer_env = Map<List<u8>, TypeIdentity>()
    if origin < declarations[owner].function_headers.len() {
        if let present(mr) = declarations[owner].function_headers[origin].method_receiver {
            if let InherentOwner.Product(prod) = mr.owner {
                if let present(app) = declarations[prod.module_index].products[prod.index].application.as_view() {
                    let template = read declarations[app.origin.module_index].products[app.origin.index]
                    for pi in 0usize..template.parameters.len() {
                        if pi < app.arguments.len() {
                            let v = app.arguments[pi]
                            let _ = outer_env.insert(template.parameters[pi].name.as_slice().to_vec(), v)
                        }
                    }
                }
            }
        }
        if let present(sig) = declarations[owner].function_headers[origin].generics.as_view() {
            for pi in 0usize..sig.names.len() {
                if pi < type_arguments.len() {
                    if let present(ti) = type_arguments[pi].find_identity(registry.store) {
                        let _ = outer_env.insert(sig.names[pi].as_slice().to_vec(), ti)
                    }
                }
            }
        }
    }
    if let present(subs) = declarations[owner].member_substitutions.get(id.index) {
        if origin < declarations[owner].function_headers.len() {
            if let present(sig) = declarations[owner].function_headers[origin].generics.as_view() {
                for pi in 0usize..sig.names.len() {
                    copy_member_sub_key(subs, mut outer_env, sig.names[pi].as_slice())
                }
            }
        }
        copy_member_sub_key(subs, mut outer_env, b"Self")
        copy_member_sub_key(subs, mut outer_env, b"T")
        copy_member_sub_key(subs, mut outer_env, b"U")
        copy_member_sub_key(subs, mut outer_env, b"K")
        copy_member_sub_key(subs, mut outer_env, b"V")
        copy_member_sub_key(subs, mut outer_env, b"A")
        copy_member_sub_key(subs, mut outer_env, b"B")
        copy_member_sub_key(subs, mut outer_env, b"F")
        copy_member_sub_key(subs, mut outer_env, b"I")
        copy_member_sub_key(subs, mut outer_env, b"E")
        copy_member_sub_key(subs, mut outer_env, b"R")
        copy_member_sub_key(subs, mut outer_env, b"Q")
        copy_member_sub_key(subs, mut outer_env, b"H")
        copy_member_sub_key(subs, mut outer_env, b"P")
        copy_member_sub_key(subs, mut outer_env, b"S")
    }
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var stack = List<(NodeId, bool)>()
    stack.push((body_id, false))
    var changed = false
    while !stack.is_empty() {
        let (nid, visited) = stack.pop().or_panic()
        let n = node(parsed, nid)
        if !visited {
            stack.push((nid, true))
            var ci = n.children.end
            while ci > n.children.begin {
                ci -= 1u32
                stack.push((parsed.children[ci as usize], false))
            }
            continue
        }
        if n.kind.is(NodeKind.TypeApply) || n.kind.is(NodeKind.GenericApply) {
            if let success(_) = capture materialize_generic_apply_product(sources, mut declarations, mut layouts, mounts,
                libraries, mut registry, mut applications, owner, nid, n.span, outer_env) {
                changed = true
            }
        } else if n.kind.is(NodeKind.TypePointer) && n.children.end > n.children.begin {
            if let success(acc) = capture thin_pointer_access(bytes, parsed, n) {
                let inner = node(parsed, child(parsed, n, 0u32))
                var inner_pt: Pointee? = none
                if inner.kind.is(NodeKind.TypeApply) {
                    if let present(pid) = declarations[owner].product_applications.get(inner.span.begin) {
                        inner_pt = present(Pointee.Product(*pid))
                    } else if let present(eid) = declarations[owner].enum_applications.get(inner.span.begin) {
                        inner_pt = present(Pointee.Enumeration(*eid))
                    }
                } else if inner.kind.is(NodeKind.TypeName) && inner.children.end - inner.children.begin == 1u32 {
                    if let success(nm) = take capture name(bytes, parsed, node(parsed, child(parsed, inner, 0u32))) {
                        if let present(ti) = outer_env.get(nm) {
                            if !ti.is_unknown() {
                                if let present(pt) = registry.store.identity_pointee(*ti) { inner_pt = present(pt) }
                                else { inner_pt = present(Pointee.Store(ti.id())) }
                            }
                        }
                    }
                }
                if inner_pt.is_none() {
                    let mode = if outer_env.is_empty() { TypeBindings.Empty } else { TypeBindings.Outer }
                    if let success(pt) = capture resolve_concrete_type(sources, mut declarations, mounts, libraries,
                        mut registry, mut applications, outer_env, TypeWork.Target(owner, inner, mode, 0usize, false)) {
                        inner_pt = present(pt)
                    }
                }
                if let present(pt) = inner_pt {
                    let ptr_tid = pointer_identity(sources, declarations, libraries, mut registry, acc, pt)
                    let _ = pointer_identity(sources, declarations, libraries, mut registry, PointerAccess.Mut, Pointee.Store(ptr_tid))
                    let _ = pointer_identity(sources, declarations, libraries, mut registry, PointerAccess.Read, Pointee.Store(ptr_tid))
                }
            }
        }
    }
    changed
}

internal fn materialize_unary_default(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, mut applications: ProductApplications,
    origin: ProductId, supplied: GenericArgument?, span: Span, scope: usize): Unit throws CheckError {
    let param_count = declarations[origin.module_index].products[origin.index].parameters.len()
    var args = with_capacity<TypeIdentity>(param_count)
    var env = Map<List<u8>, TypeIdentity>()
    if let present(argument) = supplied {
        let present(first) = argument.identity(mut registry.store) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericTypeArgument) }
        let first_copy = first
        args.push(first)
        let first_name = declarations[origin.module_index].products[origin.index].parameters[0usize].name.as_slice().to_vec()
        let _ = env.insert(take first_name, first_copy)
    }
    let start = args.len()
    for i in start..param_count {
        let present(def_ty) = declarations[origin.module_index].products[origin.index].parameters[i].default_type else {
            throw unsupported_reason(span, CheckReason.MissingGenericDefaultArgument)
        }
        let resolved = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry, mut applications,
            env, TypeWork.Target(origin.module_index, def_ty, TypeBindings.Outer, 0usize, false))
        let id_val = registry.store.identity_named(resolved)
        let id_copy = id_val
        let pname = declarations[origin.module_index].products[origin.index].parameters[i].name.as_slice().to_vec()
        let _ = env.insert(take pname, id_val)
        args.push(id_copy)
    }
    let id = intern_product_application(sources, declarations, libraries, mut registry, mut applications, origin, take args, span, 0usize)
    try flush_new_applications(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications)
    register_generic_implementations_for(registry.store, sources, mut declarations, layouts, mounts, libraries, id)
    if let present(argument) = supplied {
        let _ = declarations[origin.module_index].unary_product_instances.insert((origin.index, argument.key()), id)
    } else {
        let _ = declarations[scope].product_applications.insert(span.begin, id)
    }
}

internal fn materialize_multi_generic(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, mut applications: ProductApplications,
    scope: usize, origin: ProductId, take args: List<TypeIdentity>, span: Span): Unit throws CheckError {
    var full = take args
    let param_count = declarations[origin.module_index].products[origin.index].parameters.len()
    if full.len() < param_count {
        // Complete trailing defaulted parameters (`Map<K, V>` means `Map<K, V, Global, DefaultHashBuilder>`).
        var env = Map<List<u8>, TypeIdentity>()
        for i in 0usize..full.len() {
            let given = full[i]
            let _ = env.insert(declarations[origin.module_index].products[origin.index].parameters[i].name.as_slice().to_vec(), given)
        }
        for i in full.len()..param_count {
            let present(def_ty) = declarations[origin.module_index].products[origin.index].parameters[i].default_type else {
                throw unsupported_reason(span, CheckReason.MissingGenericDefaultArgument)
            }
            let resolved = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry, mut applications,
                env, TypeWork.Target(origin.module_index, def_ty, TypeBindings.Outer, 0usize, false))
            let id_val = registry.store.identity_named(resolved)
            let id_copy = id_val
            let _ = env.insert(declarations[origin.module_index].products[origin.index].parameters[i].name.as_slice().to_vec(), id_val)
            full.push(id_copy)
        }
    }
    let id = intern_product_application(sources, declarations, libraries, mut registry, mut applications, origin, take full, span, 0usize)
    try flush_new_applications(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications)
    register_generic_implementations_for(registry.store, sources, mut declarations, layouts, mounts, libraries, id)
    let _ = scope
}

internal fn materialize_unary_enum_default(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, mut applications: ProductApplications,
    origin: EnumId, argument: GenericArgument, span: Span): Unit throws CheckError {
    let present(first) = argument.identity(mut registry.store) else { throw unsupported_reason(span, CheckReason.UnsupportedGenericTypeArgument) }
    var names = List<List<u8>>()
    var defaults = List<SyntaxNode?>()
    for parameter in declarations[origin.module_index].enumerations[origin.index].parameters.as_slice() {
        names.push(parameter.name.as_slice().to_vec())
        defaults.push(parameter.default_type)
    }
    let first_copy = first
    var args = alloc.vec.from_array([first])
    var env = Map<List<u8>, TypeIdentity>()
    let _ = env.insert(names[0usize].as_slice().to_vec(), first_copy)
    for index in 1usize..names.len() {
        let present(default_type) = defaults[index] else { throw unsupported_reason(span, CheckReason.MissingGenericDefaultArgument) }
        let pointee = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry, mut applications,
            env, TypeWork.Target(origin.module_index, default_type, TypeBindings.Outer, 0usize, false))
        let identity = registry.store.identity_named(pointee)
        let name = names[index].as_slice().to_vec()
        let stored = identity
        let _ = env.insert(take name, stored)
        args.push(identity)
    }
    let _ = intern_enum_application(sources, declarations, libraries, mut registry, mut applications, origin, take args, span, 0usize)
    try flush_new_applications(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications)
}

internal fn materialize_multi_generic_enum(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, mut applications: ProductApplications,
    scope: usize, origin: EnumId, take args: List<TypeIdentity>, span: Span): Unit throws CheckError {
    var full = take args
    let param_count = declarations[origin.module_index].enumerations[origin.index].parameters.len()
    if full.len() < param_count {
        var env = Map<List<u8>, TypeIdentity>()
        for i in 0usize..full.len() {
            let given = full[i]
            let _ = env.insert(declarations[origin.module_index].enumerations[origin.index].parameters[i].name.as_slice().to_vec(), given)
        }
        for i in full.len()..param_count {
            let present(def_ty) = declarations[origin.module_index].enumerations[origin.index].parameters[i].default_type else {
                throw unsupported_reason(span, CheckReason.MissingGenericDefaultArgument)
            }
            let resolved = try resolve_concrete_type(sources, mut declarations, mounts, libraries, mut registry, mut applications,
                env, TypeWork.Target(origin.module_index, def_ty, TypeBindings.Outer, 0usize, false))
            let id_val = registry.store.identity_named(resolved)
            let id_copy = id_val
            let _ = env.insert(declarations[origin.module_index].enumerations[origin.index].parameters[i].name.as_slice().to_vec(), id_val)
            full.push(id_copy)
        }
    }
    let _ = intern_enum_application(sources, declarations, libraries, mut registry, mut applications, origin, take full, span, 0usize)
    try flush_new_applications(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications)
    let _ = scope
}

internal fn materialize_tuple_expr(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, mut applications: ProductApplications,
    owner: usize, tuple_id: NodeId, read components: [ValueType], span: Span): Unit throws CheckError {
    let parsed = read source_file(sources, owner).syntax
    let tuple = node(parsed, tuple_id)
    var ids = with_capacity<TypeId>(components.len())
    for c in components { ids.push(try tuple_component_to_type_id(mut registry.store, c, span)) }
    let id = try intern_tuple(sources, declarations, libraries, mut registry, mut applications, parsed, owner, tuple, ids.as_slice(), present(tuple_id))
    if !applications.pending[owner].is_empty() {
        var header = applications.pending[owner].pop().or_panic()
        let copyable = header.copyable
        let fields = core.mem.replace(mut header.tuple_fields, none).or_panic()
        declarations[owner].products.push(take header)
        layouts[owner].push(ProductState(take fields, none, false, copyable, true, none))
        var work = alloc.vec.from_array([LayoutWork.StartProduct(id, span)])
        var enum_entered = List<List<bool>>()
        try finish_product_layouts(sources, mut declarations, mounts, libraries, mut registry.store, mut layouts, mut enum_entered, mut work)
    }
    let _ = declarations[owner].product_applications.insert(span.begin, id)
}

internal fn materialize_tuple(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, mut applications: ProductApplications,
    owner: usize, annotation: NodeId, read components: [ValueType]): Unit throws CheckError {
    let parsed = read source_file(sources, owner).syntax
    let tuple = node(parsed, annotation)
    var ids = with_capacity<TypeId>(components.len())
    for c in components { ids.push(try tuple_component_to_type_id(mut registry.store, c, tuple.span)) }
    let id = try intern_tuple(sources, declarations, libraries, mut registry, mut applications, parsed, owner, tuple, ids.as_slice(), present(annotation))
    if !applications.pending[owner].is_empty() {
        var header = applications.pending[owner].pop().or_panic()
        let copyable = header.copyable
        let fields = core.mem.replace(mut header.tuple_fields, none).or_panic()
        declarations[owner].products.push(take header)
        layouts[owner].push(ProductState(take fields, none, false, copyable, true, none))
        var work = alloc.vec.from_array([LayoutWork.StartProduct(id, tuple.span)])
        var enum_entered = List<List<bool>>()
        try finish_product_layouts(sources, mut declarations, mounts, libraries, mut registry.store, mut layouts, mut enum_entered, mut work)
    }
}
