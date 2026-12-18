import alloc.hash_map.Map;
import alloc.vec.{ List, with_capacity };
import alloc.vec_deque.Deque;
import core.iter.Iterator;
import nylon_foundation.Span;
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode };
import nylon_types.{ DataType, EnumId, FieldType, InlineHint, OutcomeType, Pointee, PointerAccess, ProductId, Scalar, SliceBacking, SliceElement, TypeId };
import nylon_types.store.records.AggregateKind;
import nylon_types.TypeIdentity;
import nylon_types.TypeStore;
import super.super.declaration.declaration_syntax.scalar_array_annotation;
import super.super.interface_solving.interface_conformance.register_generic_implementations_for;
import super.super.types.type_resolution.{ TypeBindings, TypeWork, copy_payload_copyable_resolved, copy_payload_from_pointee, intern_tuple, resolve_concrete_type, store_type_copyable_resolved, tuple_component_to_type_id };
import super.super.types.layouts.{ LayoutWork, finish_product_layouts, product_application_fields };
import super.super.interface_solving.interfaces;
import super.super.{ ActiveItem, BinaryProductDemand, CheckError, CheckPhase, ConstParameter, Declarations, DefaultArguments, DefinitionWork, Enumeration, Function,
    FunctionDeclaration, FunctionHeader, FunctionId, GenericArgument, GenericBounds, GenericSignature, GenericType, InherentOwner, ModuleVisibility, NominalType, ProductApplications, ProductField, ProductHeader,
    ProductParameter, ProductState, SourceModule, ValueType, child, has_byte_tail, name, node, primitive_scalar, source_file,
    unsupported };
import super.super.types.nominal_types.{ annotation_nominal, canonical_format_message, signature_type };
import super.super.types.type_registry.{ TypeRegistry, pointer_identity, register_tuple_product };
import super.applications.{ binary_product_key, collect_application_roots, collect_implementation_roots, intern_enum_application,
    intern_product_application, ref_cell_header, resolve_application_fields, resolve_application_projection,
    resolve_enum_application_variants };
import super.super.declaration.declaration_syntax.{ constructor_header, contains_generic_parameter, parameter_annotation, parameter_default, signature_header, thin_pointer_access };
import super.super.declaration.declaration_signatures.register_product_destructor;
import super.generic_bodies.generic_type_argument;
import super.super.resolution.name_lookup.{ declared_module, implicit_module, imported_module, parent_scope };
import super.super.resolution.intrinsics.operator_span;

internal fn materialize_binary_product(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, mut applications: ProductApplications, request: BinaryProductDemand): Unit throws CheckError {
    let origin = request.origin
    let owner = origin.module_index
    let first = Pointee.Product(request.first)
    let second = Pointee.Product(request.second)
    let key = binary_product_key(origin, first, second)
    let arguments = alloc.vec.from_array([registry.store.identity_named(first), registry.store.identity_named(second)])
    let id = intern_product_application(sources, declarations, libraries, mut registry, mut applications, origin, take arguments, request.span, 0usize)
    try flush_new_applications(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications)
    let bin_id = id
    let _ = declarations[owner].binary_product_instances.insert(take key, bin_id)
    let store_key: (usize, u32, u32)? = if let present(app) = declarations[owner].products[id.index].application.as_view(), app.arguments.len() == 2usize,
        let nylon_types.TypeIdentity.Store(first_id) = app.arguments[0usize],
        let nylon_types.TypeIdentity.Store(second_id) = app.arguments[1usize] {
        present((app.origin.index, first_id.index, second_id.index))
    } else { none }
    if let present(sk) = store_key {
        let store_id = id
        let _ = declarations[owner].binary_product_store_instances.insert(sk, store_id)
    }
}

internal fn materialize_ref_cell(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, owner: usize, payload: Pointee, span: Span): Unit throws CheckError {
    var header = ref_cell_header(mut registry.store, sources, owner, payload)
    let fields = core.mem.replace(mut header.tuple_fields, none).or_panic()
    let id = ProductId(owner, declarations[owner].products.len())
    register_tuple_product(sources, declarations, libraries, mut registry, id, fields.as_slice())
    declarations[owner].products.push(take header)
    layouts[owner].push(ProductState(take fields, none, false, false, true, none))
    var work = alloc.vec.from_array([LayoutWork.StartProduct(id, span)])
    var enum_entered = List<List<bool>>()
    try finish_product_layouts(sources, mut declarations, mounts, libraries, mut registry.store, mut layouts, mut enum_entered, mut work)
    let key = payload.identity_key()
    let _ = declarations[owner].ref_cells.insert(take key, id)
}

fn data_type_is_copy_env(read store: nylon_types.TypeStore, read declarations: List<Declarations>, dt: DataType): bool {
    store_type_copyable_resolved(declarations, store, dt.id())
}

fn append_decimal(mut buf: List<u8>, value: usize) {
    if value == 0usize { buf.push(48u8); return }
    var digits = List<u8>()
    var n = value
    while n > 0usize {
        digits.push((48usize + (n % 10usize)) as u8)
        n = n / 10usize
    }
    var i = digits.len()
    while i > 0usize {
        i -= 1usize
        let digit = digits[i]
        buf.push(digit)
    }
}

internal fn materialize_closure_env(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry,
    owner: usize, expr_node: NodeId, read capture_types: [DataType], span: Span): (ProductId, bool) throws CheckError {
    let parsed = read source_file(sources, owner).syntax
    var fields = with_capacity<ProductField>(capture_types.len())
    var copyable = true
    for dt in capture_types {
        if !data_type_is_copy_env(registry.store, declarations, dt) { copyable = false }
        fields.push(ProductField(List<u8>(), FieldType.Store(dt.id()), 0u64, false, expr_node))
    }
    let id = ProductId(owner, declarations[owner].products.len())
    var env_name = b"__closure_env_".to_vec()
    append_decimal(mut env_name, owner)
    env_name.push(95u8)
    append_decimal(mut env_name, id.index)
    let ty = registry.store.declare_product(env_name.as_slice().to_vec(), copyable)
    registry.store.register_native_product(id, { let copied0 = ty; copied0 }, false)
    let _ = registry.products.insert((id.module_index, id.index), ty)
    let header = ProductHeader(expr_node, take env_name, node(parsed, expr_node),
        Map<List<u8>, usize>(), List<ProductParameter>(), none, none, false, copyable,
        ModuleVisibility.Private, none, none, 0u8)
    declarations[owner].products.push(take header)
    layouts[owner].push(ProductState(take fields, none, false, copyable, true, none))
    var work = alloc.vec.from_array([LayoutWork.StartProduct(id, span)])
    var enum_entered = List<List<bool>>()
    try finish_product_layouts(sources, mut declarations, mounts, libraries, mut registry.store, mut layouts, mut enum_entered, mut work)
    (id, copyable)
}

internal fn materialize_escaping_closure(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, declaration: FunctionDeclaration, literal: NodeId,
    read arguments: List<GenericArgument>, read captures: List<super.super.ClosureCaptureSpec>, read names: List<List<u8>>,
    read types: List<DataType>, result: DataType, taking: bool, span: Span): FunctionId throws CheckError {
    let owner = declaration.module_index
    let source = source_file(sources, owner)
    let literal_node = node(source.syntax, literal)
    let root = child(source.syntax, literal_node, literal_node.children.end - literal_node.children.begin - 1u32)
    var field_types = List<DataType>()
    for ci in 0usize..captures.len() { field_types.push(captures[ci].ty) }
    let (env, copyable) = take try materialize_closure_env(sources, mut declarations, mut layouts, mounts, libraries,
        mut registry, owner, literal, field_types.as_slice(), span)
    let key = super.specialization.escaping_closure_key(declaration.index, arguments.as_slice())
    let index = declarations[owner].functions.len() + 0usize
    let parameter_owner = declarations[owner].parameters.len()
    declarations[owner].parameter_owners.push(parameter_owner)
    var bindings = Map<List<u8>, usize>()
    var inputs = List<DataType>()
    inputs.push(if taking || copyable { registry.store.product_data(ProductId(owner, env.index + 0usize)) }
        else { registry.store.place(Pointee.Product(ProductId(owner, env.index + 0usize)), PointerAccess.Mut) })
    var pi = 0usize
    for ty in types.as_slice() {
        if pi < names.len() { let _ = bindings.insert(names[pi].as_slice().to_vec(), pi + 1usize) }
        inputs.push(ty)
        pi += 1usize
    }
    declarations[owner].parameters.push(take bindings)
    declarations[owner].functions.push(Function(literal, root, result, take inputs, false, 0usize, InlineHint.Default,
        false, false, none, none, none, none, List<usize>()))
    let target = FunctionId(owner, index + 0usize)
    let _ = declarations[owner].closure_product_fns.insert(env.index + 0usize, FunctionId(owner, index + 0usize))
    let _ = declarations[owner].closure_fn_envs.insert(index + 0usize, ProductId(owner, env.index + 0usize))
    var saved = List<super.super.ClosureCaptureSpec>()
    for ci in 0usize..captures.len() {
        let captured = read captures[ci]
        saved.push(super.super.ClosureCaptureSpec(captured.name.as_slice().to_vec(), captured.ty, captured.writable))
    }
    let _ = declarations[owner].closure_fn_captures.insert(index + 0usize, (ProductId(owner, env.index + 0usize), take saved))
    let (ordinary, generic_names) = {
        let header = read declarations[owner].function_headers[declaration.index]
        let ordinary = if header.generics.is_none() { declarations[owner].definition_ids[declaration.index] } else { none }
        var names = List<List<u8>>()
        if let present(generic) = header.generics.as_view() {
            for name in generic.names.as_slice() { names.push(name.as_slice().to_vec()) }
        }
        (ordinary, take names)
    }
    if let present(function) = ordinary {
        let _ = declarations[owner].closure_envs.insert((function, literal.index), (ProductId(owner, env.index + 0usize), FunctionId(owner, index + 0usize)))
    }
    if !generic_names.is_empty() {
        let _ = declarations[owner].escaping_closures.insert(take key, (literal, ProductId(owner, env.index + 0usize), FunctionId(owner, index + 0usize)))
        var substitutions = Map<List<u8>, TypeIdentity>()
        for ai in 0usize..arguments.len() {
            if ai < generic_names.len(), let present(identity) = arguments[ai].find_identity(registry.store) {
                let _ = substitutions.insert(generic_names[ai].as_slice().to_vec(), identity)
            }
        }
        let _ = declarations[owner].member_substitutions.insert(index + 0usize, take substitutions)
    }
    target
}

fn meets_copy_bounds(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    owner: usize, binder: SyntaxNode, read substitutions: Map<List<u8>, TypeIdentity>): bool {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    for pos in binder.children.begin..binder.children.end {
        let parameter = node(parsed, parsed.children[pos as usize])
        if parameter.children.end - parameter.children.begin < 2u32 { continue }
        let identifier = node(parsed, child(parsed, parameter, 0u32))
        let present(argument) = substitutions.get(bytes[identifier.span.begin as usize..identifier.span.end as usize].to_vec()) else { continue }
        let copyable = if let present(cp) = store.identity_optional_payload(*argument) {
            copy_payload_copyable_resolved(declarations, store, cp)
        } else if let present(pt) = store.identity_pointee(*argument) {
            match pt {
                Pointee.Scalar(_) | Pointee.Array(_) => true,
                Pointee.Product(p) => declarations[p.module_index].products[p.index].copyable,
                Pointee.Enumeration(e) => declarations[e.module_index].enumerations[e.index].copyable,
                Pointee.Optional(cp) => copy_payload_copyable_resolved(declarations, store, cp),
                Pointee.Store(tid) => store_type_copyable_resolved(declarations, store, tid)
            }
        } else {
            let tid = (*argument).id()
            !tid.is_unknown() && store_type_copyable_resolved(declarations, store, tid)
        }
        if copyable { continue }
        for at in (parameter.children.begin + 1u32)..parameter.children.end {
            let bounds = node(parsed, parsed.children[at as usize])
            if !bounds.kind.is(NodeKind.Bounds) { continue }
            for slot in bounds.children.begin..bounds.children.end {
                let bound = node(parsed, parsed.children[slot as usize]).span
                if read bytes[bound.begin as usize..bound.end as usize] == b"Copy" { return false }
            }
        }
    }
    true
}

// Whether some extension makes an array or slice target implement `contract`: arrays and slices reach
// interfaces only through extensions such as `extend<T, const N: usize> [T; N] implements Iterable`.
fn array_target_implements(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, contract: interfaces.InterfaceId): bool {
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let module_mounts = read mounts[sources[owner].package_index]
        for generic in 0usize..2usize {
            let count = if generic == 0usize { declarations[owner].generic_extensions.len() } else { declarations[owner].nominal_implementations.len() }
            for at in 0usize..count {
                let extension = if generic == 0usize { declarations[owner].generic_extensions[at] } else { declarations[owner].nominal_implementations[at] }
                let item = node(parsed, extension.id)
                if !item.kind.is(NodeKind.Extension) { continue }
                let binder_slots = if generic == 0usize { 1u32 } else { 0u32 }
                let target_offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32) + binder_slots
                let total = item.children.end - item.children.begin
                if total < target_offset + 3u32 { continue }
                let target = node(parsed, child(parsed, item, target_offset))
                // A blanket extension (`extend<T: Clone> T implements ToOwned`) may reach arrays as well.
                var blanket = false
                if generic == 0usize && target.kind.is(NodeKind.TypeName) && target.children.end - target.children.begin == 1u32 {
                    let target_name = read bytes[target.span.begin as usize..target.span.end as usize]
                    let binder = node(parsed, child(parsed, item, target_offset - 1u32))
                    for gp in binder.children.begin..binder.children.end {
                        let parameter = node(parsed, parsed.children[gp as usize])
                        if parameter.children.end == parameter.children.begin { continue }
                        let identifier = node(parsed, child(parsed, parameter, 0u32))
                        if read bytes[identifier.span.begin as usize..identifier.span.end as usize] == target_name { blanket = true }
                    }
                }
                if !blanket && !target.kind.is(NodeKind.TypeArray) && !target.kind.is(NodeKind.TypeSlice) { continue }
                let implemented = node(parsed, child(parsed, item, target_offset + 1u32))
                let head = if implemented.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, implemented, 0u32)) } else { implemented }
                if !head.kind.is(NodeKind.TypeName) { continue }
                if let success(present(NominalType.Interface(found))) = capture annotation_nominal(sources, declarations,
                    module_mounts, libraries, owner, head),
                    found.module_index == contract.module_index && found.index == contract.index { return true }
            }
        }
    }
    false
}

// An array or slice argument meets an interface bound only through an array or slice extension, so
// `extend<I: Iterator + unsized, A: Allocator> Heap<I, A> implements Iterator` is no `next` for `Heap<[i32; 2]>`.
// Bounds on interfaces without methods (markers such as `Unpin`) are left to the other checks.
fn meets_array_interface_bounds(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    owner: usize, binder: SyntaxNode, read substitutions: Map<List<u8>, TypeIdentity>): bool {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let module_mounts = read mounts[sources[owner].package_index]
    for pos in binder.children.begin..binder.children.end {
        let parameter = node(parsed, parsed.children[pos as usize])
        if parameter.children.end - parameter.children.begin < 2u32 { continue }
        let identifier = node(parsed, child(parsed, parameter, 0u32))
        let present(argument) = substitutions.get(bytes[identifier.span.begin as usize..identifier.span.end as usize].to_vec()) else { continue }
        let tid = (*argument).id()
        if tid.is_unknown() { continue }
        if store.array_parts(tid).is_none() && !store.is_slice(tid) { continue }
        for at in (parameter.children.begin + 1u32)..parameter.children.end {
            let bounds = node(parsed, parsed.children[at as usize])
            if !bounds.kind.is(NodeKind.Bounds) { continue }
            for slot in bounds.children.begin..bounds.children.end {
                let bound = node(parsed, parsed.children[slot as usize])
                let head = if bound.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, bound, 0u32)) } else { bound }
                if !head.kind.is(NodeKind.TypeName) { continue }
                let success(present(NominalType.Interface(contract))) = capture annotation_nominal(sources, declarations,
                    module_mounts, libraries, owner, head) else { continue }
                if declarations[contract.module_index].interfaces.method_declarations(contract.index).is_empty() { continue }
                if !array_target_implements(sources, declarations, mounts, libraries, contract) { return false }
            }
        }
    }
    true
}

fn find_generic_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    product: ProductId, read member_name: List<u8>, is_constructor: bool, check_bounds: bool = true): (usize, ActiveItem, NodeId, Map<List<u8>, TypeIdentity>)? {
    let specific = find_specific_extension_member(store, sources, declarations, mounts, libraries, product, member_name,
        is_constructor, check_bounds)
    if specific.is_present() || is_constructor { return specific }
    let tuple_member = find_tuple_extension_member(store, sources, declarations, mounts, libraries, product, member_name)
    if tuple_member.is_present() { return tuple_member }
    find_blanket_extension_member(store, sources, declarations, mounts, libraries, Pointee.Product(product),
        declarations[product.module_index].products[product.index].copyable, member_name, check_bounds)
}

// A member of `extend<A, B> (A, B)`: a tuple product has no nominal head, so its generic
// extensions are matched component by component.
fn find_tuple_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    product: ProductId, read member_name: List<u8>): (usize, ActiveItem, NodeId, Map<List<u8>, TypeIdentity>)? {
    let present(tuple_type) = store.product_id_type(product) else { return none }
    if !store.is_product(tuple_type) { return none }
    let shape = store.product(tuple_type)
    if let AggregateKind.Tuple = shape.kind {} else { return none }
    for owner in 0usize..sources.len() {
        if declarations[owner].generic_extensions.is_empty() { continue }
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        for extension in declarations[owner].generic_extensions.as_slice() {
            let item = node(parsed, extension.id)
            if !item.kind.is(NodeKind.Extension) { continue }
            let offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32) + 1u32
            let total = item.children.end - item.children.begin
            if total < offset + 2u32 { continue }
            let target = node(parsed, child(parsed, item, offset))
            if !target.kind.is(NodeKind.TypeTuple) { continue }
            // Contract parameters need not occur in the target and cannot be inferred from it.
            let next = node(parsed, child(parsed, item, offset + 1u32))
            if !next.kind.is(NodeKind.Members) && !next.kind.is(NodeKind.Constraints) { continue }
            if (target.children.end - target.children.begin) as usize != shape.components.len() { continue }
            let members = node(parsed, child(parsed, item, total - 1u32))
            if !members.kind.is(NodeKind.Members) { continue }
            var substitutions = Map<List<u8>, TypeIdentity>()
            var matched = true
            for slot in 0usize..shape.components.len() {
                let part = node(parsed, parsed.children[target.children.begin as usize + slot])
                if !match_extension_argument(store, sources, declarations, mounts, libraries, owner, part,
                    TypeIdentity.Store(shape.components[slot]), mut substitutions) { matched = false; break }
            }
            if !matched { continue }
            for pos in members.children.begin..members.children.end {
                let mid = parsed.children[pos as usize]
                let method = node(parsed, mid)
                if !method.kind.is(NodeKind.Function) { continue }
                let success(found) = capture interfaces.method_shape(bytes, parsed, method) else { continue }
                if found.name == member_name { return present((owner, extension, mid, take substitutions)) }
            }
        }
    }
    none
}

// A member of a blanket `extend<T: Bound> T`, which applies to every type meeting the bounds. It is
// considered after the type's own members, as the seed orders its receiver candidates.
fn find_blanket_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    subject: Pointee, copyable: bool, read member_name: List<u8>, check_bounds: bool): (usize, ActiveItem, NodeId, Map<List<u8>, TypeIdentity>)? {
    let present(target_subject) = (match subject {
        Pointee.Product(id) => present(interfaces.Target.Product(id)),
        Pointee.Enumeration(id) => present(interfaces.Target.Enumeration(id)),
        Pointee.Scalar(scalar) => present(interfaces.Target.Scalar(scalar)),
        _ => none
    }) else { return none }
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let module_mounts = read mounts[sources[owner].package_index]
        for extension in declarations[owner].generic_extensions.as_slice() {
            let item = node(parsed, extension.id)
            if !item.kind.is(NodeKind.Extension) { continue }
            let gp_offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
            let total = item.children.end - item.children.begin
            if total < gp_offset + 3u32 { continue }
            let binder = node(parsed, child(parsed, item, gp_offset))
            let target = node(parsed, child(parsed, item, gp_offset + 1u32))
            let members = node(parsed, child(parsed, item, total - 1u32))
            if !binder.kind.is(NodeKind.GenericParameters) || !target.kind.is(NodeKind.TypeName) ||
                target.children.end - target.children.begin != 1u32 || !members.kind.is(NodeKind.Members) { continue }
            // A second type parameter (`extend<T, U> T implements Into<U>`) cannot be inferred from the receiver.
            if binder.children.end - binder.children.begin != 1u32 { continue }
            let success(target_name) = capture name(bytes, parsed, node(parsed, child(parsed, target, 0u32))) else { continue }
            var matched = false
            for gp in binder.children.begin..binder.children.end {
                let parameter = node(parsed, parsed.children[gp as usize])
                if parameter.operation.is_present() || parameter.children.end == parameter.children.begin { continue }
                let success(parameter_name) = capture name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32))) else { continue }
                if parameter_name != target_name { continue }
                matched = true
                if check_bounds {
                    for bp in (parameter.children.begin + 1u32)..parameter.children.end {
                        let list = node(parsed, parsed.children[bp as usize])
                        if !list.kind.is(NodeKind.Bounds) { continue }
                        for bpos in list.children.begin..list.children.end {
                            let bound = node(parsed, parsed.children[bpos as usize])
                            let head = if bound.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, bound, 0u32)) } else { bound }
                            if !head.kind.is(NodeKind.TypeName) { continue }
                            let success(bound_name) = capture name(bytes, parsed, node(parsed, child(parsed, head, head.children.end - head.children.begin - 1u32))) else { continue }
                            if bound_name.as_slice() == b"Copy" {
                                if !copyable { matched = false; break }
                            } else if bound_name.as_slice() == b"unsized" || bound_name.as_slice() == b"Sized" { continue }
                            else if let success(present(NominalType.Interface(contract))) = capture annotation_nominal(sources, declarations,
                                module_mounts, libraries, owner, head) {
                                if let failure(_) = capture declarations[contract.module_index].interfaces.erasure_instance(
                                    contract.index, target_subject, target.span) {
                                    matched = false; break
                                }
                            }
                        }
                        if !matched { break }
                    }
                }
                break
            }
            if !matched { continue }
            for pos in members.children.begin..members.children.end {
                let mid = parsed.children[pos as usize]
                let method = node(parsed, mid)
                if !method.kind.is(NodeKind.Function) { continue }
                let success(shape) = capture interfaces.method_shape(bytes, parsed, method) else { continue }
                if shape.name != member_name { continue }
                let present(identity) = store.find_identity_named(subject) else { continue }
                var substitutions = Map<List<u8>, TypeIdentity>()
                let _ = substitutions.insert(take target_name, identity)
                return present((owner, extension, mid, take substitutions))
            }
        }
    }
    none
}

fn find_specific_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    product: ProductId, read member_name: List<u8>, is_constructor: bool, check_bounds: bool = true): (usize, ActiveItem, NodeId, Map<List<u8>, TypeIdentity>)? {
    let concrete = read declarations[product.module_index].products[product.index]
    let origin = if let present(application) = concrete.application.as_view() { application.origin } else { product }
    let header = read declarations[origin.module_index].products[origin.index]
    let definition = source_file(sources, origin.module_index)
    if !is_constructor && header.members.kind.is(NodeKind.Members) &&
        (header.parameters.is_empty() || concrete.application.is_present()) {
        for position in header.members.children.begin..header.members.children.end {
            let member = node(definition.syntax, definition.syntax.children[position as usize])
            if !member.kind.is(NodeKind.Function) { continue }
            let success(shape) = take capture interfaces.method_shape(definition.bytes.as_slice(), definition.syntax, member) else { continue }
            if shape.type_binder.is_present() { continue }
            if shape.name != member_name { continue }
            var substitutions = Map<List<u8>, TypeIdentity>()
            if let present(application) = concrete.application.as_view() {
                for slot in 0usize..header.parameters.len() {
                    let argument = application.arguments[slot]
                    let _ = substitutions.insert(header.parameters[slot].name.as_slice().to_vec(), argument)
                }
            }
            return present((origin.module_index, ActiveItem(header.declaration, 0u32, false),
                definition.syntax.children[position as usize], take substitutions))
        }
    }
    let present(app) = declarations[product.module_index].products[product.index].application.as_view() else {
        if is_constructor { return none }
        for owner in 0usize..sources.len() {
            if !declarations[product.module_index].products[product.index].regions.is_empty() &&
                !declarations[owner].generic_extensions.is_empty() {
                let source = source_file(sources, owner)
                let parsed = read source.syntax
                let bytes = source.bytes.as_slice()
                let module_mounts = read mounts[sources[owner].package_index]
                for extension in declarations[owner].generic_extensions.as_slice() {
                    let item = node(parsed, extension.id)
                    if !item.kind.is(NodeKind.Extension) { continue }
                    let marked_unsafe = interfaces.unsafe_extension(bytes, parsed, extension)
                    let offset = extension.offset + (marked_unsafe as u32) + 1u32
                    let total = item.children.end - item.children.begin
                    if total < offset + 2u32 { continue }
                    let target_node = node(parsed, child(parsed, item, offset))
                    let head = if target_node.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, target_node, 0u32)) } else { target_node }
                    if !head.kind.is(NodeKind.TypeName) { continue }
                    let success(present(NominalType.Product(target_prod))) = capture annotation_nominal(sources, declarations,
                        module_mounts, libraries, owner, head) else { continue }
                    if !target_prod.is(product) { continue }
                    let members = node(parsed, child(parsed, item, total - 1u32))
                    if !members.kind.is(NodeKind.Members) { continue }
                    for pos in members.children.begin..members.children.end {
                        let mid = parsed.children[pos as usize]
                        let mnode = node(parsed, mid)
                        if !mnode.kind.is(NodeKind.Function) { continue }
                        var attr_off = 0u32
                        let mc = mnode.children.end - mnode.children.begin
                        while attr_off < mc && node(parsed, child(parsed, mnode, attr_off)).kind.is(NodeKind.Attribute) { attr_off += 1u32 }
                        if attr_off < mc && node(parsed, child(parsed, mnode, attr_off)).kind.is(NodeKind.Visibility) { attr_off += 1u32 }
                        while attr_off < mc && node(parsed, child(parsed, mnode, attr_off)).kind.is(NodeKind.Modifier) { attr_off += 1u32 }
                        if attr_off < mc {
                            let n = node(parsed, child(parsed, mnode, attr_off))
                            if n.kind.is(NodeKind.Name), let success(sp) = take capture name(bytes, parsed, n),
                                sp.as_slice() == member_name.as_slice() {
                                return present((owner, extension, mid, Map<List<u8>, TypeIdentity>()))
                            }
                        }
                    }
                }
            }
            if declarations[owner].nominal_implementations.is_empty() { continue }
            let source = source_file(sources, owner)
            let parsed = read source.syntax
            let bytes = source.bytes.as_slice()
            let module_mounts = read mounts[sources[owner].package_index]
            for extension in declarations[owner].nominal_implementations.as_slice() {
                let item = node(parsed, extension.id)
                if item.kind.is(NodeKind.NegativeExtension) { continue }
                let marked_unsafe = interfaces.unsafe_extension(bytes, parsed, extension)
                let offset = extension.offset + (marked_unsafe as u32)
                if item.children.end - item.children.begin < offset + 3u32 { continue }
                let target_node = node(parsed, child(parsed, item, offset))
                let head = if target_node.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, target_node, 0u32)) } else { target_node }
                if !head.kind.is(NodeKind.TypeName) { continue }
                let success(present(NominalType.Product(target_prod))) = capture annotation_nominal(sources, declarations,
                    module_mounts, libraries, owner, head) else { continue }
                if !target_prod.is(product) { continue }
                let contract = node(parsed, child(parsed, item, offset + 1u32))
                let members = node(parsed, child(parsed, item, item.children.end - item.children.begin - 1u32))
                if members.kind.is(NodeKind.Members) {
                    for pos in members.children.begin..members.children.end {
                        let mid = parsed.children[pos as usize]
                        let mnode = node(parsed, mid)
                        if !mnode.kind.is(NodeKind.Function) { continue }
                        var attr_off = 0u32
                        let mc = mnode.children.end - mnode.children.begin
                        while attr_off < mc && node(parsed, child(parsed, mnode, attr_off)).kind.is(NodeKind.Attribute) { attr_off += 1u32 }
                        if attr_off < mc && node(parsed, child(parsed, mnode, attr_off)).kind.is(NodeKind.Visibility) { attr_off += 1u32 }
                        while attr_off < mc && node(parsed, child(parsed, mnode, attr_off)).kind.is(NodeKind.Modifier) { attr_off += 1u32 }
                        if attr_off < mc {
                            let n = node(parsed, child(parsed, mnode, attr_off))
                            if n.kind.is(NodeKind.Name), let success(sp) = take capture name(bytes, parsed, n),
                                sp.as_slice() == member_name.as_slice() {
                                return present((owner, extension, mid, Map<List<u8>, TypeIdentity>()))
                            }
                        }
                    }
                }
                let c_head = if contract.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, contract, 0u32)) } else { contract }
                if !c_head.kind.is(NodeKind.TypeName) { continue }
                let success(present(NominalType.Interface(bound))) = capture annotation_nominal(sources, declarations,
                    module_mounts, libraries, owner, c_head) else { continue }
                if let present(tmethods) = declarations[bound.module_index].interfaces.typed_methods(bound.index),
                    let present(def_mid) = tmethods.get(member_name) {
                    let dp = read source_file(sources, bound.module_index).syntax
                    let dn = node(dp, *def_mid)
                    let dc = dn.children.end - dn.children.begin
                    if dc > 0u32 && node(dp, child(dp, dn, dc - 1u32)).kind.is(NodeKind.Block) {
                        return present((bound.module_index, extension, *def_mid, Map<List<u8>, TypeIdentity>()))
                    }
                }
            }
            for extension in declarations[owner].generic_extensions.as_slice() {
                let item = node(parsed, extension.id)
                if !item.kind.is(NodeKind.Extension) { continue }
                let marked_unsafe = interfaces.unsafe_extension(bytes, parsed, extension)
                let offset = extension.offset + (marked_unsafe as u32) + 1u32
                let total = item.children.end - item.children.begin
                if total < offset + 2u32 { continue }
                let members = node(parsed, child(parsed, item, total - 1u32))
                if !members.kind.is(NodeKind.Members) { continue }
                let target_node = node(parsed, child(parsed, item, offset))
                let head = if target_node.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, target_node, 0u32)) } else { target_node }
                if !head.kind.is(NodeKind.TypeName) { continue }
                let success(present(NominalType.Product(target_prod))) = capture annotation_nominal(sources, declarations,
                    module_mounts, libraries, owner, head) else { continue }
                if !target_prod.is(product) { continue }
                for pos in members.children.begin..members.children.end {
                    let mid = parsed.children[pos as usize]
                    let mnode = node(parsed, mid)
                    if is_constructor {
                        if mnode.kind.is(NodeKind.Constructor) {
                            return present((owner, extension, mid, Map<List<u8>, TypeIdentity>()))
                        }
                        continue
                    }
                    if !mnode.kind.is(NodeKind.Function) { continue }
                    var attr_off = 0u32
                    let mc = mnode.children.end - mnode.children.begin
                    while attr_off < mc && node(parsed, child(parsed, mnode, attr_off)).kind.is(NodeKind.Attribute) { attr_off += 1u32 }
                    if attr_off < mc && node(parsed, child(parsed, mnode, attr_off)).kind.is(NodeKind.Visibility) { attr_off += 1u32 }
                    while attr_off < mc && node(parsed, child(parsed, mnode, attr_off)).kind.is(NodeKind.Modifier) { attr_off += 1u32 }
                    if attr_off < mc {
                        let n = node(parsed, child(parsed, mnode, attr_off))
                        if n.kind.is(NodeKind.Name), let success(sp) = take capture name(bytes, parsed, n),
                            sp.as_slice() == member_name.as_slice() {
                            return present((owner, extension, mid, Map<List<u8>, TypeIdentity>()))
                        }
                    }
                }
                if total > offset + 2u32 {
                    let contract = node(parsed, child(parsed, item, offset + 1u32))
                    let c_head = if contract.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, contract, 0u32)) } else { contract }
                    if c_head.kind.is(NodeKind.TypeName),
                        let success(present(NominalType.Interface(bound))) = capture annotation_nominal(sources, declarations,
                            module_mounts, libraries, owner, c_head),
                        let present(tmethods) = declarations[bound.module_index].interfaces.typed_methods(bound.index),
                        let present(def_mid) = tmethods.get(member_name) {
                        let dp = read source_file(sources, bound.module_index).syntax
                        let dn = node(dp, *def_mid)
                        let dc = dn.children.end - dn.children.begin
                        if dc > 0u32 && node(dp, child(dp, dn, dc - 1u32)).kind.is(NodeKind.Block) {
                            return present((bound.module_index, extension, *def_mid, Map<List<u8>, TypeIdentity>()))
                        }
                    }
                }
            }
        }
        return none
    }
    // Pass 1 takes implementations whose type parameters the receiver binds; pass 2 the rest, so that
    // `List<T>: PartialEq<[U]>` cannot shadow `List<T>: PartialEq<List<U>>` for `list.eq(read other_list)`.
    for pass in 0usize..3usize {
        let want_impl = pass >= 1usize
        if is_constructor && want_impl { break }
        if pass == 2usize && !check_bounds { break }
        for owner in 0usize..sources.len() {
            if want_impl {
                let source = source_file(sources, owner)
                let parsed = read source.syntax
                for extension in declarations[owner].nominal_implementations.as_slice() {
                    let item = node(parsed, extension.id)
                    if !item.kind.is(NodeKind.Extension) { continue }
                    let offset = extension.offset + (interfaces.unsafe_extension(source.bytes.as_slice(), parsed, extension) as u32)
                    let target = node(parsed, child(parsed, item, offset))
                    if !target.kind.is(NodeKind.TypeApply) { continue }
                    let present(concrete_id) = declarations[owner].product_applications.get(target.span.begin) else { continue }
                    if !concrete_id.is(product) { continue }
                    let members = node(parsed, child(parsed, item, item.children.end - item.children.begin - 1u32))
                    for pos in members.children.begin..members.children.end {
                        let mid = parsed.children[pos as usize]
                        let method = node(parsed, mid)
                        if !method.kind.is(NodeKind.Function) { continue }
                        let success(shape) = take capture interfaces.method_shape(source.bytes.as_slice(), parsed, method) else { continue }
                        if shape.name == member_name {
                            return present((owner, extension, mid, Map<List<u8>, TypeIdentity>()))
                        }
                    }
                }
            }
            if declarations[owner].generic_extensions.is_empty() { continue }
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
                if total < offset + 2u32 { continue }
                // A `where` clause sits before the members and does not make the block an implementation.
                let is_impl = total > offset + 2u32 && !node(parsed, child(parsed, item, offset + 1u32)).kind.is(NodeKind.Constraints)
                if want_impl != is_impl { continue }
                let members = node(parsed, child(parsed, item, total - 1u32))
                if !members.kind.is(NodeKind.Members) { continue }
                let target_node = node(parsed, child(parsed, item, offset))
                let head = if target_node.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, target_node, 0u32)) } else { target_node }
                if !head.kind.is(NodeKind.TypeName) { continue }
                let success(present(NominalType.Product(origin))) = capture annotation_nominal(sources, declarations,
                    module_mounts, libraries, owner, head) else { continue }
                if !origin.is(app.origin) { continue }
                var substitutions = Map<List<u8>, TypeIdentity>()
                var matched = true
                var arg_i = 0usize
                if target_node.kind.is(NodeKind.TypeApply) {
                    let t_args = node(parsed, child(parsed, target_node, 1u32))
                    for pos in t_args.children.begin..t_args.children.end {
                        let raw = node(parsed, parsed.children[pos as usize])
                        if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                        let success(actual) = capture generic_type_argument(parsed, parsed.children[pos as usize]) else { matched = false; break }
                        if arg_i >= app.arguments.len() { matched = false; break }
                        if !match_extension_argument(store, sources, declarations, mounts, libraries, owner, actual,
                            app.arguments[arg_i], mut substitutions) { matched = false; break }
                        arg_i += 1usize
                    }
                }
                let template_params = read declarations[origin.module_index].products[origin.index].parameters
                if matched && arg_i < app.arguments.len() {
                    let origin_source = source_file(sources, origin.module_index)
                    let origin_mounts = read mounts[sources[origin.module_index].package_index]
                    for rem_i in arg_i..app.arguments.len() {
                        if rem_i >= template_params.len() { matched = false; break }
                        let present(def_node) = template_params[rem_i].default_type else { matched = false; break }
                        if let success(present(NominalType.Product(def_prod))) = capture annotation_nominal(sources, declarations,
                            origin_mounts, libraries, origin.module_index, def_node) {
                            let ok_def = if let present(Pointee.Product(actual_prod)) = store.identity_pointee(app.arguments[rem_i]) {
                                actual_prod.is(def_prod)
                            } else { false }
                            if !ok_def { matched = false; break }
                        } else if def_node.kind.is(NodeKind.TypeName) && def_node.children.end - def_node.children.begin == 1u32,
                            let success(dp) = take capture name(origin_source.bytes.as_slice(), origin_source.syntax,
                                node(origin_source.syntax, child(origin_source.syntax, def_node, 0u32))),
                            let present(dsc) = primitive_scalar(dp.as_slice()) {
                            let ok_sc = if let present(Pointee.Scalar(actual_sc)) = store.identity_pointee(app.arguments[rem_i]) { actual_sc.is(dsc) } else { false }
                            if !ok_sc { matched = false; break }
                        } else { matched = false; break }
                    }
                }
                if !matched { continue }
                if check_bounds && !meets_copy_bounds(store, sources, declarations, owner, node(parsed, child(parsed, item, gp_offset)), substitutions) {
                    continue
                }
                // This check reads only extension syntax and interface names, so probes without bound checks use it too.
                if !meets_array_interface_bounds(store, sources, declarations, mounts, libraries, owner,
                    node(parsed, child(parsed, item, gp_offset)), substitutions) { continue }
                for i in 0usize..template_params.len() {
                    if i < app.arguments.len() && !substitutions.contains_key(template_params[i].name) {
                        let arg_val = app.arguments[i]
                        let _ = substitutions.insert(template_params[i].name.as_slice().to_vec(), arg_val)
                    }
                }
                if want_impl {
                    let contract = node(parsed, child(parsed, item, offset + 1u32))
                    if contract.kind.is(NodeKind.TypeApply) {
                        let c_args = node(parsed, child(parsed, contract, 1u32))
                        if c_args.children.end - c_args.children.begin == 1u32,
                            let success(rhs) = capture generic_type_argument(parsed, child(parsed, c_args, 0u32)),
                            rhs.kind.is(NodeKind.TypeApply) {
                            let rhs_head = node(parsed, child(parsed, rhs, 0u32))
                            if rhs_head.kind.is(NodeKind.TypeName),
                                let success(present(NominalType.Product(rhs_origin))) = capture annotation_nominal(sources, declarations,
                                    module_mounts, libraries, owner, rhs_head),
                                rhs_origin.is(app.origin) {
                                let rhs_args = node(parsed, child(parsed, rhs, 1u32))
                                var ri = 0usize
                                for rpos in rhs_args.children.begin..rhs_args.children.end {
                                    let rraw = node(parsed, parsed.children[rpos as usize])
                                    if rraw.kind.is(NodeKind.TypeRegionArgument) { continue }
                                    if ri < app.arguments.len(),
                                        let success(rarg) = capture generic_type_argument(parsed, parsed.children[rpos as usize]),
                                        rarg.kind.is(NodeKind.TypeName) && rarg.children.end - rarg.children.begin == 1u32,
                                        let success(rsp) = take capture name(bytes, parsed, node(parsed, child(parsed, rarg, 0u32))),
                                        !substitutions.contains_key(rsp) {
                                        let rval = app.arguments[ri]
                                        let _ = substitutions.insert(rsp.as_slice().to_vec(), rval)
                                    }
                                    ri += 1usize
                                }
                            }
                        }
                    }
                }
                if pass == 1usize && check_bounds &&
                    !extension_parameters_bound(parsed, bytes, node(parsed, child(parsed, item, gp_offset)), substitutions) { continue }
                for pos in members.children.begin..members.children.end {
                    let mid = parsed.children[pos as usize]
                    let mnode = node(parsed, mid)
                    if is_constructor {
                        if mnode.kind.is(NodeKind.Constructor) {
                            return present((owner, extension, mid, take substitutions))
                        }
                        continue
                    }
                    if !mnode.kind.is(NodeKind.Function) { continue }
                    var attr_off = 0u32
                    let mc = mnode.children.end - mnode.children.begin
                    while attr_off < mc && node(parsed, child(parsed, mnode, attr_off)).kind.is(NodeKind.Attribute) { attr_off += 1u32 }
                    if attr_off < mc && node(parsed, child(parsed, mnode, attr_off)).kind.is(NodeKind.Visibility) { attr_off += 1u32 }
                    while attr_off < mc && node(parsed, child(parsed, mnode, attr_off)).kind.is(NodeKind.Modifier) { attr_off += 1u32 }
                    if attr_off < mc {
                        let n = node(parsed, child(parsed, mnode, attr_off))
                        if n.kind.is(NodeKind.Name), let success(sp) = take capture name(bytes, parsed, n),
                            sp.as_slice() == member_name.as_slice() {
                            return present((owner, extension, mid, take substitutions))
                        }
                    }
                }
                if want_impl {
                    let contract = node(parsed, child(parsed, item, offset + 1u32))
                    let c_head = if contract.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, contract, 0u32)) } else { contract }
                    // An interface default reaches the product only through an implementation whose bounds it meets
                    // (`Heap<I>: Iterator` needs `I: Iterator`); otherwise `Iterator.eq` would shadow `PartialEq.eq`.
                    if c_head.kind.is(NodeKind.TypeName),
                        let success(present(NominalType.Interface(bound))) = capture annotation_nominal(sources, declarations,
                            module_mounts, libraries, owner, c_head),
                        let present(tmethods) = declarations[bound.module_index].interfaces.typed_methods(bound.index),
                        let present(def_mid) = tmethods.get(member_name),
                        !(check_bounds && declarations[bound.module_index].interfaces.lacks_instance(bound.index,
                            interfaces.Target.Product(product), item.span)) {
                        let dp = read source_file(sources, bound.module_index).syntax
                        let dn = node(dp, *def_mid)
                        let dc = dn.children.end - dn.children.begin
                        if dc > 0u32 && node(dp, child(dp, dn, dc - 1u32)).kind.is(NodeKind.Block) {
                            return present((bound.module_index, extension, *def_mid, take substitutions))
                        }
                    }
                }
            }
        }
    }
    none
}

// Whether the receiver binds every type parameter of an extension binder; regions and constants aside.
fn extension_parameters_bound(read parsed: Parsed, read bytes: [u8], binder: SyntaxNode,
    read substitutions: Map<List<u8>, TypeIdentity>): bool {
    if !binder.kind.is(NodeKind.GenericParameters) { return true }
    for pos in binder.children.begin..binder.children.end {
        let param = node(parsed, parsed.children[pos as usize])
        if param.operation.is_present() || param.children.begin >= param.children.end { continue }
        let success(spelling) = take capture name(bytes, parsed, node(parsed, child(parsed, param, 0u32))) else { continue }
        if !substitutions.contains_key(spelling) { return false }
    }
    true
}

fn is_maybe_uninit_product(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read libraries: Map<List<u8>, usize>, product: ProductId): bool {
    let present(app) = declarations[product.module_index].products[product.index].application.as_view() else { return false }
    if app.arguments.is_empty() { return false }
    let present(core_root) = libraries.get(b"core".to_vec()) else { return false }
    let present(mem_mod) = declared_module(sources, *core_root, b"mem".to_vec()) else { return false }
    app.origin.module_index == mem_mod.index &&
        declarations[app.origin.module_index].products[app.origin.index].name.as_slice() == b"MaybeUninit"
}

fn push_aligned_header(mut decl: Declarations, take stored_header: FunctionHeader, def_id: usize?,
    take locals: Map<List<u8>, usize>): usize {
    let header_idx = decl.function_headers.len()
    decl.function_headers.push(take stored_header)
    decl.definition_ids.push(def_id)
    if decl.parameters.len() == header_idx {
        decl.parameters.push(take locals)
    } else if header_idx < decl.parameters.len() {
        let displaced = core.mem.replace(mut decl.parameters[header_idx], take locals)
        let new_slot = decl.parameters.len()
        decl.parameters.push(take displaced)
        for oi in 0usize..decl.parameter_owners.len() {
            if decl.parameter_owners[oi] == header_idx {
                let relocated = new_slot
                decl.parameter_owners[oi] = relocated
            }
        }
    } else {
        while decl.parameters.len() < header_idx {
            decl.parameters.push(Map<List<u8>, usize>())
        }
        decl.parameters.push(take locals)
    }
    header_idx
}

internal fn has_generic_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    product: ProductId, read member_name: List<u8>, is_constructor: bool): bool {
    if !is_constructor && (member_name.as_slice() == b"uninit" || member_name.as_slice() == b"zeroed") &&
        is_maybe_uninit_product(sources, declarations, libraries, product) {
        return true
    }
    find_generic_extension_member(store, sources, declarations, mounts, libraries, product, member_name, is_constructor, false).is_present()
}

fn match_extension_argument(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    owner: usize, actual: SyntaxNode, identity: TypeIdentity, mut substitutions: Map<List<u8>, TypeIdentity>): bool {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    if actual.kind.is(NodeKind.TypeGroup) && actual.children.end - actual.children.begin == 1u32 {
        return match_extension_argument(store, sources, declarations, mounts, libraries, owner,
            node(parsed, child(parsed, actual, 0u32)), identity, mut substitutions)
    }
    if actual.kind.is(NodeKind.TypeSlice) && actual.children.end - actual.children.begin == 1u32 {
        if !store.is_slice(identity.id()) { return false }
        return match_extension_argument(store, sources, declarations, mounts, libraries, owner,
            node(parsed, child(parsed, actual, 0u32)), TypeIdentity.Store(store.slice(identity.id()).element), mut substitutions)
    }
    // An erased argument (`extend<A: Allocator> Shared<any Any, A>`) matches the same erased contract.
    if actual.kind.is(NodeKind.TypeErased) {
        let present(shape) = super.super.types.nominal_types.erased_view(declarations, parsed, owner, actual) else { return false }
        return if let present(found) = store.identity_erased_shape(identity) { found == shape } else { false }
    }
    if actual.kind.is(NodeKind.TypeApply) {
        let head = node(parsed, child(parsed, actual, 0u32))
        let present(Pointee.Product(product)) = store.identity_pointee(identity) else { return false }
        let present(app) = declarations[product.module_index].products[product.index].application.as_view() else { return false }
        let success(present(NominalType.Product(origin))) = capture annotation_nominal(sources, declarations,
            mounts[sources[owner].package_index], libraries, owner, head) else { return false }
        if !origin.is(app.origin) { return false }
        let args = node(parsed, child(parsed, actual, 1u32))
        var slot = 0usize
        for pos in args.children.begin..args.children.end {
            let arg = node(parsed, parsed.children[pos as usize])
            if arg.kind.is(NodeKind.TypeRegionArgument) { continue }
            if slot >= app.arguments.len() || !match_extension_argument(store, sources, declarations, mounts, libraries,
                owner, arg, app.arguments[slot], mut substitutions) { return false }
            slot += 1usize
        }
        return slot == app.arguments.len() || slot == declarations[origin.module_index].products[origin.index].parameters.len()
    }
    if !actual.kind.is(NodeKind.TypeName) || actual.children.end - actual.children.begin != 1u32 { return false }
    let success(spelling) = capture name(bytes, parsed, node(parsed, child(parsed, actual, 0u32))) else { return false }
    if let present(scalar) = primitive_scalar(spelling.as_slice()) {
        return if let present(Pointee.Scalar(found)) = store.identity_pointee(identity) { found.is(scalar) } else { false }
    }
    if spelling.as_slice() == b"Text" { return store.identity_is_text(identity) }
    if let success(present(nominal)) = capture annotation_nominal(sources, declarations,
        mounts[sources[owner].package_index], libraries, owner, actual) {
        return match nominal {
            NominalType.Product(product) => if let present(Pointee.Product(found)) = store.identity_pointee(identity) { found.is(product) } else { false },
            NominalType.Enumeration(enumeration) => if let present(Pointee.Enumeration(found)) = store.identity_pointee(identity) { found.is(enumeration) } else { false },
            NominalType.Text => store.identity_is_text(identity),
            _ => false
        }
    }
    if let present(previous) = substitutions.get(spelling) { return previous.id().same(identity.id()) }
    let _ = substitutions.insert(spelling, identity)
    true
}

fn find_generic_enum_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    target: EnumId, read member_name: List<u8>): (usize, ActiveItem, NodeId, Map<List<u8>, TypeIdentity>)? {
    let specific = find_specific_enum_extension_member(sources, declarations, mounts, libraries, target, member_name)
    if specific.is_present() { return specific }
    find_blanket_extension_member(store, sources, declarations, mounts, libraries, Pointee.Enumeration(target),
        declarations[target.module_index].enumerations[target.index].copyable, member_name, true)
}

fn find_specific_enum_extension_member(read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    target: EnumId, read member_name: List<u8>): (usize, ActiveItem, NodeId, Map<List<u8>, TypeIdentity>)? {
    let concrete = read declarations[target.module_index].enumerations[target.index]
    let origin = if let present(app) = concrete.application.as_view() { app.origin } else { target }
    for owner in 0usize..sources.len() {
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        let module_mounts = read mounts[sources[owner].package_index]
        for extension in declarations[owner].generic_extensions.as_slice() {
            let item = node(parsed, extension.id)
            let offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
            let total = item.children.end - item.children.begin
            if total != offset + 3u32 && !(total == offset + 4u32 &&
                node(parsed, child(parsed, item, offset + 2u32)).kind.is(NodeKind.Constraints)) { continue }
            let binder = node(parsed, child(parsed, item, offset))
            let written = node(parsed, child(parsed, item, offset + 1u32))
            let members = node(parsed, child(parsed, item, total - 1u32))
            if !binder.kind.is(NodeKind.GenericParameters) || !members.kind.is(NodeKind.Members) { continue }
            let head = if written.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, written, 0u32)) } else { written }
            let success(present(NominalType.Enumeration(found))) = capture annotation_nominal(sources, declarations,
                module_mounts, libraries, owner, head) else { continue }
            if !found.is(origin) { continue }
            var substitutions = Map<List<u8>, TypeIdentity>()
            if let present(app) = concrete.application.as_view() {
                let template = read declarations[origin.module_index].enumerations[origin.index]
                var slot = 0usize
                if written.kind.is(NodeKind.TypeApply) {
                    let args = node(parsed, child(parsed, written, 1u32))
                    for pos in args.children.begin..args.children.end {
                        let arg = node(parsed, parsed.children[pos as usize])
                        if arg.kind.is(NodeKind.TypeRegionArgument) { continue }
                        if slot >= app.arguments.len() { break }
                        if arg.kind.is(NodeKind.TypeName) && arg.children.end - arg.children.begin == 1u32,
                            let success(sp) = capture name(bytes, parsed, node(parsed, child(parsed, arg, 0u32))) {
                            let key = sp.as_slice().to_vec()
                            let argument = app.arguments[slot]
                            let _ = substitutions.insert(key, argument)
                        }
                        slot += 1usize
                    }
                }
                for i in 0usize..template.parameters.len() {
                    if i < app.arguments.len() && !substitutions.contains_key(template.parameters[i].name) {
                        let key = template.parameters[i].name.as_slice().to_vec()
                        let argument = app.arguments[i]
                        let _ = substitutions.insert(key, argument)
                    }
                }
            }
            for pos in members.children.begin..members.children.end {
                let mid = parsed.children[pos as usize]
                let method = node(parsed, mid)
                if !method.kind.is(NodeKind.Function) { continue }
                // Find the member by its name: method_shape rejects a visibility marker (`pub const fn`).
                var attr_off = 0u32
                let mc = method.children.end - method.children.begin
                while attr_off < mc && node(parsed, child(parsed, method, attr_off)).kind.is(NodeKind.Attribute) { attr_off += 1u32 }
                if attr_off < mc && node(parsed, child(parsed, method, attr_off)).kind.is(NodeKind.Visibility) { attr_off += 1u32 }
                while attr_off < mc && node(parsed, child(parsed, method, attr_off)).kind.is(NodeKind.Modifier) { attr_off += 1u32 }
                if attr_off < mc {
                    let n = node(parsed, child(parsed, method, attr_off))
                    if n.kind.is(NodeKind.Name), let success(sp) = take capture name(bytes, parsed, n),
                        sp.as_slice() == member_name.as_slice() {
                        return present((owner, extension, mid, take substitutions))
                    }
                }
            }
        }
    }
    none
}

internal fn has_generic_enum_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>, read declarations: List<Declarations>,
    read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>, target: EnumId, read member_name: List<u8>): bool {
    find_generic_enum_extension_member(store, sources, declarations, mounts, libraries, target, member_name).is_present()
}

internal fn materialize_generic_enum_member(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut registry: TypeRegistry, mut applications: ProductApplications, mut pending: Deque<DefinitionWork>,
    target: EnumId, read member_name: List<u8>, span: Span): Unit throws CheckError {
    let present((ext_owner, extension, member_id, raw_subs)) = take find_generic_enum_extension_member(registry.store, sources, declarations, mounts, libraries, target, member_name) else {
        throw CheckError(CheckPhase.Name, span, "unresolved or inaccessible function")
    }
    var substitutions = take raw_subs
    let _ = substitutions.insert(b"Self".to_vec(), registry.store.identity_named(Pointee.Enumeration(target)))
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let member = node(parsed, member_id)
    var offset = 0u32
    let count = member.children.end - member.children.begin
    while offset < count && node(parsed, child(parsed, member, offset)).kind.is(NodeKind.Attribute) { offset += 1u32 }
    let (_, header, locals) = try signature_header(mut registry.store, bytes, parsed, ActiveItem(member_id, offset, false),
        sources[ext_owner].parent.is_present(), present(InherentOwner.Enumeration(target)))
    var stored_header = take header
    stored_header.visibility = ModuleVisibility.Public
    if stored_header.region_binder.is_none() {
        let ext = node(parsed, extension.id)
        let binder_offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
        let binder = node(parsed, child(parsed, ext, binder_offset))
        if binder.kind.is(NodeKind.GenericParameters) {
            for pos in binder.children.begin..binder.children.end {
                let parameter = node(parsed, parsed.children[pos as usize])
                if parameter.children.end > parameter.children.begin, let present(operation) = parameter.operation {
                    let token = parsed.tokens[operation as usize].span
                    if read bytes[token.begin as usize..token.end as usize] == b"region" {
                        stored_header.region_binder = present(child(parsed, parameter, 0u32))
                        break
                    }
                }
            }
        }
    }
    let header_idx = declarations[ext_owner].function_headers.len()
    let declaration = FunctionDeclaration(ext_owner, header_idx)
    let _ = declarations[target.module_index].inherent_methods.insert((1u8, target.index, member_name.as_slice().to_vec()), declaration)
    if stored_header.generics.is_present() {
        let module_mounts = read mounts[sources[ext_owner].package_index]
        var resolved = List<super.super.GenericObligations>()
        if let present(sig) = stored_header.generics.as_view() {
            for p in 0usize..sig.bounds.len() {
                resolved.push(try super.obligations.resolve_generic_obligations(mut registry.store, sources, declarations,
                    module_mounts, libraries, ext_owner, sig.bounds, p, sig.regions, sig.names))
            }
        }
        if stored_header.generics.is_present() {
            let sig = stored_header.generics.as_mut().or_panic()
            var p = 0usize
            for ob in take resolved {
                sig.bounds[p].nominal = take ob
                p += 1usize
            }
            if let GenericType.DeferredResult(rid) = sig.result {
                let ann = node(parsed, rid)
                if !(try contains_generic_parameter(bytes, parsed, ann, sig.names)),
                    let success(dt) = capture resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
                        mut registry, mut applications, ext_owner, InherentOwner.Enumeration(target), substitutions, ann, b"", true) {
                    sig.result = GenericType.Store(dt.id())
                }
            }
            for p in 0usize..sig.parameters.len() {
                if let GenericType.DeferredParameter(pid, by_read) = sig.parameters[p] {
                    let ann = node(parsed, pid)
                    let read_access = b"read"
                    let access_len = if by_read { 4usize } else { 0usize }
                    let generic_parameter = try contains_generic_parameter(bytes, parsed, ann, sig.names)
                    if !generic_parameter,
                        let success(dt) = capture resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
                            mut registry, mut applications, ext_owner, InherentOwner.Enumeration(target), substitutions, ann,
                            read_access[0usize..access_len], false) {
                        sig.parameters[p] = GenericType.Store(dt.id())
                    }
                }
            }
        }
        let _ = push_aligned_header(mut declarations[ext_owner], take stored_header, none, take locals)
        return
    }
    let fn_idx = declarations[ext_owner].functions.len()
    var params = List<DataType>()
    if let present(method_receiver) = stored_header.method_receiver {
        params.push(match method_receiver.access {
            interfaces.Receiver.Take => registry.store.enumeration_data(target),
            _ => registry.store.place(Pointee.Enumeration(target), if let interfaces.Receiver.Mut = method_receiver.access {
                PointerAccess.Mut
            } else { PointerAccess.Read })
        })
    }
    for pid in stored_header.parameters.as_slice() {
        let parameter = node(parsed, pid)
        let annotation = node(parsed, child(parsed, parameter, parameter_annotation(parsed, parameter)))
        let acc = if let present(mode) = parameter.operation {
            let token = parsed.tokens[mode as usize].span
            read bytes[token.begin as usize..token.end as usize]
        } else { b"" }
        params.push(try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
            mut registry, mut applications, ext_owner, InherentOwner.Enumeration(target), substitutions, annotation, acc, false))
    }
    let result = try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
        mut registry, mut applications, ext_owner, InherentOwner.Enumeration(target), substitutions,
        node(parsed, stored_header.result), b"", true)
    let error = if let present(eid) = stored_header.error {
        present(try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
            mut registry, mut applications, ext_owner, InherentOwner.Enumeration(target), substitutions, node(parsed, eid), b"", true))
    } else { none }
    let h_decl = stored_header.declaration
    let h_body = stored_header.body
    let h_hint = stored_header.inline_hint
    let h_unsafe = stored_header.unsafe_call
    let h_track = stored_header.track_caller
    let param_owner = push_aligned_header(mut declarations[ext_owner], take stored_header, present(fn_idx), take locals)
    declarations[ext_owner].parameter_owners.push(param_owner)
    declarations[ext_owner].functions.push(Function(h_decl, h_body, result, take params, true, 0usize, h_hint,
        h_unsafe, h_track, none, error, none, none, List<usize>()))
    pending.push_back(DefinitionWork(FunctionId(ext_owner, fn_idx), List<GenericArgument>()))
    let _ = declarations[ext_owner].member_substitutions.insert(fn_idx, take substitutions)
}

// The name of a member function of an extension block, whether it is an instance method (no
// `static` or `take` modifier) and whether its receiver is `mut`. Unlike
// `interfaces.method_shape`, it reads `pub` members.
fn extension_member_name(read bytes: [u8], read parsed: Parsed, method: SyntaxNode): (List<u8>, bool, bool)? {
    var instance = true
    var writes = false
    for position in method.children.begin..method.children.end {
        let part = node(parsed, parsed.children[position as usize])
        if part.kind.is(NodeKind.Attribute) || part.kind.is(NodeKind.Visibility) { continue }
        if part.kind.is(NodeKind.Modifier) {
            let modifier = read bytes[part.span.begin as usize..part.span.end as usize]
            if modifier == b"static" || modifier == b"take" { instance = false }
            if modifier == b"mut" { writes = true }
            continue
        }
        if !part.kind.is(NodeKind.Name) { return none }
        return present((bytes[part.span.begin as usize..part.span.end as usize].to_vec(), instance, writes))
    }
    none
}

// The member `member_name` of an `extend<T> [T]` block whose binder accepts `element`: a
// non-generic instance method, with the binder parameter substituted by the element type.
fn find_generic_slice_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, element: TypeId, read member_name: List<u8>): (usize, ActiveItem, NodeId, Map<List<u8>, TypeIdentity>)? {
    for owner in 0usize..sources.len() {
        if declarations[owner].generic_extensions.is_empty() { continue }
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        for extension in declarations[owner].generic_extensions.as_slice() {
            let item = node(parsed, extension.id)
            if !item.kind.is(NodeKind.Extension) { continue }
            let offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
            let total = item.children.end - item.children.begin
            if total != offset + 3u32 && !(total == offset + 4u32 &&
                node(parsed, child(parsed, item, offset + 2u32)).kind.is(NodeKind.Constraints)) { continue }
            let binder = node(parsed, child(parsed, item, offset))
            let written = node(parsed, child(parsed, item, offset + 1u32))
            let members = node(parsed, child(parsed, item, total - 1u32))
            if !binder.kind.is(NodeKind.GenericParameters) || !members.kind.is(NodeKind.Members) { continue }
            if !written.kind.is(NodeKind.TypeSlice) || written.children.end - written.children.begin != 1u32 { continue }
            let written_element = node(parsed, child(parsed, written, 0u32))
            if !written_element.kind.is(NodeKind.TypeName) || written_element.children.end - written_element.children.begin != 1u32 { continue }
            let success(element_name) = capture name(bytes, parsed, node(parsed, child(parsed, written_element, 0u32))) else { continue }
            var bound = false
            var unbound = false
            for gp in binder.children.begin..binder.children.end {
                let parameter = node(parsed, parsed.children[gp as usize])
                if parameter.children.end == parameter.children.begin { continue }
                if let present(operation) = parameter.operation {
                    let marker = parsed.tokens[operation as usize].span
                    if read bytes[marker.begin as usize..marker.end as usize] != b"region" { unbound = true }
                    continue
                }
                let success(parameter_name) = capture name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32))) else {
                    unbound = true
                    continue
                }
                if parameter_name == element_name { bound = true } else { unbound = true }
            }
            if !bound || unbound { continue }
            var substitutions = Map<List<u8>, TypeIdentity>()
            let _ = substitutions.insert(element_name.as_slice().to_vec(), TypeIdentity.Store(element))
            if !meets_copy_bounds(store, sources, declarations, owner, binder, substitutions) { continue }
            for pos in members.children.begin..members.children.end {
                let mid = parsed.children[pos as usize]
                let method = node(parsed, mid)
                if !method.kind.is(NodeKind.Function) { continue }
                let present((spelling, instance, writes)) = extension_member_name(bytes, parsed, method) else { continue }
                if spelling != member_name { continue }
                // A member with its own generic parameters stays generic; each call specializes it.
                if !instance { return none }
                return present((owner, extension, mid, take substitutions))
            }
        }
    }
    none
}

internal fn has_generic_slice_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, element: TypeId, read member_name: List<u8>): bool {
    find_generic_slice_extension_member(store, sources, declarations, element, member_name).is_present()
}

// Materializes a member of `extend<T> [T]` for slices of `element`, registered as an inherent
// method of `InherentOwner.Slice(element)`; its receiver is the slice view the method's access asks for.
internal fn materialize_generic_slice_member(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut registry: TypeRegistry, mut applications: ProductApplications, mut pending: Deque<DefinitionWork>,
    element: TypeId, read member_name: List<u8>, span: Span): Unit throws CheckError {
    let present((ext_owner, extension, member_id, raw_subs)) = take find_generic_slice_extension_member(registry.store,
        sources, declarations, element, member_name) else {
        throw CheckError(CheckPhase.Name, span, "unresolved or inaccessible function")
    }
    var substitutions = take raw_subs
    let slice_id = registry.store.slice_type(element)
    let slice_identity = TypeIdentity.Store(slice_id)
    let _ = substitutions.insert(b"Self".to_vec(), TypeIdentity.Store(slice_id))
    let target = InherentOwner.Slice(element)
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let member = node(parsed, member_id)
    var offset = 0u32
    let count = member.children.end - member.children.begin
    while offset < count && node(parsed, child(parsed, member, offset)).kind.is(NodeKind.Attribute) { offset += 1u32 }
    let (_, header, locals) = try signature_header(mut registry.store, bytes, parsed, ActiveItem(member_id, offset, false),
        sources[ext_owner].parent.is_present(), present(target))
    let present(method_receiver) = header.method_receiver else { throw unsupported(span) }
    let writes = if let interfaces.Receiver.Mut = method_receiver.access { true } else { false }
    var stored_header = take header
    if stored_header.generics.is_present() {
        // A member with its own generic parameters (`binary_search_by<F>`) stays a generic header
        // whose instances inherit the element substitution.
        let header_idx = declarations[ext_owner].function_headers.len()
        let _ = declarations[0usize].inherent_methods.insert((4u8, element.index as usize, member_name.as_slice().to_vec()),
            FunctionDeclaration(ext_owner, header_idx))
        stored_header.visibility = ModuleVisibility.Public
        let module_mounts = read mounts[sources[ext_owner].package_index]
        var resolved = List<super.super.GenericObligations>()
        if let present(sig) = stored_header.generics.as_view() {
            for p in 0usize..sig.bounds.len() {
                resolved.push(try super.obligations.resolve_generic_obligations(mut registry.store, sources, declarations,
                    module_mounts, libraries, ext_owner, sig.bounds, p, sig.regions, sig.names))
            }
        }
        {
            let sig = stored_header.generics.as_mut().or_panic()
            var p = 0usize
            for ob in take resolved {
                sig.bounds[p].nominal = take ob
                p += 1usize
            }
            if let GenericType.DeferredResult(rid) = sig.result {
                let ann = node(parsed, rid)
                if !(try contains_generic_parameter(bytes, parsed, ann, sig.names)),
                    let success(dt) = capture resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
                        mut registry, mut applications, ext_owner, target, substitutions, ann, b"", true) {
                    sig.result = GenericType.Store(dt.id())
                }
            }
            for slot in 0usize..sig.parameters.len() {
                if let GenericType.DeferredParameter(pid, by_read) = sig.parameters[slot] {
                    let ann = node(parsed, pid)
                    let read_access = b"read"
                    let access_len = if by_read { 4usize } else { 0usize }
                    if !(try contains_generic_parameter(bytes, parsed, ann, sig.names)),
                        let success(dt) = capture resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
                            mut registry, mut applications, ext_owner, target, substitutions, ann,
                            read_access[0usize..access_len], false) {
                        sig.parameters[slot] = GenericType.Store(dt.id())
                    }
                }
            }
        }
        let _ = declarations[ext_owner].header_substitutions.insert(header_idx, take substitutions)
        let _ = push_aligned_header(mut declarations[ext_owner], take stored_header, none, take locals)
        return
    }
    if stored_header.region_binder.is_none() {
        let ext = node(parsed, extension.id)
        let binder_offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
        let binder = node(parsed, child(parsed, ext, binder_offset))
        if binder.kind.is(NodeKind.GenericParameters) {
            for pos in binder.children.begin..binder.children.end {
                let parameter = node(parsed, parsed.children[pos as usize])
                if parameter.children.end > parameter.children.begin, let present(operation) = parameter.operation {
                    let token = parsed.tokens[operation as usize].span
                    if read bytes[token.begin as usize..token.end as usize] == b"region" {
                        stored_header.region_binder = present(child(parsed, parameter, 0u32))
                        break
                    }
                }
            }
        }
    }
    let mut_access = b"mut"
    let access_len = if writes { 3usize } else { 0usize }
    var params = List<DataType>()
    params.push(try identity_to_data(mut registry.store, slice_identity, declarations, layouts,
        mut_access[0usize..access_len], span))
    for pid in stored_header.parameters.as_slice() {
        let parameter = node(parsed, pid)
        let annotation = node(parsed, child(parsed, parameter, parameter_annotation(parsed, parameter)))
        let acc = if let present(mode) = parameter.operation {
            let token = parsed.tokens[mode as usize].span
            read bytes[token.begin as usize..token.end as usize]
        } else { b"" }
        params.push(try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
            mut registry, mut applications, ext_owner, target, substitutions, annotation, acc, false))
    }
    let result = try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
        mut registry, mut applications, ext_owner, target, substitutions,
        node(parsed, stored_header.result), b"", true)
    let error = if let present(eid) = stored_header.error {
        present(try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
            mut registry, mut applications, ext_owner, target, substitutions, node(parsed, eid), b"", true))
    } else { none }
    let header_idx = declarations[ext_owner].function_headers.len()
    let fn_idx = declarations[ext_owner].functions.len()
    let _ = declarations[0usize].inherent_methods.insert((4u8, element.index as usize, member_name.as_slice().to_vec()),
        FunctionDeclaration(ext_owner, header_idx))
    let h_decl = stored_header.declaration
    let h_body = stored_header.body
    let h_hint = stored_header.inline_hint
    let h_unsafe = stored_header.unsafe_call
    let h_track = stored_header.track_caller
    let param_owner = push_aligned_header(mut declarations[ext_owner], take stored_header, present(fn_idx), take locals)
    declarations[ext_owner].parameter_owners.push(param_owner)
    declarations[ext_owner].functions.push(Function(h_decl, h_body, result, take params, true, 0usize, h_hint,
        h_unsafe, h_track, none, error, none, none, List<usize>()))
    pending.push_back(DefinitionWork(FunctionId(ext_owner, fn_idx), List<GenericArgument>()))
    let _ = declarations[ext_owner].member_substitutions.insert(fn_idx, take substitutions)
}

// The member `member_name` of an `extend<T> T?` block whose binder accepts `payload`, with the
// binder parameter substituted by the payload type. Unlike slice members, a member may declare
// its own generic parameters (`map<U, F>`): those stay generic and each call specializes them.
fn find_generic_optional_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, payload: TypeId, read member_name: List<u8>): (usize, ActiveItem, NodeId, Map<List<u8>, TypeIdentity>)? {
    for owner in 0usize..sources.len() {
        if declarations[owner].generic_extensions.is_empty() { continue }
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        for extension in declarations[owner].generic_extensions.as_slice() {
            let item = node(parsed, extension.id)
            if !item.kind.is(NodeKind.Extension) { continue }
            let offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
            let total = item.children.end - item.children.begin
            // Only a plain `extend<T> T? { ... }`: an implementation's members are its witnesses.
            if total != offset + 3u32 { continue }
            let binder = node(parsed, child(parsed, item, offset))
            let written = node(parsed, child(parsed, item, offset + 1u32))
            let members = node(parsed, child(parsed, item, total - 1u32))
            if !binder.kind.is(NodeKind.GenericParameters) || !members.kind.is(NodeKind.Members) { continue }
            if !written.kind.is(NodeKind.TypeOptional) || written.children.end - written.children.begin != 1u32 { continue }
            let written_payload = node(parsed, child(parsed, written, 0u32))
            if !written_payload.kind.is(NodeKind.TypeName) || written_payload.children.end - written_payload.children.begin != 1u32 { continue }
            let success(payload_name) = capture name(bytes, parsed, node(parsed, child(parsed, written_payload, 0u32))) else { continue }
            var bound = false
            var unbound = false
            for gp in binder.children.begin..binder.children.end {
                let parameter = node(parsed, parsed.children[gp as usize])
                if parameter.children.end == parameter.children.begin { continue }
                if let present(operation) = parameter.operation {
                    let marker = parsed.tokens[operation as usize].span
                    if read bytes[marker.begin as usize..marker.end as usize] != b"region" { unbound = true }
                    continue
                }
                let success(parameter_name) = capture name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32))) else {
                    unbound = true
                    continue
                }
                if parameter_name == payload_name { bound = true } else { unbound = true }
            }
            if !bound || unbound { continue }
            var substitutions = Map<List<u8>, TypeIdentity>()
            let _ = substitutions.insert(payload_name.as_slice().to_vec(), TypeIdentity.Store(payload))
            if !meets_copy_bounds(store, sources, declarations, owner, binder, substitutions) { continue }
            for pos in members.children.begin..members.children.end {
                let mid = parsed.children[pos as usize]
                let method = node(parsed, mid)
                if !method.kind.is(NodeKind.Function) { continue }
                let present((spelling, instance, _)) = extension_member_name(bytes, parsed, method) else { continue }
                if spelling != member_name { continue }
                // A `take fn` is an instance method that consumes its receiver.
                let consuming = {
                    var found = false
                    for ci in method.children.begin..method.children.end {
                        let part = node(parsed, parsed.children[ci as usize])
                        if part.kind.is(NodeKind.Modifier) && read bytes[part.span.begin as usize..part.span.end as usize] == b"take" {
                            found = true
                        }
                    }
                    found
                }
                if !instance && !consuming { return none }
                return present((owner, extension, mid, take substitutions))
            }
        }
    }
    none
}

internal fn has_generic_optional_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, payload: TypeId, read member_name: List<u8>): bool {
    find_generic_optional_extension_member(store, sources, declarations, payload, member_name).is_present()
}

// Materializes a member of `extend<T> T?` for optionals of `payload`, registered as an inherent
// method of `InherentOwner.Optional(payload)`. A member with its own generic parameters stays a
// generic header whose instances inherit the payload substitution.
internal fn materialize_generic_optional_member(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut registry: TypeRegistry, mut applications: ProductApplications, mut pending: Deque<DefinitionWork>,
    payload: TypeId, read member_name: List<u8>, span: Span): Unit throws CheckError {
    let present(found) = take find_generic_optional_extension_member(registry.store,
        sources, declarations, payload, member_name) else {
        throw CheckError(CheckPhase.Name, span, "unresolved or inaccessible function")
    }
    let owner = InherentOwner.Optional(payload)
    var components = List<TypeId>()
    components.push(payload)
    let optional = registry.store.structural(AggregateKind.Optional, take components)
    try materialize_generic_structural_member(sources, mut declarations, mut layouts, mounts, libraries, mut registry,
        mut applications, mut pending, take found, owner, optional, member_name, span)
}

// The member `member_name` of an `extend<T, E> (Outcome<T, E>)` block, with the binder's two
// parameters substituted by the outcome's success and failure types.
fn find_generic_outcome_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, outcome: TypeId, read member_name: List<u8>): (usize, ActiveItem, NodeId, Map<List<u8>, TypeIdentity>)? {
    let present((ok, err)) = store.outcome_parts(outcome) else { return none }
    for owner in 0usize..sources.len() {
        if declarations[owner].generic_extensions.is_empty() { continue }
        let source = source_file(sources, owner)
        let parsed = read source.syntax
        let bytes = source.bytes.as_slice()
        for extension in declarations[owner].generic_extensions.as_slice() {
            let item = node(parsed, extension.id)
            if !item.kind.is(NodeKind.Extension) { continue }
            let offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
            let total = item.children.end - item.children.begin
            if total != offset + 3u32 { continue }
            let binder = node(parsed, child(parsed, item, offset))
            var written = node(parsed, child(parsed, item, offset + 1u32))
            let members = node(parsed, child(parsed, item, total - 1u32))
            if !binder.kind.is(NodeKind.GenericParameters) || !members.kind.is(NodeKind.Members) { continue }
            while written.kind.is(NodeKind.TypeGroup) && written.children.end - written.children.begin == 1u32 {
                written = node(parsed, child(parsed, written, 0u32))
            }
            if !written.kind.is(NodeKind.TypeApply) || written.children.end - written.children.begin != 2u32 { continue }
            let head = node(parsed, child(parsed, written, 0u32))
            if !head.kind.is(NodeKind.TypeName) || read bytes[head.span.begin as usize..head.span.end as usize] != b"Outcome" { continue }
            let list = node(parsed, child(parsed, written, 1u32))
            if list.children.end - list.children.begin != 2u32 { continue }
            var names = List<List<u8>>()
            for at in list.children.begin..list.children.end {
                var argument = node(parsed, parsed.children[at as usize])
                if argument.kind.is(NodeKind.TypeArgument) && argument.children.end - argument.children.begin == 1u32 {
                    argument = node(parsed, child(parsed, argument, 0u32))
                }
                if !argument.kind.is(NodeKind.TypeName) || argument.children.end - argument.children.begin != 1u32 { break }
                let success(spelling) = capture name(bytes, parsed, node(parsed, child(parsed, argument, 0u32))) else { break }
                names.push(take spelling)
            }
            if names.len() != 2usize || names[0usize].as_slice() == names[1usize].as_slice() { continue }
            var matched = 0usize
            var unbound = false
            for gp in binder.children.begin..binder.children.end {
                let parameter = node(parsed, parsed.children[gp as usize])
                if parameter.children.end == parameter.children.begin { continue }
                if let present(operation) = parameter.operation {
                    let marker = parsed.tokens[operation as usize].span
                    if read bytes[marker.begin as usize..marker.end as usize] != b"region" { unbound = true }
                    continue
                }
                let success(parameter_name) = capture name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32))) else {
                    unbound = true
                    continue
                }
                if parameter_name.as_slice() == names[0usize].as_slice() || parameter_name.as_slice() == names[1usize].as_slice() {
                    matched += 1usize
                } else { unbound = true }
            }
            if matched != 2usize || unbound { continue }
            var substitutions = Map<List<u8>, TypeIdentity>()
            let _ = substitutions.insert(names[0usize].as_slice().to_vec(), TypeIdentity.Store(ok))
            let _ = substitutions.insert(names[1usize].as_slice().to_vec(), TypeIdentity.Store(err))
            if !meets_copy_bounds(store, sources, declarations, owner, binder, substitutions) { continue }
            for pos in members.children.begin..members.children.end {
                let mid = parsed.children[pos as usize]
                let method = node(parsed, mid)
                if !method.kind.is(NodeKind.Function) { continue }
                let present((spelling, instance, _)) = extension_member_name(bytes, parsed, method) else { continue }
                if spelling != member_name { continue }
                let consuming = {
                    var found = false
                    for ci in method.children.begin..method.children.end {
                        let part = node(parsed, parsed.children[ci as usize])
                        if part.kind.is(NodeKind.Modifier) && read bytes[part.span.begin as usize..part.span.end as usize] == b"take" {
                            found = true
                        }
                    }
                    found
                }
                if !instance && !consuming { return none }
                return present((owner, extension, mid, take substitutions))
            }
        }
    }
    none
}

internal fn has_generic_outcome_extension_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, outcome: TypeId, read member_name: List<u8>): bool {
    find_generic_outcome_extension_member(store, sources, declarations, outcome, member_name).is_present()
}

internal fn materialize_generic_outcome_member(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut registry: TypeRegistry, mut applications: ProductApplications, mut pending: Deque<DefinitionWork>,
    outcome: TypeId, read member_name: List<u8>, span: Span): Unit throws CheckError {
    let present(found) = take find_generic_outcome_extension_member(registry.store,
        sources, declarations, outcome, member_name) else {
        throw CheckError(CheckPhase.Name, span, "unresolved or inaccessible function")
    }
    try materialize_generic_structural_member(sources, mut declarations, mut layouts, mounts, libraries, mut registry,
        mut applications, mut pending, take found, InherentOwner.Outcome(outcome), outcome, member_name, span)
}

// Materializes a member of a generic extension of a structural type (`T?`, `Outcome<T, E>`) found
// for `self_type`, registered as an inherent method of `target`. A member with its own generic
// parameters stays a generic header whose instances inherit the extension's substitutions.
fn materialize_generic_structural_member(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut registry: TypeRegistry, mut applications: ProductApplications, mut pending: Deque<DefinitionWork>,
    take found: (usize, ActiveItem, NodeId, Map<List<u8>, TypeIdentity>), target: InherentOwner, self_type: TypeId,
    read member_name: List<u8>, span: Span): Unit throws CheckError {
    let (ext_owner, extension, member_id, raw_subs) = take found
    var substitutions = take raw_subs
    let optional = self_type
    let _ = substitutions.insert(b"Self".to_vec(), TypeIdentity.Store(self_type))
    let (_, owner_kind, owner_index) = target.identity()
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let member = node(parsed, member_id)
    var offset = 0u32
    let count = member.children.end - member.children.begin
    while offset < count && node(parsed, child(parsed, member, offset)).kind.is(NodeKind.Attribute) { offset += 1u32 }
    let (_, header, locals) = try signature_header(mut registry.store, bytes, parsed, ActiveItem(member_id, offset, false),
        sources[ext_owner].parent.is_present(), present(target))
    let present(method_receiver) = header.method_receiver else { throw unsupported(span) }
    var stored_header = take header
    stored_header.visibility = ModuleVisibility.Public
    if stored_header.region_binder.is_none() {
        let ext = node(parsed, extension.id)
        let binder_offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
        let binder = node(parsed, child(parsed, ext, binder_offset))
        if binder.kind.is(NodeKind.GenericParameters) {
            for pos in binder.children.begin..binder.children.end {
                let parameter = node(parsed, parsed.children[pos as usize])
                if parameter.children.end > parameter.children.begin, let present(operation) = parameter.operation {
                    let token = parsed.tokens[operation as usize].span
                    if read bytes[token.begin as usize..token.end as usize] == b"region" {
                        stored_header.region_binder = present(child(parsed, parameter, 0u32))
                        break
                    }
                }
            }
        }
    }
    let header_idx = declarations[ext_owner].function_headers.len()
    let _ = declarations[0usize].inherent_methods.insert((owner_kind, owner_index, member_name.as_slice().to_vec()),
        FunctionDeclaration(ext_owner, header_idx))
    if stored_header.generics.is_present() {
        let module_mounts = read mounts[sources[ext_owner].package_index]
        var resolved = List<super.super.GenericObligations>()
        if let present(sig) = stored_header.generics.as_view() {
            for p in 0usize..sig.bounds.len() {
                resolved.push(try super.obligations.resolve_generic_obligations(mut registry.store, sources, declarations,
                    module_mounts, libraries, ext_owner, sig.bounds, p, sig.regions, sig.names))
            }
        }
        {
            let sig = stored_header.generics.as_mut().or_panic()
            var p = 0usize
            for ob in take resolved {
                sig.bounds[p].nominal = take ob
                p += 1usize
            }
            if let GenericType.DeferredResult(rid) = sig.result {
                let ann = node(parsed, rid)
                if !(try contains_generic_parameter(bytes, parsed, ann, sig.names)),
                    let success(dt) = capture resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
                        mut registry, mut applications, ext_owner, target, substitutions, ann, b"", true) {
                    sig.result = GenericType.Store(dt.id())
                }
            }
            for slot in 0usize..sig.parameters.len() {
                if let GenericType.DeferredParameter(pid, by_read) = sig.parameters[slot] {
                    let ann = node(parsed, pid)
                    let read_access = b"read"
                    let access_len = if by_read { 4usize } else { 0usize }
                    if !(try contains_generic_parameter(bytes, parsed, ann, sig.names)),
                        let success(dt) = capture resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
                            mut registry, mut applications, ext_owner, target, substitutions, ann,
                            read_access[0usize..access_len], false) {
                        sig.parameters[slot] = GenericType.Store(dt.id())
                    }
                }
            }
        }
        let _ = declarations[ext_owner].header_substitutions.insert(header_idx, take substitutions)
        let _ = push_aligned_header(mut declarations[ext_owner], take stored_header, none, take locals)
        return
    }
    let fn_idx = declarations[ext_owner].functions.len()
    var params = List<DataType>()
    params.push(match method_receiver.access {
        interfaces.Receiver.Take => DataType.Store(optional),
        interfaces.Receiver.Mut => DataType.Store(registry.store.view_type(optional, nylon_types.store.records.ParameterMode.Mut)),
        _ => DataType.Store(registry.store.view_type(optional, nylon_types.store.records.ParameterMode.Read))
    })
    for pid in stored_header.parameters.as_slice() {
        let parameter = node(parsed, pid)
        let annotation = node(parsed, child(parsed, parameter, parameter_annotation(parsed, parameter)))
        let acc = if let present(mode) = parameter.operation {
            let token = parsed.tokens[mode as usize].span
            read bytes[token.begin as usize..token.end as usize]
        } else { b"" }
        params.push(try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
            mut registry, mut applications, ext_owner, target, substitutions, annotation, acc, false))
    }
    let result = try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
        mut registry, mut applications, ext_owner, target, substitutions,
        node(parsed, stored_header.result), b"", true)
    let error = if let present(eid) = stored_header.error {
        present(try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
            mut registry, mut applications, ext_owner, target, substitutions, node(parsed, eid), b"", true))
    } else { none }
    let h_decl = stored_header.declaration
    let h_body = stored_header.body
    let h_hint = stored_header.inline_hint
    let h_unsafe = stored_header.unsafe_call
    let h_track = stored_header.track_caller
    let param_owner = push_aligned_header(mut declarations[ext_owner], take stored_header, present(fn_idx), take locals)
    declarations[ext_owner].parameter_owners.push(param_owner)
    declarations[ext_owner].functions.push(Function(h_decl, h_body, result, take params, true, 0usize, h_hint,
        h_unsafe, h_track, none, error, none, none, List<usize>()))
    pending.push_back(DefinitionWork(FunctionId(ext_owner, fn_idx), List<GenericArgument>()))
    let _ = declarations[ext_owner].member_substitutions.insert(fn_idx, take substitutions)
}

// A member of a blanket `extend<T> T` for a primitive receiver, registered as an inherent method
// of `InherentOwner.Scalar(scalar)`.
internal fn has_generic_scalar_member(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    scalar: Scalar, read member_name: List<u8>): bool {
    find_blanket_extension_member(store, sources, declarations, mounts, libraries, Pointee.Scalar(scalar), true, member_name, true).is_present()
}

internal fn materialize_generic_scalar_member(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>, read libraries: Map<List<u8>, usize>,
    mut registry: TypeRegistry, mut applications: ProductApplications, mut pending: Deque<DefinitionWork>,
    scalar: Scalar, read member_name: List<u8>, span: Span): Unit throws CheckError {
    let present((ext_owner, extension, member_id, raw_subs)) = take find_blanket_extension_member(registry.store,
        sources, declarations, mounts, libraries, Pointee.Scalar(scalar), true, member_name, true) else {
        throw CheckError(CheckPhase.Name, span, "unresolved or inaccessible function")
    }
    var substitutions = take raw_subs
    let present(slice_identity) = registry.store.find_identity_named(Pointee.Scalar(scalar)) else { throw unsupported(span) }
    let self_identity = slice_identity
    let _ = substitutions.insert(b"Self".to_vec(), self_identity)
    let target = InherentOwner.Scalar(scalar)
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let member = node(parsed, member_id)
    var offset = 0u32
    let count = member.children.end - member.children.begin
    while offset < count && node(parsed, child(parsed, member, offset)).kind.is(NodeKind.Attribute) { offset += 1u32 }
    let (_, header, locals) = try signature_header(mut registry.store, bytes, parsed, ActiveItem(member_id, offset, false),
        sources[ext_owner].parent.is_present(), present(target))
    if header.generics.is_present() { throw unsupported(span) }
    let present(method_receiver) = header.method_receiver else { throw unsupported(span) }
    let writes = if let interfaces.Receiver.Mut = method_receiver.access { true } else { false }
    var stored_header = take header
    // A blanket implementation member is part of the interface surface of the receiver type.
    stored_header.visibility = ModuleVisibility.Public
    if stored_header.region_binder.is_none() {
        let ext = node(parsed, extension.id)
        let binder_offset = extension.offset + (interfaces.unsafe_extension(bytes, parsed, extension) as u32)
        let binder = node(parsed, child(parsed, ext, binder_offset))
        if binder.kind.is(NodeKind.GenericParameters) {
            for pos in binder.children.begin..binder.children.end {
                let parameter = node(parsed, parsed.children[pos as usize])
                if parameter.children.end > parameter.children.begin, let present(operation) = parameter.operation {
                    let token = parsed.tokens[operation as usize].span
                    if read bytes[token.begin as usize..token.end as usize] == b"region" {
                        stored_header.region_binder = present(child(parsed, parameter, 0u32))
                        break
                    }
                }
            }
        }
    }
    let mut_access = b"mut"
    let access_len = if writes { 3usize } else { 0usize }
    var params = List<DataType>()
    params.push(try identity_to_data(mut registry.store, slice_identity, declarations, layouts,
        mut_access[0usize..access_len], span))
    for pid in stored_header.parameters.as_slice() {
        let parameter = node(parsed, pid)
        let annotation = node(parsed, child(parsed, parameter, parameter_annotation(parsed, parameter)))
        let acc = if let present(mode) = parameter.operation {
            let token = parsed.tokens[mode as usize].span
            read bytes[token.begin as usize..token.end as usize]
        } else { b"" }
        params.push(try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
            mut registry, mut applications, ext_owner, target, substitutions, annotation, acc, false))
    }
    let result = try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
        mut registry, mut applications, ext_owner, target, substitutions,
        node(parsed, stored_header.result), b"", true)
    let error = if let present(eid) = stored_header.error {
        present(try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries,
            mut registry, mut applications, ext_owner, target, substitutions, node(parsed, eid), b"", true))
    } else { none }
    let header_idx = declarations[ext_owner].function_headers.len()
    let fn_idx = declarations[ext_owner].functions.len()
    let _ = declarations[0usize].inherent_methods.insert((2u8, scalar as usize, member_name.as_slice().to_vec()),
        FunctionDeclaration(ext_owner, header_idx))
    let h_decl = stored_header.declaration
    let h_body = stored_header.body
    let h_hint = stored_header.inline_hint
    let h_unsafe = stored_header.unsafe_call
    let h_track = stored_header.track_caller
    let param_owner = push_aligned_header(mut declarations[ext_owner], take stored_header, present(fn_idx), take locals)
    declarations[ext_owner].parameter_owners.push(param_owner)
    declarations[ext_owner].functions.push(Function(h_decl, h_body, result, take params, true, 0usize, h_hint,
        h_unsafe, h_track, none, error, none, none, List<usize>()))
    pending.push_back(DefinitionWork(FunctionId(ext_owner, fn_idx), List<GenericArgument>()))
    let _ = declarations[ext_owner].member_substitutions.insert(fn_idx, take substitutions)
}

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

fn flush_new_applications(read sources: List<SourceModule>, mut declarations: List<Declarations>,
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
                let trailing_defaults = super.applications.matches_trailing_defaults(sources, declarations, mounts, libraries, mut registry, app)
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
            let present(l) = link else { throw unsupported(span) }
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
        _ => { throw unsupported(span) }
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
                    throw unsupported(actual.span)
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
            if SliceElement.from_pointee(element).is_none() { throw unsupported(actual.span) }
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
            if let present(shape) = super.super.types.nominal_types.erased_view(declarations, parsed, scope, actual) {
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
                    try super.obligations.require_nominal_argument_bounds(registry.store, sources, declarations, mounts, libraries,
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
                try super.obligations.require_nominal_argument_bounds(registry.store, sources, declarations, mounts, libraries,
                    origin.module_index, bounds, app.arguments[i], callee.span)
            }
        }
    }
    let _ = declarations[scope].product_applications.insert(callee.span.begin, id)
}

fn identity_to_data(mut store: nylon_types.TypeStore, identity: TypeIdentity, read declarations: List<Declarations>,
    read layouts: List<List<ProductState>>, read access: [u8], span: Span): DataType throws CheckError {
    if identity.is_unknown() {
        throw unsupported(span)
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
fn single_region_argument(read parsed: Parsed, annotation: SyntaxNode): SyntaxNode? {
    if !annotation.kind.is(NodeKind.TypeApply) { return none }
    let arguments = node(parsed, child(parsed, annotation, 1u32))
    if arguments.children.end - arguments.children.begin != 1u32 { return none }
    let actual = node(parsed, child(parsed, arguments, 0u32))
    if !actual.kind.is(NodeKind.TypeRegionArgument) || actual.children.end - actual.children.begin != 1u32 { return none }
    present(node(parsed, child(parsed, actual, 0u32)))
}

// Whether `origin` names the member's own region binder or a region parameter of its extension.
fn member_binds_region(read bytes: [u8], read parsed: Parsed, extension: NodeId, member_binder: NodeId?,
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

fn resolve_substituted_type(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, mut applications: ProductApplications,
    owner: usize, product: ProductId, read substitutions: Map<List<u8>, TypeIdentity>,
    annotation: SyntaxNode, read access: [u8], is_result: bool): DataType throws CheckError {
    try resolve_substituted_target_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry,
        mut applications, owner, InherentOwner.Product(product), substitutions, annotation, access, is_result)
}

fn resolve_substituted_target_type(read sources: List<SourceModule>, mut declarations: List<Declarations>,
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
            if res.id().is_unknown() { throw unsupported(ann.span) }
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

fn decode_method_generic(mut store: nylon_types.TypeStore, read name: [u8]): (List<u8>, TypeIdentity)? {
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

fn first_method_type_parameter_name(read parsed: Parsed, read bytes: [u8], member_id: NodeId): List<u8>? {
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

internal fn materialize_generic_member(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry, mut applications: ProductApplications,
    mut pending: Deque<DefinitionWork>, product: ProductId, read member_name: List<u8>,
    is_constructor: bool, span: Span): Unit throws CheckError {
    if !is_constructor && (member_name.as_slice() == b"uninit" || member_name.as_slice() == b"zeroed") &&
        is_maybe_uninit_product(sources, declarations, libraries, product) {
        let owner = product.module_index
        let decl_node = declarations[owner].products[product.index].declaration
        let sig = GenericSignature(false, false, List<List<u8>>(), List<List<u8>>(), List<GenericBounds>(),
            Map<usize, ConstParameter>(), List<GenericType>(), List<bool>(),
            GenericType.ReadRefCell(0usize, 0usize), none)
        let synthetic = FunctionHeader(decl_node, decl_node, decl_node, List<NodeId>(), ModuleVisibility.Public,
            InlineHint.Default, false, false, none, present(take sig), none, none, none, present(product), false, none)
        let header_idx = push_aligned_header(mut declarations[owner], take synthetic, none, Map<List<u8>, usize>())
        let _ = declarations[owner].inherent_methods.insert((0u8, product.index, member_name.as_slice().to_vec()),
            FunctionDeclaration(owner, header_idx))
        return
    }
    let method_generic = decode_method_generic(mut registry.store, member_name.as_slice())
    let lookup_name = if let present(mg) = method_generic.as_view() { mg.0.as_slice().to_vec() }
        else { member_name.as_slice().to_vec() }
    let present((ext_owner, extension, member_id, raw_subs)) = take find_generic_extension_member(
        registry.store, sources, declarations, mounts, libraries, product, lookup_name, is_constructor) else {
        throw CheckError(CheckPhase.Name, span, "unresolved or inaccessible function")
    }
    var substitutions = take raw_subs
    let _ = substitutions.insert(b"Self".to_vec(), registry.store.identity_named(Pointee.Product(product)))
    let source = source_file(sources, ext_owner)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    if let present(mg) = method_generic.as_view() {
        if let present(param_name) = first_method_type_parameter_name(parsed, bytes, member_id) {
            let _ = substitutions.insert(param_name.as_slice().to_vec(), mg.1)
        }
    }
    let member_syntax = node(parsed, member_id)
    for ci in member_syntax.children.begin..member_syntax.children.end {
        let clause = node(parsed, parsed.children[ci as usize])
        if !clause.kind.is(NodeKind.Constraints) { continue }
        for at in clause.children.begin..clause.children.end {
            let entry = node(parsed, parsed.children[at as usize])
            if !entry.kind.is(NodeKind.Constraint) || entry.children.end - entry.children.begin != 2u32 { continue }
            let subject = node(parsed, child(parsed, entry, 0u32))
            if !subject.kind.is(NodeKind.TypeName) { continue }
            let success(sub_name) = take capture name(bytes, parsed, subject) else { continue }
            let present(sub_id) = substitutions.get(sub_name) else { continue }
            let list = node(parsed, child(parsed, entry, 1u32))
            if !list.kind.is(NodeKind.Bounds) { continue }
            for bi in list.children.begin..list.children.end {
                let bound = node(parsed, parsed.children[bi as usize])
                let bword = read bytes[bound.span.begin as usize..bound.span.end as usize]
                if bword == b"Unpin", let present(Pointee.Product(target_prod)) = registry.store.identity_pointee(*sub_id) {
                    if super.obligations.unpin_denied_product_raw(registry.store, sources, declarations, layouts, mounts, libraries, target_prod) {
                        throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Unpin")
                    }
                } else if bword == b"Freeze", let present(Pointee.Product(target_prod)) = registry.store.identity_pointee(*sub_id) {
                    if super.obligations.freeze_denied_product_raw(registry.store, sources, declarations, layouts, mounts, libraries, target_prod) {
                        throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Freeze")
                    }
                } else if bword == b"Thin" {
                    let unsized = if registry.store.identity_is_text(*sub_id) || registry.store.identity_slice_element(*sub_id).is_present() {
                        true
                    } else if let present(Pointee.Product(target_prod)) = registry.store.identity_pointee(*sub_id) {
                        super.super.has_byte_tail(registry.store, layouts[target_prod.module_index][target_prod.index])
                    } else { false }
                    if unsized { throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Thin") }
                } else if bword == b"Copy", let present(Pointee.Product(target_prod)) = registry.store.identity_pointee(*sub_id) {
                    if !declarations[target_prod.module_index].products[target_prod.index].copyable {
                        throw CheckError(CheckPhase.Type, span, "generic argument does not satisfy Copy")
                    }
                }
            }
        }
    }
    let has_parent = sources[ext_owner].parent.is_present()
    let (header, locals) = if is_constructor {
        try constructor_header(bytes, parsed, member_id, has_parent, product)
    } else {
        let mnode = node(parsed, member_id)
        var attr_off = 0u32
        let mc = mnode.children.end - mnode.children.begin
        while attr_off < mc && node(parsed, child(parsed, mnode, attr_off)).kind.is(NodeKind.Attribute) { attr_off += 1u32 }
        let (_, h, l) = try signature_header(mut registry.store, bytes, parsed, ActiveItem(member_id, attr_off, false),
            has_parent, present(InherentOwner.Product(product)))
        (take h, take l)
    }
    let is_single_unsized_lookup = if let present(sig) = header.generics.as_view() {
        sig.names.len() == 1usize && sig.bounds[0usize].unsized &&
            (substitutions.contains_key(b"K".to_vec()) || substitutions.contains_key(b"T".to_vec()))
    } else { false }
    if !is_constructor && method_generic.is_none() && header.generics.is_present() && !is_single_unsized_lookup {
        let header_idx = declarations[ext_owner].function_headers.len()
        let fn_decl = FunctionDeclaration(ext_owner, header_idx)
        let _ = declarations[product.module_index].inherent_methods.insert((0u8, product.index, member_name.as_slice().to_vec()), fn_decl)
        var stored_header = take header
        if ext_owner != product.module_index ||
            extension.id.index != declarations[product.module_index].products[product.index].declaration.index {
            stored_header.visibility = ModuleVisibility.Public
        }
        if stored_header.region_binder.is_none() {
            let ext_node = node(parsed, extension.id)
            for ci in ext_node.children.begin..ext_node.children.end {
                let ch = node(parsed, parsed.children[ci as usize])
                if !ch.kind.is(NodeKind.GenericParameters) { continue }
                for gi in ch.children.begin..ch.children.end {
                    let param = node(parsed, parsed.children[gi as usize])
                    if param.operation.is_present() && param.children.end > param.children.begin {
                        stored_header.region_binder = present(child(parsed, param, 0u32))
                        break
                    }
                }
                if stored_header.region_binder.is_present() { break }
            }
        }
        let ext_mounts = read mounts[sources[ext_owner].package_index]
        var resolved_obligations = List<super.super.GenericObligations>()
        if let present(sig) = stored_header.generics.as_view() {
            for p_idx in 0usize..sig.bounds.len() {
                resolved_obligations.push(try super.obligations.resolve_generic_obligations(mut registry.store, sources, declarations,
                    ext_mounts, libraries, ext_owner, sig.bounds, p_idx, sig.regions, sig.names))
            }
        }
        if stored_header.generics.is_present() {
            let gen_mut = stored_header.generics.as_mut().or_panic()
            var pi = 0usize
            for ob in take resolved_obligations {
                gen_mut.bounds[pi].nominal = take ob
                pi += 1usize
            }
        }
        let (resolved_res, resolved_err, resolved_params) = {
            var rparams = List<(usize, super.super.GenericType)>()
            var rres: super.super.GenericType? = none
            var rerr: super.super.GenericType? = none
            if let present(sig) = stored_header.generics.as_view() {
                let has_outer_subs = !substitutions.is_empty()
                if let present(super.super.GenericType.DeferredResult(eid)) = sig.error {
                    let ann = node(parsed, eid)
                    let mentions_method = try contains_generic_parameter(bytes, parsed, ann, sig.names)
                    rerr = if ann.kind.is(NodeKind.TypeApply),
                        let success(prod_ty) = capture super.obligations.dependent_product_type(sources, declarations, mounts, libraries, ext_owner, sig, ann, true) {
                        present(prod_ty)
                    } else if has_outer_subs && !mentions_method,
                        let success(dt) = capture resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications, ext_owner, product, substitutions, ann, b"", true) {
                        present(super.super.GenericType.Store(dt.id()))
                    } else {
                        match capture signature_type(registry.store, sources, declarations, layouts, ext_mounts, libraries, ext_owner, ann, true, true, false, true) {
                            success(dt) if registry.store.product_of(dt).is_present() || registry.store.enumeration_of(dt).is_present() || dt.scalar().is_present() => present(super.super.GenericType.Store(dt.id())),
                            _ => present(super.super.GenericType.Store(nylon_types.store.records.TypeId.unit()))
                        }
                    }
                }
                for pidx in 0usize..sig.parameters.len() {
                    if let super.super.GenericType.DeferredParameter(pid, by_read) = sig.parameters[pidx] {
                        let ann = node(parsed, pid)
                        let mentions_method = try contains_generic_parameter(bytes, parsed, ann, sig.names)
                        let rty = if ann.kind.is(NodeKind.TypeApply),
                            let success(prod_ty) = capture super.obligations.dependent_product_type(sources, declarations, mounts, libraries, ext_owner, sig, ann, false) {
                            prod_ty
                        } else if has_outer_subs && !mentions_method,
                            let success(dt) = (if by_read {
                                capture resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications, ext_owner, product, substitutions, ann, b"read", false)
                            } else {
                                capture resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications, ext_owner, product, substitutions, ann, b"", false)
                            }) {
                            super.super.GenericType.Store(dt.id())
                        } else {
                            match capture signature_type(registry.store, sources, declarations, layouts, ext_mounts, libraries, ext_owner, ann, true, false, false, true) {
                                success(dt) => {
                                    if by_read, let present(p) = registry.store.product_of(dt) {
                                        if has_byte_tail(registry.store, layouts[p.module_index][p.index]) { super.super.GenericType.Store(registry.store.read_byte_product(p).id()) }
                                        else { super.super.GenericType.Store(registry.store.place(Pointee.Product(p), PointerAccess.Read).id()) }
                                    } else if registry.store.product_of(dt).is_present() || registry.store.enumeration_of(dt).is_present() ||
                                        registry.store.optional_payload_of(dt).is_present() || dt.scalar().is_present() ||
                                        registry.store.byte_slice_pointer_of(dt).is_present() || registry.store.is_pointer(dt.id()) {
                                        super.super.GenericType.Store(dt.id())
                                    } else {
                                        super.super.GenericType.Store(nylon_types.store.records.TypeId.unit())
                                    }
                                },
                                failure(_) => super.super.GenericType.Store(nylon_types.store.records.TypeId.unit())
                            }
                        }
                        rparams.push((pidx, rty))
                    } else if let super.super.GenericType.DeferredMutParameter(pid) = sig.parameters[pidx] {
                        let ann = node(parsed, pid)
                        let mentions_method = try contains_generic_parameter(bytes, parsed, ann, sig.names)
                        let rty = if ann.kind.is(NodeKind.TypeSlice) {
                            super.super.GenericType.Store(registry.store.byte_slice_pointer(PointerAccess.Mut).id())
                        } else if ann.kind.is(NodeKind.TypeApply),
                            let success(dep) = capture super.obligations.dependent_product_type(sources, declarations, mounts, libraries, ext_owner, sig, ann, false),
                            let present((orig, slot)) = super.generic_bodies.dependent_product_parts(dep),
                            declarations[orig.module_index].products[orig.index].parameters.len() == 1usize {
                            super.super.GenericType.MutDependentProduct(orig, slot)
                        } else if has_outer_subs && !mentions_method,
                            let success(dt) = capture resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications, ext_owner, product, substitutions, ann, b"mut", false) {
                            super.super.GenericType.Store(dt.id())
                        } else {
                            match capture signature_type(registry.store, sources, declarations, layouts, ext_mounts, libraries, ext_owner, ann, true, false, false, true) {
                                success(dt) if registry.store.product_of(dt).is_present() => super.super.GenericType.Store(registry.store.place(Pointee.Product(registry.store.product_of(dt).or_panic()), PointerAccess.Mut).id()),
                                success(dt) if dt.scalar().is_present() => super.super.GenericType.Store(registry.store.place(Pointee.Scalar(dt.scalar().or_panic()), PointerAccess.Mut).id()),
                                success(dt) if registry.store.enumeration_of(dt).is_present() => super.super.GenericType.Store(dt.id()),
                                _ => super.super.GenericType.Store(nylon_types.store.records.TypeId.unit())
                            }
                        }
                        rparams.push((pidx, rty))
                    }
                }
                if let super.super.GenericType.DeferredResult(rid) = sig.result {
                    let ann = node(parsed, rid)
                    let mentions_method = try contains_generic_parameter(bytes, parsed, ann, sig.names)
                    rres = if ann.kind.is(NodeKind.TypeApply) {
                        if let success(prod_ty) = capture super.obligations.dependent_product_type(sources, declarations, mounts, libraries, ext_owner, sig, ann, true) {
                            present(prod_ty)
                        } else if let success(enum_ty) = capture super.obligations.dependent_enum_type(sources, declarations, mounts, libraries, ext_owner, sig, ann) {
                            present(enum_ty)
                        } else if has_outer_subs && !mentions_method,
                            let success(dt) = capture resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications, ext_owner, product, substitutions, ann, b"", true) {
                            present(super.super.GenericType.Store(dt.id()))
                        } else { present(super.super.GenericType.Store(nylon_types.store.records.TypeId.unit())) }
                    } else if has_outer_subs && !mentions_method,
                        let success(dt) = capture resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications, ext_owner, product, substitutions, ann, b"", true) {
                        present(super.super.GenericType.Store(dt.id()))
                    } else {
                        match capture signature_type(registry.store, sources, declarations, layouts, ext_mounts, libraries, ext_owner, ann, true, true, false, true) {
                            success(dt) if registry.store.product_of(dt).is_present() || registry.store.enumeration_of(dt).is_present() ||
                                registry.store.optional_payload_of(dt).is_present() || dt.scalar().is_present() ||
                                registry.store.byte_slice_pointer_of(dt).is_present() || registry.store.is_pointer(dt.id()) => present(super.super.GenericType.Store(dt.id())),
                            _ => present(super.super.GenericType.Store(nylon_types.store.records.TypeId.unit()))
                        }
                    }
                }
                // A throwing `mut Self from self` result carries no effect payload as a place;
                // keep the mutable view an inherent extension gives it.
                if stored_header.error.is_present(), let present(super.super.GenericType.Store(rtid)) = rres,
                    registry.store.mut_product_place(DataType.Store(rtid)).is_present() {
                    rres = present(super.super.GenericType.Store(registry.store.byte_slice_pointer(PointerAccess.Mut).id()))
                }
            }
            (rres, rerr, take rparams)
        }
        if stored_header.generics.is_present() {
            let gen_mut = stored_header.generics.as_mut().or_panic()
            for (pidx, rty) in resolved_params.as_slice() { gen_mut.parameters[pidx] = rty }
            if let present(rres) = resolved_res { gen_mut.result = rres }
            if let present(rerr) = resolved_err { gen_mut.error = present(rerr) }
        }
        let _ = push_aligned_header(mut declarations[ext_owner], take stored_header, none, take locals)
        return
    }
    if let present(gen) = header.generics.as_view() {
        let fallback_key = if let present(k) = substitutions.get(b"K".to_vec()) { *k }
            else if let present(t) = substitutions.get(b"T".to_vec()) { *t }
            else { TypeIdentity.unknown() }
        for gn in gen.names.as_slice() {
            if !substitutions.contains_key(gn) {
                let v = fallback_key
                let _ = substitutions.insert(gn.as_slice().to_vec(), v)
            }
        }
    }
    var params = with_capacity<DataType>(header.parameters.len() + (header.method_receiver.is_present() as usize))
    if let present(mr) = header.method_receiver {
        let recv = match mr.access {
            interfaces.Receiver.Mut => registry.store.place(Pointee.Product(product), PointerAccess.Mut),
            interfaces.Receiver.Take => registry.store.product_data(product),
            _ => if has_byte_tail(registry.store, layouts[product.module_index][product.index]) { registry.store.read_byte_product(product) }
                else { registry.store.place(Pointee.Product(product), PointerAccess.Read) }
        }
        params.push(recv)
    }
    var format_params = List<usize>()
    var member_region_source: usize? = none
    var regional_slots = List<usize>()
    for parameter_index in 0usize..header.parameters.len() {
        let pid = header.parameters[parameter_index]
        let pnode = node(parsed, pid)
        // The callback is a method parameter, not an application of the
        // receiver's element type. Keep the callable ABI when it is concrete.
        if let present(generic) = header.generics.as_view(),
            let super.super.GenericType.DirectCallback(_, bound) = generic.parameters[parameter_index],
            let super.super.CallbackOutput.Scalar(result) = bound.output {
            let inputs = node(parsed, bound.inputs)
            var cb_params = List<DataType>()
            var cb_ok = true
            for ci in inputs.children.begin..inputs.children.end {
                let p = node(parsed, parsed.children[ci as usize])
                let p_acc = if let present(mode) = p.operation {
                    let sp = parsed.tokens[mode as usize].span
                    read bytes[sp.begin as usize..sp.end as usize]
                } else { b"" }
                let ty_node = if p.kind.is(NodeKind.TypeParameter) && p.children.end > p.children.begin {
                    node(parsed, child(parsed, p, (p.children.end - p.children.begin) - 1u32))
                } else { p }
                match capture resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications,
                    ext_owner, product, substitutions, ty_node, p_acc, false) {
                    success(dt) => { cb_params.push(dt) },
                    failure(_) => { cb_ok = false; break }
                }
            }
            if cb_ok {
                var contract: usize? = none
                for index in 0usize..declarations[0usize].callables.len() {
                    let signature = read declarations[0usize].callables[index]
                    if signature.parameters.len() == cb_params.len() && signature.result.is_scalar(result) &&
                        signature.error.is_none() && signature.outcome.is_none() && !signature.unsafe_call && !signature.c_abi {
                        var eq = true
                        for pi in 0usize..cb_params.len() {
                            if !signature.parameters[pi].is(cb_params[pi]) { eq = false; break }
                        }
                        if eq {
                            contract = present(index)
                            break
                        }
                    }
                }
                let idx = if let present(index) = contract { index } else {
                    let next_idx = declarations[0usize].callables.len()
                    declarations[0usize].callables.push(nylon_types.CallableSignature(take cb_params, DataType.from_scalar(result), none, none, false, false, false))
                    // A contract first seen here gets its native type, as collect_callable_types gives the others.
                    let _ = registry.store.define_native_callable(next_idx, read declarations[0usize].callables[next_idx])
                    next_idx
                }
                params.push(registry.store.callable_data(idx))
                continue
            }
        }
        let poff = parameter_annotation(parsed, pnode)
        let pann = node(parsed, child(parsed, pnode, poff))
        if poff == 2u32 {
            let base = if pann.kind.is(NodeKind.TypeApply) { node(parsed, child(parsed, pann, 0u32)) } else { pann }
            let module_mounts = read mounts[sources[ext_owner].package_index]
            let fmt_prod = try canonical_format_message(sources, declarations, module_mounts, libraries,
                ext_owner, base, node(parsed, child(parsed, pnode, 0u32)).span)
            let slot = params.len()
            format_params.push(params.len())
            params.push(registry.store.region_product(fmt_prod, SliceBacking.Parameter(slot)))
            continue
        }
        let acc = if let present(mode) = pnode.operation {
            let sp = parsed.tokens[mode as usize].span
            read bytes[sp.begin as usize..sp.end as usize]
        } else { b"" }
        let pty = try resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications,
            ext_owner, product, substitutions, pann, acc, false)
        // A static member of a regional extension borrows through the parameter
        // that names a region it binds, as a free function with a region binder does.
        if !is_constructor && header.method_receiver.is_none() && (acc == b"read" || acc == b"") {
            let slot = params.len()
            if pann.kind.is(NodeKind.TypeSources) && pann.children.end - pann.children.begin == 2u32,
                (try member_binds_region(bytes, parsed, extension.id, header.region_binder, node(parsed, child(parsed, pann, 1u32)))) {
                let view = node(parsed, child(parsed, pann, 0u32))
                if view.kind.is(NodeKind.TypeSlice) && view.children.end - view.children.begin == 1u32 {
                    let elem = try resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry,
                        mut applications, ext_owner, product, substitutions, node(parsed, child(parsed, view, 0u32)), b"", false)
                    if let present(se) = registry.store.slice_element_from_data(elem) {
                        if member_region_source.is_none() { member_region_source = present(slot) }
                        params.push(registry.store.tracked_slice(se, SliceBacking.Parameter(slot)))
                        continue
                    }
                } else if let present(SliceBacking.Anonymous) = registry.store.text_backing_of(pty) {
                    if member_region_source.is_none() { member_region_source = present(slot) }
                    params.push(registry.store.text_data(SliceBacking.Parameter(slot)))
                    continue
                }
            } else if let present(origin) = single_region_argument(parsed, pann),
                (try member_binds_region(bytes, parsed, extension.id, header.region_binder, origin)),
                let present(rp) = registry.store.product_of(pty),
                layouts[rp.module_index][rp.index].region_field.is_present() {
                if member_region_source.is_none() { member_region_source = present(slot) }
                params.push(registry.store.region_product(rp, SliceBacking.Parameter(slot)))
                continue
            }
        }
        // A by-value region product (`take inner: R` at `R = Src<region r>`) of a static member.
        if !is_constructor && header.method_receiver.is_none() && (acc == b"take" || acc == b""),
            let present(value_product) = registry.store.product_of(pty),
            layouts[value_product.module_index][value_product.index].region_field.is_present() {
            regional_slots.push(params.len())
        }
        params.push(pty)
    }
    let declared_result = if is_constructor { registry.store.place(Pointee.Product(product), PointerAccess.Mut) }
        else {
            let resolved = try resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications,
                ext_owner, product, substitutions, node(parsed, header.result), b"", true)
            // A static member has no receiver for the regional result to borrow from.
            if header.method_receiver.is_none(), let present((rp, SliceBacking.Parameter(_))) = registry.store.region_product_of(resolved),
                let present(origin) = single_region_argument(parsed, node(parsed, header.result)) {
                if read bytes[origin.span.begin as usize..origin.span.end as usize] == b"static" {
                    registry.store.region_product(rp, SliceBacking.Static)
                } else if let present(source) = member_region_source,
                    (try member_binds_region(bytes, parsed, extension.id, header.region_binder, origin)) {
                    registry.store.region_product(rp, SliceBacking.Parameter(source))
                } else { resolved }
            } else if header.error.is_present() && registry.store.mut_product_place(resolved).is_present() {
                // A throwing `mut Self from self` result carries no effect payload as a place;
                // keep the mutable view an inherent extension gives it.
                registry.store.byte_slice_pointer(PointerAccess.Mut)
            } else { resolved }
        }
    // A region-product result of an application over a region product (`Holder<R>`, `R` at
    // `R = Src<region r>`) views what it can borrow from: a static member's one by-value region-product
    // parameter (`static fn new(take inner: R): Holder<R>`), passed as its region descriptor like a
    // specialized free function's (`specialization.regional_by_value`), or the receiver. A `take`
    // receiver of a region product (`take fn into_inner(): R`) is then passed as that descriptor too.
    let regional_result: ProductId? = if is_constructor || member_region_source.is_present() { none }
        else if let present((rp, SliceBacking.Parameter(_))) = registry.store.region_product_of(declared_result) { present(rp) }
        else if let present(rp) = registry.store.product_of(declared_result),
            layouts[rp.module_index][rp.index].region_field.is_present() { present(rp) }
        else { none }
    var res_ty = declared_result
    if let present(result_product) = regional_result {
        if let present(mr) = header.method_receiver {
            if let interfaces.Receiver.Take = mr.access {
                if layouts[product.module_index][product.index].region_field.is_present() {
                    params[0usize] = registry.store.region_product(product, SliceBacking.Parameter(0usize))
                    res_ty = registry.store.region_product(result_product, SliceBacking.Parameter(0usize))
                }
            } else if registry.store.mut_product_place(params[0usize]).is_present() || registry.store.is_receiver_borrow(params[0usize]) {
                res_ty = registry.store.region_product(result_product, SliceBacking.Parameter(0usize))
            }
        } else if regional_slots.len() == 1usize {
            let source_slot = regional_slots[0usize]
            if let present(value_product) = registry.store.product_of(params[source_slot]) {
                params[source_slot] = registry.store.region_product(value_product, SliceBacking.Parameter(source_slot))
                res_ty = registry.store.region_product(result_product, SliceBacking.Parameter(source_slot))
            }
        }
    }
    let err_ty = if let present(eid) = header.error {
        present(try resolve_substituted_type(sources, mut declarations, mut layouts, mounts, libraries, mut registry, mut applications,
            ext_owner, product, substitutions, node(parsed, eid), b"", true))
    } else { none }
    let header_idx = declarations[ext_owner].function_headers.len()
    let fn_idx = declarations[ext_owner].functions.len()
    let fn_decl = FunctionDeclaration(ext_owner, header_idx)
    if is_constructor {
        let product_index = product.index
        let _ = declarations[product.module_index].constructors.insert(product_index, fn_decl)
    } else {
        let _ = declarations[product.module_index].inherent_methods.insert((0u8, product.index, member_name.as_slice().to_vec()), fn_decl)
    }
    let h_decl = header.declaration
    let h_body = header.body
    let h_exp = true
    let h_hint = header.inline_hint
    let h_unsafe = header.unsafe_call
    let h_track = header.track_caller
    var stored_header = take header
    let template = if let present(application) = declarations[product.module_index].products[product.index].application.as_view() {
        application.origin
    } else { product }
    if ext_owner != template.module_index ||
        extension.id.index != declarations[template.module_index].products[template.index].declaration.index {
        stored_header.visibility = ModuleVisibility.Public
    }
    var required = stored_header.parameters.len()
    for pi in 0usize..stored_header.parameters.len() {
        if parameter_default(parsed, node(parsed, stored_header.parameters[pi])).is_present() {
            required = pi
            break
        }
    }
    let recv_offset = params.len() - stored_header.parameters.len()
    var default_helpers = List<Function>()
    for pi in required..stored_header.parameters.len() {
        if let present(default_node) = parameter_default(parsed, node(parsed, stored_header.parameters[pi])) {
            let data_type = params[pi + recv_offset]
            let helper_res = if data_type.scalar().is_present() || registry.store.optional_payload_of(data_type).is_present() { data_type }
                else if let present(SliceBacking.Anonymous) = registry.store.text_backing_of(data_type) { registry.store.text_data(SliceBacking.Static) }
                else if let present(SliceBacking.Static) = registry.store.text_backing_of(data_type) { data_type }
                else { data_type }
            default_helpers.push(Function(default_node, default_node, helper_res, List<DataType>(), false, 0usize,
                InlineHint.Default, false, false, none, none, none, none, List<usize>()))
        }
    }
    let defaults = if default_helpers.is_empty() { none }
        else { present(DefaultArguments(required + recv_offset, fn_idx + 1usize)) }
    let param_owner = push_aligned_header(mut declarations[ext_owner], take stored_header, present(fn_idx), take locals)
    let first_param_owner = param_owner
    declarations[ext_owner].parameter_owners.push(first_param_owner)
    declarations[ext_owner].functions.push(Function(h_decl, h_body, res_ty, take params,
        h_exp, 0usize, h_hint, h_unsafe, h_track, none, err_ty, defaults, none, take format_params))
    let sub_key = declarations[ext_owner].functions.len() - 1usize
    let _ = declarations[ext_owner].member_substitutions.insert(sub_key, take substitutions)
    pending.push_back(DefinitionWork(FunctionId(ext_owner, fn_idx), List<GenericArgument>()))
    for helper in take default_helpers {
        let helper_index = declarations[ext_owner].functions.len()
        let helper_param_owner = param_owner
        declarations[ext_owner].parameter_owners.push(helper_param_owner)
        declarations[ext_owner].functions.push(take helper)
        pending.push_back(DefinitionWork(FunctionId(ext_owner, helper_index), List<GenericArgument>()))
    }
}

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
        let present(first) = argument.identity(mut registry.store) else { throw unsupported(span) }
        let first_copy = first
        args.push(first)
        let first_name = declarations[origin.module_index].products[origin.index].parameters[0usize].name.as_slice().to_vec()
        let _ = env.insert(take first_name, first_copy)
    }
    let start = args.len()
    for i in start..param_count {
        let present(def_ty) = declarations[origin.module_index].products[origin.index].parameters[i].default_type else {
            throw unsupported(span)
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
                throw unsupported(span)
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
    let present(first) = argument.identity(mut registry.store) else { throw unsupported(span) }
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
        let present(default_type) = defaults[index] else { throw unsupported(span) }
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
                throw unsupported(span)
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
