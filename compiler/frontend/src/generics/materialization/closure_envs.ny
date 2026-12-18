import alloc.hash_map.Map
import alloc.hash_map.Set
import alloc.vec.{ List, with_capacity }
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, Parsed }
import nylon_types.{ DataType, FieldType, InlineHint, Pointee, PointerAccess, ProductId }
import nylon_types.TypeIdentity
import nylon_types.TypeStore
import nylon_types.store.records.TypeField
import super.super.super.types.type_resolution.{ store_type_copyable_resolved }
import super.super.super.types.layouts.{ LayoutWork, finish_product_layouts }
import super.super.super.{ BinaryProductDemand, CheckError, Declarations, Function, FunctionDeclaration, FunctionId, GenericArgument, ModuleVisibility, ProductApplications, ProductField, ProductHeader, ProductParameter, ProductState, SourceModule, child, name, node, source_file }
import super.super.super.types.type_registry.{ TypeRegistry, register_tuple_product }
import super.super.applications.{ binary_product_key, intern_product_application, ref_cell_header }
import super.super.specialization.consuming_methods.{ consuming_scan_captures }
import super.application_flush.{ flush_new_applications }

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

// The demand carries capture types only; recover their lexical names for borrow lowering.
fn closure_field_names(read bytes: [u8], read parsed: Parsed, read declarations: Declarations, literal: NodeId,
    count: usize): List<List<u8>> {
    var names = List<List<u8>>()
    if count == 0usize { return names }
    let item = node(parsed, literal)
    if !item.kind.is(NodeKind.Closure) { return names }
    let arity = item.children.end - item.children.begin
    if arity < 2u32 { return names }
    var locals = Set<List<u8>>()
    for position in 0u32..arity {
        let part = node(parsed, child(parsed, item, position))
        if !part.kind.is(NodeKind.Parameters) { continue }
        for pi in part.children.begin..part.children.end {
            let parameter = node(parsed, parsed.children[pi as usize])
            if parameter.children.end == parameter.children.begin { continue }
            if let success(spelling) = capture name(bytes, parsed, node(parsed, child(parsed, parameter, 0u32))) {
                let _ = locals.insert(spelling.as_slice().to_vec())
            }
        }
    }
    let root = child(parsed, item, arity - 1u32)
    let (scanned, _) = consuming_scan_captures(bytes, parsed, root, take locals)
    for ci in 0usize..scanned.len() {
        let spelling = read scanned[ci].0
        if scanned.len() != count &&
            (declarations.names.contains_key(spelling) || declarations.constant_names.contains_key(spelling) ||
                declarations.type_names.contains_key(spelling) || declarations.imports.contains_key(spelling)) {
            continue
        }
        names.push(spelling.as_slice().to_vec())
    }
    if names.len() != count { names.clear() }
    names
}

internal fn materialize_closure_env(read sources: List<SourceModule>, mut declarations: List<Declarations>,
    mut layouts: List<List<ProductState>>, read mounts: List<Map<List<u8>, usize>>,
    read libraries: Map<List<u8>, usize>, mut registry: TypeRegistry,
    owner: usize, expr_node: NodeId, read capture_types: [DataType], span: Span): (ProductId, bool) throws CheckError {
    let source = source_file(sources, owner)
    let parsed = read source.syntax
    let names = closure_field_names(source.bytes.as_slice(), parsed, declarations[owner], expr_node, capture_types.len())
    var fields = with_capacity<ProductField>(capture_types.len())
    var store_fields = with_capacity<TypeField>(capture_types.len())
    var copyable = true
    for ci in 0usize..capture_types.len() {
        let dt = capture_types[ci]
        if !data_type_is_copy_env(registry.store, declarations, dt) { copyable = false }
        let field_name = if ci < names.len() { names[ci].as_slice().to_vec() } else { List<u8>() }
        store_fields.push(TypeField(field_name.as_slice().to_vec(), dt.id()))
        fields.push(ProductField(take field_name, FieldType.Store(dt.id()), 0u64, false, expr_node))
    }
    let id = ProductId(owner, declarations[owner].products.len())
    var env_name = b"__closure_env_".to_vec()
    append_decimal(mut env_name, owner)
    env_name.push(95u8)
    append_decimal(mut env_name, id.index)
    let ty = registry.store.declare_product(env_name.as_slice().to_vec(), copyable)
    registry.store.register_native_product(id, { let copied0 = ty; copied0 }, false)
    registry.store.define_product(ty, take store_fields)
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
    read arguments: List<GenericArgument>, read captures: List<super.super.super.ClosureCaptureSpec>, read names: List<List<u8>>,
    read types: List<DataType>, result: DataType, taking: bool, span: Span): FunctionId throws CheckError {
    let owner = declaration.module_index
    let source = source_file(sources, owner)
    let literal_node = node(source.syntax, literal)
    let root = child(source.syntax, literal_node, literal_node.children.end - literal_node.children.begin - 1u32)
    var field_types = List<DataType>()
    for ci in 0usize..captures.len() { field_types.push(captures[ci].ty) }
    let (env, copyable) = take try materialize_closure_env(sources, mut declarations, mut layouts, mounts, libraries,
        mut registry, owner, literal, field_types.as_slice(), span)
    let key = super.super.specialization.escaping_closures.escaping_closure_key(declaration.index, arguments.as_slice())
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
    var saved = List<super.super.super.ClosureCaptureSpec>()
    for ci in 0usize..captures.len() {
        let captured = read captures[ci]
        saved.push(super.super.super.ClosureCaptureSpec(captured.name.as_slice().to_vec(), captured.ty, captured.writable))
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
