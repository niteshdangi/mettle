import alloc.hash_map.Map;
import alloc.vec.List;
import core.iter.Iterator;
import mettle_foundation.Span;
import mettle_syntax.{ NodeKind, SyntaxNode };
import mettle_types.{ DataType, Pointee, ProductId, Scalar };
import mettle_types.TypeIdentity;
import super.super.{ AliasState, Body, CheckError, CheckPhase, Context, Declarations, FunctionDeclaration, FunctionId, GenericArgument,
    InherentOwner, ModuleLink, ModuleVisibility, NominalType, ProductDemand, SourceModule, ValueType, child, has_byte_tail, library_root, name, node,
    owned_product_value, primitive_scalar, source_file, unsupported };
import super.super.declaration.declaration_syntax.enumeration;
import super.super.generics.generic_bodies.dependent_product_parts;
import super.intrinsics.intrinsic_root;
import super.super.checking.places.field_value_base;

internal fn inside_module(read sources: List<SourceModule>, from: usize, boundary: usize): bool {
    var scope = from
    while scope != boundary {
        let present(parent) = sources[scope].parent else { return false }
        scope = parent
    }
    true
}

internal fn declared_module(read sources: List<SourceModule>, scope: usize, read spelling: List<u8>): ModuleLink? {
    let present(link) = sources[scope].modules.get(spelling) else { return none }
    present(*link)
}

internal fn visible_at(read sources: List<SourceModule>, scope: usize, from: usize, visibility: ModuleVisibility): bool {
    match visibility {
        ModuleVisibility.Private => inside_module(sources, from, scope),
        ModuleVisibility.Parent => {
            let parent = sources[scope].parent
            inside_module(sources, from, parent.or_panic())
        },
        ModuleVisibility.Internal => sources[from].package_index == sources[scope].package_index,
        ModuleVisibility.Public => true
    }
}

internal fn module_step(read sources: List<SourceModule>, scope: usize, from: usize,
    link: ModuleLink?, span: Span): usize throws CheckError {
    let present(link) = link else { throw CheckError(CheckPhase.Name, span, "unresolved module") }
    if !visible_at(sources, scope, from, link.visibility) {
        throw CheckError(CheckPhase.Name, span, "module is private")
    }
    link.index
}

internal fn parent_scope(read sources: List<SourceModule>, scope: usize, span: Span): usize throws CheckError {
    let present(parent) = sources[scope].parent else {
        throw CheckError(CheckPhase.Name, span, "'super' escapes the package root")
    }
    parent
}

internal fn imported_module(read declarations: List<Declarations>, scope: usize, read spelling: List<u8>): ModuleLink? {
    let present(imported) = declarations[scope].imports.get(spelling) else { return none }
    let present(index) = imported.namespace else { return none }
    present(ModuleLink(index, if imported.namespace_exported { ModuleVisibility.Public } else { ModuleVisibility.Private }))
}

fn root_module(read sources: List<SourceModule>, from: usize, read spelling: List<u8>): ModuleLink? {
    var root = from
    while let present(parent) = sources[root].parent { root = parent }
    declared_module(sources, root, spelling)
}

pub fn shadows_library(read sources: List<SourceModule>, from: usize, read spelling: List<u8>): bool {
    sources[from].modules.contains_key(spelling) || root_module(sources, from, spelling).is_present()
}

fn is_library_module(read sources: List<SourceModule>, read libraries: Map<List<u8>, usize>, from: usize): bool {
    var root = from
    while let present(parent) = sources[root].parent { root = parent }
    if let present(index) = libraries.get(b"core".to_vec()), *index == root { return true }
    if let present(index) = libraries.get(b"alloc".to_vec()), *index == root { return true }
    if let present(index) = libraries.get(b"std".to_vec()), *index == root { return true }
    false
}

internal fn mounted_module(read sources: List<SourceModule>, from: usize, read mounts: Map<List<u8>, usize>,
    read libraries: Map<List<u8>, usize>, read spelling: List<u8>): usize? {
    if let present(index) = mounts.get(spelling) { return present(*index) }
    if sources[from].modules.contains_key(spelling) { return none }
    if library_root(spelling.as_slice()).is_present() && !is_library_module(sources, libraries, from) {
        if let present(link) = root_module(sources, from, spelling) { return present(link.index) }
    }
    if let present(index) = libraries.get(spelling) { return present(*index) }
    none
}

internal fn implicit_module(read sources: List<SourceModule>, read declarations: List<Declarations>, from: usize,
    read mounts: Map<List<u8>, usize>, read libraries: Map<List<u8>, usize>, read spelling: List<u8>): usize? {
    if imported_module(declarations, from, spelling).is_present() { return none }
    mounted_module(sources, from, mounts, libraries, spelling)
}

internal fn module_target<region r>(read context: Context<region r>, read body: Body, base: SyntaxNode, span: Span): usize throws CheckError {
    let parsed = read context.source.syntax
    var components = List<SyntaxNode>()
    var head = base
    while head.kind.is(NodeKind.Field) {
        components.push(node(parsed, child(parsed, head, 1)))
        head = node(parsed, child(parsed, head, 0))
    }
    if !head.kind.is(NodeKind.Name) ||
        context.resolve(body, try name(context.source.bytes.as_slice(), parsed, head)).is_present() {
        throw unsupported(span)
    }
    components.push(head)
    components.reverse()
    try module_path_target(context, components.as_slice(), span)
}

internal fn module_path_target<region r>(read context: Context<region r>, read components: [SyntaxNode],
    span: Span): usize throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let head = components[0usize]
    let spelling = try name(bytes, parsed, head)
    let from = context.owner.module_index
    var scope = from
    var first = 0usize
    let raw = read bytes[head.span.begin as usize..head.span.end as usize]
    var relative = raw == b"self" || raw == b"super"
    if let present(mount) = implicit_module(context.sources, context.declarations, from, context.mounts, context.libraries, spelling) {
        scope = mount
        first = 1usize
        relative = false
    } else if raw == b"self" {
        first = 1usize
    }
    for index in first..components.len() {
        let component = components[index]
        if relative && read bytes[component.span.begin as usize..component.span.end as usize] == b"super" {
            scope = try parent_scope(context.sources, scope, span)
            continue
        }
        relative = false
        let name = try name(bytes, parsed, component)
        let link = if let present(link) = declared_module(context.sources, scope, name) {
            present(link)
        } else {
            imported_module(context.declarations, scope, name)
        }
        scope = try module_step(context.sources, scope, from, link, span)
    }
    scope
}

internal fn function_target<region r>(read context: Context<region r>, scope: usize,
    read spelling: List<u8>, span: Span): FunctionDeclaration throws CheckError {
    let declarations = read context.declarations[scope]
    let from = context.owner.module_index
    if let present(index) = declarations.names.get(spelling) {
        if !visible_at(context.sources, scope, from, declarations.function_headers[*index].visibility) {
            throw CheckError(CheckPhase.Name, span, "function is private")
        }
        return FunctionDeclaration(scope, *index)
    }
    if let present(imported) = declarations.imports.get(spelling) {
        if let present(target) = imported.function {
            if !imported.function_exported && !inside_module(context.sources, from, scope) {
                throw CheckError(CheckPhase.Name, span, "import is private")
            }
            return target
        }
    }
    if scope == from && (spelling.as_slice() == b"panic" || spelling.as_slice() == b"assert"),
        let present(core) = context.libraries.get(b"core".to_vec()),
        let present(panic_mod) = declared_module(context.sources, *core, b"panic".to_vec()),
        let present(index) = context.declarations[panic_mod.index].names.get(spelling) {
        return FunctionDeclaration(panic_mod.index, *index)
    }
    throw CheckError(CheckPhase.Name, span, "unresolved function")
}

internal fn constant_target<region r>(read context: Context<region r>, scope: usize,
    read spelling: List<u8>, span: Span): usize? throws CheckError {
    let declarations = read context.declarations[scope]
    let from = context.owner.module_index
    if let present(index) = declarations.constant_names.get(spelling) {
        if !visible_at(context.sources, scope, from, context.constants[*index].visibility) {
            throw CheckError(CheckPhase.Name, span, "constant is private")
        }
        return present(*index)
    }
    if let present(imported) = declarations.imports.get(spelling), let present(index) = imported.constant {
        if !imported.constant_exported && !inside_module(context.sources, from, scope) {
            throw CheckError(CheckPhase.Name, span, "import is private")
        }
        return present(index)
    }
    none
}

internal fn visible_nominal<region r>(read context: Context<region r>, scope: usize,
    read spelling: List<u8>, span: Span): NominalType? throws CheckError {
    let owner = read context.declarations[scope]
    let accessible = inside_module(context.sources, context.owner.module_index, scope)
    if let present(declared) = owner.type_names.get(spelling) {
        if !visible_at(context.sources, scope, context.owner.module_index, declared.visibility(context.declarations)) {
            throw CheckError(CheckPhase.Name, span, "type is private")
        }
        present(*declared)
    } else if let present(binding) = owner.imports.get(spelling) {
        if binding.nominal.is_present() && !accessible && !binding.nominal_exported {
            throw CheckError(CheckPhase.Name, span, "type import is private")
        }
        binding.nominal
    } else { none }
}

internal fn constructor_target<region r>(read context: Context<region r>, scope: usize,
    read spelling: List<u8>, span: Span): ProductId? throws CheckError {
    let owner = read context.declarations[scope]
    if scope == context.owner.module_index && spelling.as_slice() == b"Self",
        let present(substitutions) = owner.member_substitutions.get(context.owner.index),
        let present(found) = substitutions.get(spelling), let TypeIdentity.Named(Pointee.Product(product)) = *found {
        return present(product)
    }
    if owner.names.contains_key(spelling) || owner.constant_names.contains_key(spelling) { return none }
    if let present(binding) = owner.imports.get(spelling), binding.function.is_present() || binding.constant.is_present() { return none }
    match try visible_nominal(context, scope, spelling, span) {
        present(NominalType.Product(id)) => present(id),
        present(NominalType.Alias(id)) => {
            if let AliasState.Resolved(Pointee.Product(product)) = context.declarations[id.module_index].aliases[id.index].state {
                present(product)
            } else { none }
        },
        _ => none
    }
}

fn same_pointee(a: Pointee, b: Pointee): bool {
    a.identity_key() == b.identity_key()
}

internal fn same_type_identity(a: TypeIdentity, b: TypeIdentity): bool {
    match (a, b) {
        (TypeIdentity.Named(x), TypeIdentity.Named(y)) => same_pointee(x, y),
        (TypeIdentity.Optional(x), TypeIdentity.Optional(y)) => same_pointee(x, y),
        (TypeIdentity.Slice(x), TypeIdentity.Slice(y)) => same_pointee(x, y),
        (TypeIdentity.Pointer(ax, x), TypeIdentity.Pointer(ay, y)) => (ax as u32) == (ay as u32) && same_pointee(x, y),
        (TypeIdentity.Text, TypeIdentity.Text) | (TypeIdentity.Erased, TypeIdentity.Erased) => true,
        (TypeIdentity.ErasedView(x), TypeIdentity.ErasedView(y)) => x == y,
        (TypeIdentity.Store(x), TypeIdentity.Store(y)) => x.same(y),
        _ => false
    }
}

internal fn generated_constructor<region r>(read context: Context<region r>, nominal: ProductId?, span: Span,
    expected_value: ValueType? = none): ProductId? throws CheckError {
    if let present(target) = nominal {
        if context.declarations[target.module_index].constructors.contains_key(target.index) { throw unsupported(span) }
        var id = target
        if !context.declarations[target.module_index].products[target.index].parameters.is_empty(),
            let present(ValueType.Product(exp) | ValueType.RegionProduct(exp, _)) = expected_value,
            let present(app) = context.declarations[exp.module_index].products[exp.index].application.as_view(),
            app.origin.is(target) {
            id = exp
        }
        let owner = read context.declarations[context.owner.module_index]
        if id.is(target) && !context.declarations[target.module_index].products[target.index].parameters.is_empty() {
            let tpl = read context.declarations[target.module_index].products[target.index]
            let pcount = tpl.parameters.len()
            var wanted = List<TypeIdentity>()
            var all_found = true
            let subs_opt = owner.member_substitutions.get(context.owner.index)
            let hdr_idx = owner.parameter_owners[context.owner.index]
            let gen_opt = if !context.type_arguments.is_empty() && hdr_idx < owner.function_headers.len() {
                owner.function_headers[hdr_idx].generics.as_view()
            } else { none }
            for pi in 0usize..pcount {
                let pname = tpl.parameters[pi].name.as_slice()
                var matched: TypeIdentity? = none
                if let present(subs) = subs_opt, let present(ti) = subs.get(pname.to_vec()) { matched = present(*ti) }
                else if let present(gsig) = gen_opt {
                    for ni in 0usize..gsig.names.len() {
                        if gsig.names[ni].as_slice() == pname && ni < context.type_arguments.len() {
                            matched = present(match context.type_arguments[ni] {
                                GenericArgument.Named(pt) => TypeIdentity.Named(pt),
                                GenericArgument.Optional(pt) => TypeIdentity.Optional(pt),
                                GenericArgument.Slice(pt) => TypeIdentity.Slice(pt),
                                GenericArgument.Pointer(acc, pt) => TypeIdentity.Pointer(acc, pt),
                                GenericArgument.Erased(shape) => TypeIdentity.ErasedView(shape),
                                GenericArgument.Store(id) => TypeIdentity.Store(id),
                                GenericArgument.Text => TypeIdentity.Text,
                                _ => TypeIdentity.Named(Pointee.Scalar(Scalar.U8))
                            })
                            break
                        }
                    }
                }
                if let present(ti) = matched { wanted.push(ti) } else { all_found = false; break }
            }
            if !all_found && pcount == 1usize {
                var self_ti: TypeIdentity? = none
                if let present(subs) = subs_opt, let present(st) = subs.get(b"Self".to_vec()) {
                    self_ti = present(*st)
                } else if owner.interface_defaults.contains_key(context.owner.index) {
                    let fn_params = read owner.functions[context.owner.index].parameters
                    if !fn_params.is_empty() {
                        self_ti = if let present((p, _)) = context.types.store.product_place(fn_params[0usize]) { present(TypeIdentity.Named(Pointee.Product(p))) } else { match fn_params[0usize] {
                            DataType.Product(p) | DataType.ReadByteProduct(p) => present(TypeIdentity.Named(Pointee.Product(p))),
                            _ => none,
                        } }
                    }
                }
                if let present(st) = self_ti {
                    wanted.clear()
                    wanted.push(st)
                    all_found = true
                }
            }
            if all_found {
                let candidates = read context.declarations[target.module_index].products
                for ci in 0usize..candidates.len() {
                    if let present(app) = candidates[ci].application.as_view(),
                        app.origin.is(target) && app.arguments.len() == pcount {
                        var eq = true
                        for pi in 0usize..pcount {
                            if !same_type_identity(app.arguments[pi], wanted[pi]) { eq = false; break }
                        }
                        if eq { id = ProductId(target.module_index, ci); break }
                    }
                }
            }
        }
        if owner.interface_defaults.contains_key(context.owner.index) {
            let function = read owner.functions[context.owner.index]
            if !function.parameters.is_empty(), let DataType.Product(_) = function.parameters[0usize],
                let DataType.Product(result) = function.result,
                let present(application) = context.declarations[result.module_index].products[result.index].application.as_view(),
                application.origin.is(target) {
                id = result
            }
        }
        if !context.type_arguments.is_empty() {
            let header = read owner.function_headers[owner.parameter_owners[context.owner.index]]
            if let present(generic) = header.generics.as_view(),
                let present((origin, _)) = dependent_product_parts(generic.result), origin.is(target),
                let DataType.Product(result) = owner.functions[context.owner.index].result {
                id = result
            }
        }
        if has_byte_tail(context.layouts[id.module_index][id.index]) {
            throw CheckError(CheckPhase.Type, span, "cannot construct an unsized product by value")
        }
        let state = read context.layouts[id.module_index][id.index]
        if !state.value_eligible && state.region_field.is_none() && state.layout.is_none() &&
            !owned_product_value(context.declarations, context.layouts, id) { throw unsupported(span) }
        present(id)
    } else { none }
}

internal fn default_product<region r>(read context: Context<region r>, mut body: Body, origin: ProductId,
    span: Span): ProductId throws CheckError {
    let scope = context.owner.module_index
    if let present(id) = context.declarations[scope].product_applications.get(span.begin) { return *id }
    body.product_demand = present(ProductDemand.DefaultProduct(scope, origin, span))
    throw unsupported(span)
}

internal fn static_method_path<region r>(read context: Context<region r>, mut body: Body, callee: SyntaxNode,
    expected: ValueType? = none): FunctionDeclaration? throws CheckError {
    if !callee.kind.is(NodeKind.Field) { return none }
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let base = node(parsed, child(parsed, callee, 0u32))
    if try field_value_base(context, body, base) { return none }
    let (scope, owner) = if base.kind.is(NodeKind.Field) {
        (try module_target(context, body, node(parsed, child(parsed, base, 0u32)), base.span),
            node(parsed, child(parsed, base, 1u32)))
    } else { (context.owner.module_index, base) }
    let spelling = try name(bytes, parsed, owner)
    let member = node(parsed, child(parsed, callee, 1u32))
    var product = try constructor_target(context, scope, spelling, owner.span)
    if scope == context.owner.module_index {
        let declarations = read context.declarations[scope]
        if let present(substitutions) = declarations.member_substitutions.get(context.owner.index),
            let present(found) = substitutions.get(spelling), let TypeIdentity.Named(Pointee.Product(actual)) = *found {
            product = present(actual)
        } else if !context.type_arguments.is_empty() {
            let header = read declarations.function_headers[declarations.parameter_owners[context.owner.index]]
            if let present(generic) = header.generics.as_view() {
                for slot in 0usize..generic.names.len() {
                    if generic.names[slot] == spelling,
                        let GenericArgument.Named(Pointee.Product(actual)) = context.type_arguments[slot] {
                        product = present(actual)
                    }
                }
            }
        }
    }
    if let present(origin) = product {
        let parameters = read context.declarations[origin.module_index].products[origin.index].parameters
        let actual = if super.super.all_default_parameters(parameters) {
            if let present(ValueType.Product(exp) | ValueType.RegionProduct(exp, _)) = expected,
                let present(app) = context.declarations[exp.module_index].products[exp.index].application.as_view(),
                app.origin.is(origin) { exp }
            else { try default_product(context, mut body, origin, owner.span) }
        } else if !parameters.is_empty() {
            (try generated_constructor(context, product, owner.span, expected)).or_panic()
        } else { origin }
        if let present(method) = try inherent_method_declaration(context, InherentOwner.Product(actual), member, false) {
            return present(method)
        }
        let method_name = try name(bytes, parsed, member)
        if super.super.generics.materialization.has_generic_extension_member(context.sources, context.declarations,
            context.package_mounts, context.libraries, actual, method_name, false) {
            body.product_demand = present(ProductDemand.GenericMethod(actual, take method_name, callee.span))
            throw unsupported(callee.span)
        }
    }
    if scope == context.owner.module_index && spelling.as_slice() == b"Self" && product.is_none() &&
        !body.required_constant && !context.declarations[scope].member_substitutions.contains_key(context.owner.index) {
        let entry = context.declarations[scope].parameter_owners[context.owner.index]
        if entry < context.declarations[scope].function_headers.len(),
            context.declarations[scope].function_headers[entry].method_receiver.is_none() &&
            context.declarations[scope].function_headers[entry].constructor.is_none() {
            throw CheckError(CheckPhase.Name, callee.span, "'Self' is only available inside a type or extend body")
        }
    }
    try static_method_declaration(context, scope, spelling, owner.span, member)
}

internal fn static_method_declaration<region r>(read context: Context<region r>, scope: usize, read spelling: List<u8>,
    span: Span, member: SyntaxNode): FunctionDeclaration? throws CheckError {
    if (try constant_target(context, scope, spelling, span)).is_present() { return none }
    if let present(scalar) = primitive_scalar(spelling.as_slice()) {
        return try inherent_method_declaration(context, InherentOwner.Scalar(scalar), member, false)
    }
    let present(nominal) = try visible_nominal(context, scope, spelling, span) else { return none }
    match nominal {
        NominalType.Product(product) => try inherent_method_declaration(context, InherentOwner.Product(product), member, false),
        NominalType.Enumeration(id) => try inherent_method_declaration(context, InherentOwner.Enumeration(id), member, false),
        _ => none
    }
}

internal fn inherent_method_declaration<region r>(read context: Context<region r>, owner: InherentOwner,
    member: SyntaxNode, instance: bool): FunctionDeclaration? throws CheckError {
    try visible_inherent_method(context.sources, context.declarations, context.owner.module_index, owner, member, instance)
}

internal fn visible_inherent_method(read sources: List<SourceModule>, read declarations: List<Declarations>,
    from: usize, owner: InherentOwner, member: SyntaxNode, instance: bool): FunctionDeclaration? throws CheckError {
    let source = source_file(sources, from)
    let (module_index, enumeration, index) = owner.identity()
    let key = (enumeration, index, try name(source.bytes.as_slice(), source.syntax, member))
    let present(method) = declarations[module_index].inherent_methods.get(key) else { return none }
    let header = read declarations[method.module_index].function_headers[method.index]
    if instance && header.method_receiver.is_none() { return none }
    if !visible_at(sources, method.module_index, from, header.visibility) {
        throw CheckError(CheckPhase.Name, member.span,
            if instance { "inherent instance method is private" } else { "inherent static method is private" })
    }
    present(*method)
}

internal fn inherent_instance_target<region r>(read context: Context<region r>, owner: InherentOwner,
    member: SyntaxNode): FunctionId? throws CheckError {
    let present(method) = try inherent_method_declaration(context, owner, member, true) else { return none }
    let present(index) = context.declarations[method.module_index].definition_ids[method.index] else { return none }
    present(FunctionId(method.module_index, index))
}

internal fn ref_cell_new_root<region r>(read context: Context<region r>, callee: SyntaxNode): List<u8>? throws CheckError {
    let parsed = read context.source.syntax
    if !callee.kind.is(NodeKind.Field) { return none }
    let member = node(parsed, child(parsed, callee, 1u32))
    let bytes = context.source.bytes.as_slice()
    if (try name(bytes, parsed, member)).as_slice() != b"new" { return none }
    let owner = node(parsed, child(parsed, callee, 0u32))
    try intrinsic_root(context, owner, b"RefCell", b"cell")
}
