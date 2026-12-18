import alloc.vec.{ List }
import nylon_foundation.Span
import nylon_syntax.{ NodeId, NodeKind, SyntaxNode }
import nylon_types.{ DataType, EffectPayload, EnumId, OutcomeType, Pointee, PointerAccess, ProductId, Scalar }
import nylon_types.TypeIdentity
import super.super.super.types.type_resolution.tuple_key_from_values
import super.super.super.interface_solving.interfaces
import super.super.super.{ BinaryProductDemand, Body, CheckError, CheckPhase, CheckReason, Context, FunctionDeclaration, GenericArgument, GenericSignature, NominalType, ProductDemand, ValueType, child, has_byte_tail, name, node, primitive_scalar, source_file, unsupported_reason }
import super.super.super.types.nominal_types.{ annotation_nominal, product_pointee, sourced_borrow }
import super.super.super.declaration.declaration_syntax.{ enumeration, parameter_annotation, thin_pointer_access }
import super.super.generic_bodies.body_helpers.{ generic_type_argument }
import super.super.super.resolution.name_lookup.{ same_type_identity }
import super.super.obligations.{ generic_obligations, require_concrete_bounds }
import super.super.super.checking.body_checking.expression
import super.super.super.checking.store_support.{ generic_arg_pointee, identity_to_generic_arg, scalar_to_store, store_product_id }
import super.escaping_closures.{ escaping_closure_key, escaping_closure_shape }

internal fn check_generic_apply_param<region r>(read context: Context<region r>, mut body: Body,
    declaration: FunctionDeclaration, read generic: GenericSignature, param_index: usize,
    argument: NodeId, reachable: bool, span: Span, mut inferred: List<GenericArgument?>): bool? throws CheckError {
    let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
    if param_index >= header.parameters.len() { return none }
    let decl_src = source_file(context.sources, declaration.module_index)
    let decl_parsed = read decl_src.syntax
    let decl_bytes = decl_src.bytes.as_slice()
    let pnode = node(decl_parsed, header.parameters[param_index])
    let ann = node(decl_parsed, child(decl_parsed, pnode, parameter_annotation(decl_parsed, pnode)))
    var target = ann
    var pointer_accesses = List<PointerAccess>()
    while target.kind.is(NodeKind.TypePointer) {
        pointer_accesses.push(try thin_pointer_access(decl_bytes, decl_parsed, target))
        target = node(decl_parsed, child(decl_parsed, target, 0u32))
    }
    if !target.kind.is(NodeKind.TypeApply) { return none }
    let head = node(decl_parsed, child(decl_parsed, target, 0u32))
    let decl_mounts = read context.package_mounts[context.sources[declaration.module_index].package_index]
    let success(present(NominalType.Product(origin))) = capture annotation_nominal(context.sources, context.declarations,
        decl_mounts, context.libraries, declaration.module_index, head) else { return none }
    let actual = try expression(context, mut body, argument, reachable)
    if let present(value) = actual {
        let matched_prod: ProductId? = if !pointer_accesses.is_empty() {
            var pointer: nylon_types.ThinPointer? = match value {
                ValueType.Store(atid) => context.types.store.thin_pointer_parts(atid),
                _ => none
            }
            var pointee: Pointee? = none
            for expected_acc in pointer_accesses.as_slice() {
                let present(current) = pointer else { break }
                if let PointerAccess.Mut = expected_acc, let PointerAccess.Read = current.access {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                }
                pointee = present(current.pointee)
                pointer = if let Pointee.Store(ptid) = current.pointee {
                    context.types.store.thin_pointer_parts(ptid)
                } else { none }
            }
            match pointee {
                present(Pointee.Product(p)) => present(p),
                present(Pointee.Store(ptid)) => store_product_id(context, ptid),
                _ => none
            }
        } else {
            match value {
                ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.RegionProduct(p, _) => present(p),
                ValueType.Store(tid) => store_product_id(context, tid),
                _ => none
            }
        }
        let present(prod) = matched_prod else {
            throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
        }
        let present(app) = context.declarations[prod.module_index].products[prod.index].application.as_view() else {
            throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
        }
        if !app.origin.is(origin) {
            throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
        }
        let arg_nodes = node(decl_parsed, child(decl_parsed, target, 1u32))
        var arg_pos = 0usize
        for pos in arg_nodes.children.begin..arg_nodes.children.end {
            let raw = node(decl_parsed, decl_parsed.children[pos as usize])
            if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
            if arg_pos >= app.arguments.len() { break }
            if let success(arg_ann) = capture generic_type_argument(decl_parsed, decl_parsed.children[pos as usize]),
                arg_ann.kind.is(NodeKind.TypeName) && arg_ann.children.end - arg_ann.children.begin == 1u32,
                let success(sp) = take capture name(decl_bytes, decl_parsed, node(decl_parsed, child(decl_parsed, arg_ann, 0u32))),
                let present(identity) = identity_to_generic_arg(context, app.arguments[arg_pos]) {
                for ni in 0usize..generic.names.len() {
                    if generic.names[ni].as_slice() == sp.as_slice() {
                        if let present(previous) = inferred[ni] {
                            if previous.key() != identity.key() {
                                throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                            }
                        } else {
                            try require_concrete_bounds(context, generic.bounds[ni], identity, span)
                            inferred[ni] = present(identity)
                        }
                        break
                    }
                }
            }
            arg_pos += 1usize
        }
    }
    present(actual.is_present())
}

// The identity a plain type name stands for in a generic signature: a generic
// parameter's argument, a scalar, or a nominal type.
fn unit_type_name_identity<region r>(read context: Context<region r>, declaration_module: usize,
    read generic: GenericSignature, read actual_types: [GenericArgument], annotation: SyntaxNode): TypeIdentity? {
    let decl_src = source_file(context.sources, declaration_module)
    let decl_parsed = read decl_src.syntax
    let decl_bytes = decl_src.bytes.as_slice()
    let decl_mounts = read context.package_mounts[context.sources[declaration_module].package_index]
    if annotation.children.end - annotation.children.begin == 1u32,
        let success(sp) = take capture name(decl_bytes, decl_parsed, node(decl_parsed, child(decl_parsed, annotation, 0u32))) {
        for ni in 0usize..generic.names.len() {
            if generic.names[ni].as_slice() == sp.as_slice() && ni < actual_types.len() {
                return actual_types[ni].find_identity(context.types.store)
            }
        }
        if let present(sc) = primitive_scalar(sp.as_slice()) {
            return present(TypeIdentity.Store(scalar_to_store(sc)))
        }
    }
    if let success(present(nom)) = capture annotation_nominal(context.sources, context.declarations,
        decl_mounts, context.libraries, declaration_module, annotation) {
        let found: TypeIdentity? = match nom {
            NominalType.Product(dp) => present(TypeIdentity.Store(context.types.store.product_data(dp).id())),
            NominalType.Enumeration(de) => present(TypeIdentity.Store(context.types.store.enumeration_data(de).id())),
            NominalType.Text => context.types.store.find_identity_text(),
            _ => none
        }
        return found
    }
    none
}

fn unit_projection_argument<region r>(read context: Context<region r>, declaration_module: usize,
    read generic: GenericSignature, read actual_types: [GenericArgument], annotation: SyntaxNode): Pointee? {
    if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32 {
        if let present(identity) = unit_type_name_identity(context, declaration_module, generic, actual_types, annotation) {
            return context.types.store.identity_pointee(identity)
        }
    } else if annotation.kind.is(NodeKind.TypeApply) {
        let (product, _, _) = resolve_unit_type_apply(context, declaration_module, generic, actual_types, annotation)
        if let present(id) = product { return present(Pointee.Product(id)) }
        let (enumeration, _, _) = resolve_unit_enum_apply(context, declaration_module, generic, actual_types, annotation)
        if let present(id) = enumeration { return present(Pointee.Enumeration(id)) }
    } else if annotation.kind.is(NodeKind.TypeProjection) ||
        annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 2u32 {
        if let present(dt) = projection_unit_result(context, declaration_module, generic, actual_types, annotation) {
            return present(context.types.store.pointee_form(dt.id()))
        }
    }
    none
}

pub parent fn resolve_unit_type_apply<region r>(read context: Context<region r>, declaration_module: usize,
    read generic: GenericSignature, read actual_types: [GenericArgument], target_node: SyntaxNode): (ProductId?, ProductId?, List<TypeIdentity>) {
    let decl_src = source_file(context.sources, declaration_module)
    let decl_parsed = read decl_src.syntax
    let decl_bytes = decl_src.bytes.as_slice()
    if !target_node.kind.is(NodeKind.TypeApply) { return (none, none, List<TypeIdentity>()) }
    let head = node(decl_parsed, child(decl_parsed, target_node, 0u32))
    let decl_mounts = read context.package_mounts[context.sources[declaration_module].package_index]
    let success(present(NominalType.Product(origin))) = capture annotation_nominal(context.sources, context.declarations,
        decl_mounts, context.libraries, declaration_module, head) else {
        return (none, none, List<TypeIdentity>())
    }
    let res_args = node(decl_parsed, child(decl_parsed, target_node, 1u32))
    var wanted = List<TypeIdentity>()
    for pos in res_args.children.begin..res_args.children.end {
        let raw = node(decl_parsed, decl_parsed.children[pos as usize])
        if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
        let success(arg_ann) = capture generic_type_argument(decl_parsed, decl_parsed.children[pos as usize]) else {
            return (none, none, List<TypeIdentity>())
        }
        var resolved_ti: TypeIdentity? = none
        if arg_ann.kind.is(NodeKind.TypeSlice) && arg_ann.children.end - arg_ann.children.begin == 1u32 {
            let elem = node(decl_parsed, child(decl_parsed, arg_ann, 0u32))
            if elem.kind.is(NodeKind.TypeApply) {
                let (inner_prod, inner_miss, inner_wanted) = resolve_unit_type_apply(context, declaration_module, generic, actual_types, elem)
                if let present(ip) = inner_prod {
                    resolved_ti = context.types.store.find_identity_slice(Pointee.Product(ip))
                } else if inner_miss.is_present() {
                    return (none, inner_miss, take inner_wanted)
                }
            } else if elem.kind.is(NodeKind.TypeName) {
                if elem.children.end - elem.children.begin == 1u32,
                    let success(sp) = capture name(decl_bytes, decl_parsed, node(decl_parsed, child(decl_parsed, elem, 0u32))) {
                    for ni in 0usize..generic.names.len() {
                        if generic.names[ni].as_slice() == sp.as_slice() && ni < actual_types.len() {
                            if let present(identity) = actual_types[ni].find_identity(context.types.store),
                                let present(pt) = context.types.store.identity_pointee(identity) {
                                resolved_ti = context.types.store.find_identity_slice(pt)
                            }
                            break
                        }
                    }
                    if resolved_ti.is_none(), let present(sc) = primitive_scalar(sp.as_slice()) {
                        resolved_ti = context.types.store.find_identity_slice(Pointee.Scalar(sc))
                    }
                }
                if resolved_ti.is_none(), let success(present(nominal)) = capture annotation_nominal(context.sources, context.declarations,
                    decl_mounts, context.libraries, declaration_module, elem) {
                    resolved_ti = match nominal {
                        NominalType.Product(product) => context.types.store.find_identity_slice(Pointee.Product(product)),
                        NominalType.Enumeration(enumeration) => context.types.store.find_identity_slice(Pointee.Enumeration(enumeration)),
                        _ => none
                    }
                }
            }
        } else if arg_ann.kind.is(NodeKind.TypeApply) {
            let (inner_prod, inner_miss, inner_wanted) = resolve_unit_type_apply(context, declaration_module, generic, actual_types, arg_ann)
            if let present(ip) = inner_prod {
                resolved_ti = present(TypeIdentity.Store(context.types.store.product_data(ip).id()))
            } else if inner_miss.is_present() {
                return (none, inner_miss, take inner_wanted)
            }
        } else if arg_ann.kind.is(NodeKind.TypeTuple) {
            // A tuple argument (`E<(G, TimedOut)>`) names the interned tuple product of its members.
            var key = List<u32>()
            for member_pos in arg_ann.children.begin..arg_ann.children.end {
                let member = node(decl_parsed, decl_parsed.children[member_pos as usize])
                var member_ti: TypeIdentity? = none
                if member.kind.is(NodeKind.TypeApply) {
                    let (member_prod, member_miss, member_wanted) = resolve_unit_type_apply(context, declaration_module, generic, actual_types, member)
                    if let present(mp) = member_prod {
                        member_ti = present(TypeIdentity.Store(context.types.store.product_data(mp).id()))
                    } else if member_miss.is_present() {
                        return (none, member_miss, take member_wanted)
                    }
                } else if member.kind.is(NodeKind.TypeName) {
                    member_ti = unit_type_name_identity(context, declaration_module, generic, actual_types, member)
                }
                let present(ti) = member_ti else { return (none, none, List<TypeIdentity>()) }
                key.push(ti.id().index)
            }
            if let present(tuple) = context.tuples.get(key) {
                resolved_ti = present(TypeIdentity.Store(context.types.store.product_data(*tuple).id()))
            }
        } else if arg_ann.kind.is(NodeKind.TypeName) {
            if arg_ann.children.end - arg_ann.children.begin == 1u32,
                let success(sp) = take capture name(decl_bytes, decl_parsed, node(decl_parsed, child(decl_parsed, arg_ann, 0u32))) {
                for ni in 0usize..generic.names.len() {
                    if generic.names[ni].as_slice() == sp.as_slice() && ni < actual_types.len() {
                        resolved_ti = actual_types[ni].find_identity(context.types.store)
                        break
                    }
                }
                if resolved_ti.is_none(), let present(sc) = primitive_scalar(sp.as_slice()) {
                    resolved_ti = present(TypeIdentity.Store(scalar_to_store(sc)))
                }
            }
            if resolved_ti.is_none(), let success(present(nom)) = capture annotation_nominal(context.sources, context.declarations,
                decl_mounts, context.libraries, declaration_module, arg_ann) {
                resolved_ti = match nom {
                    NominalType.Product(dp) => present(TypeIdentity.Store(context.types.store.product_data(dp).id())),
                    NominalType.Enumeration(de) => present(TypeIdentity.Store(context.types.store.enumeration_data(de).id())),
                    NominalType.Text => context.types.store.find_identity_text(),
                    _ => none
                }
            }
        }
        if let present(ti) = resolved_ti { wanted.push(ti) } else { return (none, none, List<TypeIdentity>()) }
    }
    if wanted.is_empty() {
        // A product generic only over regions is named by its own origin.
        let origin_header = read context.declarations[origin.module_index].products[origin.index]
        if origin_header.parameters.is_empty() && !origin_header.regions.is_empty() {
            return (present(origin), none, List<TypeIdentity>())
        }
        return (none, none, List<TypeIdentity>())
    }
    let origin_params = read context.declarations[origin.module_index].products[origin.index].parameters
    let orig_mounts = read context.package_mounts[context.sources[origin.module_index].package_index]
    if wanted.len() < origin_params.len() {
        var extra = List<TypeIdentity>()
        var defaults_ok = true
        for pi in wanted.len()..origin_params.len() {
            let present(def_node) = origin_params[pi].default_type else { defaults_ok = false; break }
            if let success(pt) = capture product_pointee(context.sources, context.declarations, orig_mounts,
                context.libraries, origin.module_index, none, def_node) {
                let dt_opt = match pt {
                    Pointee.Scalar(sc) => present(TypeIdentity.Store(scalar_to_store(sc))),
                    Pointee.Product(dp) => present(TypeIdentity.Store(context.types.store.product_data(dp).id())),
                    Pointee.Enumeration(de) => present(TypeIdentity.Store(context.types.store.enumeration_data(de).id())),
                    _ => none
                }
                if let present(dti) = dt_opt { extra.push(dti) } else { defaults_ok = false; break }
            } else { defaults_ok = false; break }
        }
        if defaults_ok {
            for ei in 0usize..extra.len() { let item = extra[ei]; wanted.push(item) }
        }
    }
    let candidates = read context.declarations[origin.module_index].products
    for ci in 0usize..candidates.len() {
        if let present(app) = candidates[ci].application.as_view(),
            app.origin.is(origin) && app.arguments.len() == wanted.len() {
            var eq = true
            for wi in 0usize..wanted.len() {
                if !same_type_identity(app.arguments[wi], wanted[wi]) { eq = false; break }
            }
            if eq { return (present(ProductId(origin.module_index, ci)), none, List<TypeIdentity>()) }
        }
    }
    for ci in 0usize..candidates.len() {
        if let present(app) = candidates[ci].application.as_view(),
            app.origin.is(origin) && app.arguments.len() >= wanted.len() {
            var eq = true
            for wi in 0usize..wanted.len() {
                if !same_type_identity(app.arguments[wi], wanted[wi]) { eq = false; break }
            }
            if eq { return (present(ProductId(origin.module_index, ci)), none, List<TypeIdentity>()) }
        }
    }
    (none, present(origin), take wanted)
}

fn resolve_unit_enum_apply<region r>(read context: Context<region r>, declaration_module: usize,
    read generic: GenericSignature, read actual_types: [GenericArgument], target_node: SyntaxNode): (EnumId?, EnumId?, List<TypeIdentity>) {
    let decl_src = source_file(context.sources, declaration_module)
    let decl_parsed = read decl_src.syntax
    let decl_bytes = decl_src.bytes.as_slice()
    if !target_node.kind.is(NodeKind.TypeApply) { return (none, none, List<TypeIdentity>()) }
    let head = node(decl_parsed, child(decl_parsed, target_node, 0u32))
    let decl_mounts = read context.package_mounts[context.sources[declaration_module].package_index]
    let success(present(NominalType.Enumeration(origin))) = capture annotation_nominal(context.sources, context.declarations,
        decl_mounts, context.libraries, declaration_module, head) else {
        return (none, none, List<TypeIdentity>())
    }
    let res_args = node(decl_parsed, child(decl_parsed, target_node, 1u32))
    var wanted = List<TypeIdentity>()
    for pos in res_args.children.begin..res_args.children.end {
        let raw = node(decl_parsed, decl_parsed.children[pos as usize])
        if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
        let success(arg_ann) = capture generic_type_argument(decl_parsed, decl_parsed.children[pos as usize]) else {
            return (none, none, List<TypeIdentity>())
        }
        var resolved_ti: TypeIdentity? = none
        if arg_ann.kind.is(NodeKind.TypeApply) {
            let (inner_prod, _, _) = resolve_unit_type_apply(context, declaration_module, generic, actual_types, arg_ann)
            if let present(ip) = inner_prod {
                resolved_ti = present(TypeIdentity.Store(context.types.store.product_data(ip).id()))
            }
        } else if arg_ann.kind.is(NodeKind.TypeName) {
            if arg_ann.children.end - arg_ann.children.begin == 1u32,
                let success(sp) = take capture name(decl_bytes, decl_parsed, node(decl_parsed, child(decl_parsed, arg_ann, 0u32))) {
                for ni in 0usize..generic.names.len() {
                    if generic.names[ni].as_slice() == sp.as_slice() && ni < actual_types.len() {
                        resolved_ti = actual_types[ni].find_identity(context.types.store)
                        break
                    }
                }
                if resolved_ti.is_none(), let present(sc) = primitive_scalar(sp.as_slice()) {
                    resolved_ti = present(TypeIdentity.Store(scalar_to_store(sc)))
                }
            }
            if resolved_ti.is_none(), let success(present(nom)) = capture annotation_nominal(context.sources, context.declarations,
                decl_mounts, context.libraries, declaration_module, arg_ann) {
                resolved_ti = match nom {
                    NominalType.Product(dp) => present(TypeIdentity.Store(context.types.store.product_data(dp).id())),
                    NominalType.Enumeration(de) => present(TypeIdentity.Store(context.types.store.enumeration_data(de).id())),
                    _ => none
                }
            }
        }
        if let present(ti) = resolved_ti { wanted.push(ti) } else { return (none, none, List<TypeIdentity>()) }
    }
    if wanted.is_empty() {
        // An enumeration generic only over regions is named by its own origin.
        let origin_header = read context.declarations[origin.module_index].enumerations[origin.index]
        if origin_header.parameters.is_empty() && !origin_header.regions.is_empty() {
            return (present(origin), none, List<TypeIdentity>())
        }
        return (none, none, List<TypeIdentity>())
    }
    let origin_params = read context.declarations[origin.module_index].enumerations[origin.index].parameters
    let orig_mounts = read context.package_mounts[context.sources[origin.module_index].package_index]
    if wanted.len() < origin_params.len() {
        var extra = List<TypeIdentity>()
        var defaults_ok = true
        for pi in wanted.len()..origin_params.len() {
            let present(def_node) = origin_params[pi].default_type else { defaults_ok = false; break }
            if let success(pt) = capture product_pointee(context.sources, context.declarations, orig_mounts,
                context.libraries, origin.module_index, none, def_node) {
                let dt_opt = match pt {
                    Pointee.Scalar(sc) => present(TypeIdentity.Store(scalar_to_store(sc))),
                    Pointee.Product(dp) => present(TypeIdentity.Store(context.types.store.product_data(dp).id())),
                    Pointee.Enumeration(de) => present(TypeIdentity.Store(context.types.store.enumeration_data(de).id())),
                    _ => none
                }
                if let present(dti) = dt_opt { extra.push(dti) } else { defaults_ok = false; break }
            } else { defaults_ok = false; break }
        }
        if defaults_ok {
            for ei in 0usize..extra.len() { let item = extra[ei]; wanted.push(item) }
        }
    }
    let candidates = read context.declarations[origin.module_index].enumerations
    for ci in 0usize..candidates.len() {
        if let present(app) = candidates[ci].application.as_view(),
            app.origin.is(origin) && app.arguments.len() == wanted.len() {
            var eq = true
            for wi in 0usize..wanted.len() {
                if !same_type_identity(app.arguments[wi], wanted[wi]) { eq = false; break }
            }
            if eq { return (present(EnumId(origin.module_index, ci)), none, List<TypeIdentity>()) }
        }
    }
    (none, present(origin), take wanted)
}

// The copy payload one argument of a deferred `Outcome<..>` annotation names at this call.
fn unit_annotation_payload<region r>(read context: Context<region r>, declaration_module: usize,
    read generic: GenericSignature, read actual_types: [GenericArgument], annotation: SyntaxNode): nylon_types.CopyPayload? {
    if annotation.kind.is(NodeKind.TypeApply) {
        let (matched, _, _) = resolve_unit_type_apply(context, declaration_module, generic, actual_types, annotation)
        if let present(p) = matched { return present(nylon_types.CopyPayload.Product(p)) }
        return none
    }
    if !annotation.kind.is(NodeKind.TypeName) { return none }
    let decl_src = source_file(context.sources, declaration_module)
    let decl_bytes = decl_src.bytes.as_slice()
    let spelling = read decl_bytes[annotation.span.begin as usize..annotation.span.end as usize]
    if let present(sc) = primitive_scalar(spelling) { return present(nylon_types.CopyPayload.Scalar(sc)) }
    for si in 0usize..generic.names.len() {
        if generic.names[si].as_slice() == spelling && si < actual_types.len() {
            let present(pt) = generic_arg_pointee(context.types.store, actual_types[si]) else { return none }
            return context.types.store.copy_payload(context.types.store.pointee_value_type(pt))
        }
    }
    let decl_mounts = read context.package_mounts[context.sources[declaration_module].package_index]
    if let success(present(NominalType.Product(p))) = capture annotation_nominal(context.sources, context.declarations,
        decl_mounts, context.libraries, declaration_module, annotation) {
        return present(nylon_types.CopyPayload.Product(p))
    }
    if let success(present(NominalType.Enumeration(e))) = capture annotation_nominal(context.sources, context.declarations,
        decl_mounts, context.libraries, declaration_module, annotation) {
        return present(nylon_types.CopyPayload.Enumeration(e))
    }
    none
}

// A result written `F.Assoc` or `F.(I).Assoc` over a generic parameter names the associated
// type of the argument's implementation of the bound interface that declares `Assoc`.
pub parent fn projection_unit_result<region r>(read context: Context<region r>, declaration_module: usize,
    read generic: GenericSignature, read actual_types: [GenericArgument], target_node: SyntaxNode): DataType? {
    let decl_src = source_file(context.sources, declaration_module)
    let decl_parsed = read decl_src.syntax
    let decl_bytes = decl_src.bytes.as_slice()
    let arity = target_node.children.end - target_node.children.begin
    var base_node = target_node
    var assoc_node = target_node
    var qualifier: interfaces.InterfaceId? = none
    var projected_base: Pointee? = none
    var supplied = List<Pointee>()
    if target_node.kind.is(NodeKind.TypeName) && arity == 2u32 {
        base_node = node(decl_parsed, child(decl_parsed, target_node, 0u32))
        assoc_node = node(decl_parsed, child(decl_parsed, target_node, 1u32))
    } else if target_node.kind.is(NodeKind.TypeProjection) && arity == 3u32 {
        let base = node(decl_parsed, child(decl_parsed, target_node, 0u32))
        if base.kind.is(NodeKind.TypeName) && base.children.end - base.children.begin == 1u32 {
            base_node = node(decl_parsed, child(decl_parsed, base, 0u32))
        } else if base.kind.is(NodeKind.TypeProjection) || base.kind.is(NodeKind.TypeName) && base.children.end - base.children.begin == 2u32 {
            if let present(dt) = projection_unit_result(context, declaration_module, generic, actual_types, base) {
                projected_base = present(context.types.store.pointee_form(dt.id()))
            } else { return none }
        } else if base.kind.is(NodeKind.TypeApply) {
            projected_base = unit_projection_argument(context, declaration_module, generic, actual_types, base)
            if projected_base.is_none() { return none }
        } else { return none }
        let iface = node(decl_parsed, child(decl_parsed, target_node, 1u32))
        let head = if iface.kind.is(NodeKind.TypeApply) { node(decl_parsed, child(decl_parsed, iface, 0u32)) } else { iface }
        let mounts = read context.package_mounts[context.sources[declaration_module].package_index]
        if let success(present(NominalType.Interface(found))) = capture annotation_nominal(context.sources, context.declarations,
            mounts, context.libraries, declaration_module, head) {
            qualifier = present(found)
        } else { return none }
        if iface.kind.is(NodeKind.TypeApply) {
            let arguments = node(decl_parsed, child(decl_parsed, iface, 1u32))
            for position in arguments.children.begin..arguments.children.end {
                let raw = node(decl_parsed, decl_parsed.children[position as usize])
                if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                let success(argument) = capture generic_type_argument(decl_parsed, decl_parsed.children[position as usize]) else { return none }
                let present(pointee) = unit_projection_argument(context, declaration_module, generic, actual_types, argument) else { return none }
                supplied.push(pointee)
            }
        }
        assoc_node = node(decl_parsed, child(decl_parsed, target_node, 2u32))
    } else { return none }
    let success(assoc_name) = take capture name(decl_bytes, decl_parsed, assoc_node) else { return none }
    var pointee = projected_base
    if pointee.is_none() {
        let success(base_name) = take capture name(decl_bytes, decl_parsed, base_node) else { return none }
        var slot_opt: usize? = none
        for ni in 0usize..generic.names.len() {
            if generic.names[ni].as_slice() == base_name.as_slice() { slot_opt = present(ni); break }
        }
        let present(slot) = slot_opt else { return none }
        if slot >= actual_types.len() || slot >= generic.bounds.len() { return none }
        pointee = generic_arg_pointee(context.types.store, actual_types[slot])
    }
    let present(pointee) = pointee else { return none }
    let target = match pointee {
        Pointee.Product(product) => interfaces.Target.Product(product),
        Pointee.Enumeration(enumeration) => interfaces.Target.Enumeration(enumeration),
        Pointee.Scalar(scalar) => interfaces.Target.Scalar(scalar),
        _ => { return none }
    }
    // An async body's future carries its exact output type.
    if let interfaces.Target.Product(product) = target, assoc_name.as_slice() == b"Output",
        let present(info) = context.declarations[product.module_index].coroutines.get(product.index) {
        return present(info.2)
    }
    if let present(contract) = qualifier {
        let table = read context.declarations[contract.module_index].interfaces
        if let success(assoc_slot) = capture table.associated_index(contract.index, assoc_name, target_node.span),
            let present(instance) = table.find_instance(contract.index, target, take supplied),
            table.deferred_associated_type(instance, assoc_slot).is_none() &&
            table.deferred_associated_default(instance, assoc_slot).is_none() {
            return present(table.associated_value_type(context.types.store, instance, assoc_slot))
        }
        return none
    }
    let success(base_name) = take capture name(decl_bytes, decl_parsed, base_node) else { return none }
    var slot_opt: usize? = none
    for ni in 0usize..generic.names.len() {
        if generic.names[ni].as_slice() == base_name.as_slice() { slot_opt = present(ni); break }
    }
    let present(slot) = slot_opt else { return none }
    for obligation in generic_obligations(generic.bounds[slot]) {
        let table = read context.declarations[obligation.contract.module_index].interfaces
        let success(assoc_slot) = capture table.associated_index(obligation.contract.index, assoc_name, target_node.span) else { continue }
        var positional = List<Pointee>()
        var valid = true
        for position in 0usize..obligation.positional.len() {
            if let present(concrete) = obligation.concrete_positional.get(position) {
                positional.push(*concrete)
            } else {
                let parameter = obligation.positional[position]
                if parameter == obligation.subject { positional.push(target.pointee()) }
                else if parameter < actual_types.len(), let present(identity) = actual_types[parameter].find_identity(context.types.store),
                    let present(argument) = context.types.store.identity_pointee(identity) {
                    positional.push(argument)
                } else { valid = false; break }
            }
        }
        if !valid { continue }
        let present(instance) = table.find_instance(obligation.contract.index, target, take positional) else { continue }
        if table.deferred_associated_type(instance, assoc_slot).is_present() ||
            table.deferred_associated_default(instance, assoc_slot).is_present() { continue }
        return present(table.associated_value_type(context.types.store, instance, assoc_slot))
    }
    none
}

pub parent fn unit_owner_product<region r>(read context: Context<region r>, declaration_module: usize, target: SyntaxNode): ProductId? {
    let parsed = read source_file(context.sources, declaration_module).syntax
    var current = target
    while (current.kind.is(NodeKind.TypeSources) || current.kind.is(NodeKind.TypeGroup) ||
        current.kind.is(NodeKind.TypePinned)) && current.children.end > current.children.begin {
        current = node(parsed, child(parsed, current, 0u32))
    }
    if !current.kind.is(NodeKind.TypeOwner) { return none }
    if let present(product) = context.declarations[declaration_module].product_applications.get(current.span.begin) {
        return present(*product)
    }
    none
}

internal fn resolve_generic_unit_result<region r>(read context: Context<region r>, mut body: Body,
    declaration: FunctionDeclaration, read generic: GenericSignature, read actual_types: [GenericArgument],
    expected_value: ValueType?, span: Span, annotation: NodeId? = none): (DataType?, ValueType) throws CheckError {
    let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
    let decl_src = source_file(context.sources, declaration.module_index)
    let decl_parsed = read decl_src.syntax
    let decl_bytes = decl_src.bytes.as_slice()
    if annotation.is_none() && header.result.index == header.body.index {
        let shape = try escaping_closure_shape(context, declaration, generic, actual_types)
        match take shape {
            present((literal, result, names, types, captures, taking)) => {
                let key = escaping_closure_key(declaration.index, actual_types)
                if let present(found) = context.declarations[declaration.module_index].escaping_closures.get(key) {
                    if found.0.index == literal.index {
                        let dt = context.types.store.product_data(found.1)
                        return (present(dt), ValueType.Product(found.1))
                    }
                }
                var arguments = List<GenericArgument>()
                for arg in actual_types { arguments.push(arg) }
                body.product_demand = present(ProductDemand.EscapingClosure(declaration, literal, take arguments, take captures,
                    take names, take types, result, taking, span))
                throw unsupported_reason(span, CheckReason.UnsupportedGenericClosureDemand)
            },
            none => {}
        }
    }
    // The declared result, or another annotation of the same signature (its throws type).
    var res_id = if let present(annotated) = annotation { annotated } else { header.result }
    var res_node = node(decl_parsed, res_id)
    var is_optional = false
    if res_node.kind.is(NodeKind.TypeOptional) && res_node.children.end - res_node.children.begin == 1u32 {
        is_optional = true
        res_id = child(decl_parsed, res_node, 0u32)
        res_node = node(decl_parsed, res_id)
        while res_node.kind.is(NodeKind.TypeGroup) && res_node.children.end - res_node.children.begin == 1u32 {
            res_id = child(decl_parsed, res_node, 0u32)
            res_node = node(decl_parsed, res_id)
        }
    }
    let ptr_acc: PointerAccess? = if res_node.kind.is(NodeKind.TypePointer),
        let success(acc) = capture thin_pointer_access(decl_bytes, decl_parsed, res_node) {
        present(acc)
    } else { none }
    let target_node = if ptr_acc.is_present() { node(decl_parsed, child(decl_parsed, res_node, 0u32)) } else { res_node }
    var found_res: DataType? = none
    var missing_origin: ProductId? = none
    var missing_wanted = List<TypeIdentity>()
    var missing_enum_origin: EnumId? = none
    var missing_enum_wanted = List<TypeIdentity>()
    if let present(product) = unit_owner_product(context, declaration.module_index, target_node) {
        found_res = present(context.types.store.product_data(product))
    } else if target_node.kind.is(NodeKind.TypeApply) {
        let (matched_prod, miss_org, miss_want) = resolve_unit_type_apply(context, declaration.module_index, generic, actual_types, target_node)
        if let present(prod) = matched_prod {
            if let present(acc) = ptr_acc {
                found_res = present(context.types.store.thin_pointer(nylon_types.ThinPointer(acc, Pointee.Product(prod))))
            } else {
                found_res = present(context.types.store.product_data(prod))
            }
        } else if miss_org.is_present() {
            missing_origin = miss_org
            missing_wanted = take miss_want
        } else if ptr_acc.is_none() {
            let (matched_enum, miss_eorg, miss_ewant) = resolve_unit_enum_apply(context, declaration.module_index, generic, actual_types, target_node)
            if let present(enum_id) = matched_enum {
                found_res = present(context.types.store.enumeration_data(enum_id))
            } else if miss_eorg.is_present() {
                missing_enum_origin = miss_eorg
                missing_enum_wanted = take miss_ewant
            }
        }
    } else if target_node.kind.is(NodeKind.TypeTuple) {
        var elems = List<ValueType>()
        var all_resolved = true
        for ei in target_node.children.begin..target_node.children.end {
            var en = node(decl_parsed, decl_parsed.children[ei as usize])
            while en.kind.is(NodeKind.TypeGroup) && en.children.end - en.children.begin == 1u32 {
                en = node(decl_parsed, child(decl_parsed, en, 0u32))
            }
            let e_ptr: PointerAccess? = if en.kind.is(NodeKind.TypePointer),
                let success(acc) = capture thin_pointer_access(decl_bytes, decl_parsed, en) {
                present(acc)
            } else { none }
            let e_target = if e_ptr.is_present() { node(decl_parsed, child(decl_parsed, en, 0u32)) } else { en }
            if e_target.kind.is(NodeKind.TypeApply) {
                let (m_prod, m_org, m_want) = resolve_unit_type_apply(context, declaration.module_index, generic, actual_types, e_target)
                if let present(prod) = m_prod {
                    if let present(acc) = e_ptr {
                        elems.push(ValueType.Store(context.types.store.thin_pointer(nylon_types.ThinPointer(acc, Pointee.Product(prod))).id()))
                    } else {
                        elems.push(ValueType.Product(prod))
                    }
                } else {
                    all_resolved = false
                    if m_org.is_present() { missing_origin = m_org; missing_wanted = take m_want }
                    break
                }
            } else if e_ptr.is_none() && e_target.kind.is(NodeKind.TypeOutcome) && e_target.children.end - e_target.children.begin == 2u32 {
                let out_args = node(decl_parsed, child(decl_parsed, e_target, 1u32))
                if out_args.children.end - out_args.children.begin != 2u32 { all_resolved = false; break }
                let ok_n = match capture generic_type_argument(decl_parsed, child(decl_parsed, out_args, 0u32)) {
                    success(n) => n,
                    failure(_) => { all_resolved = false; break }
                }
                let err_n = match capture generic_type_argument(decl_parsed, child(decl_parsed, out_args, 1u32)) {
                    success(n) => n,
                    failure(_) => { all_resolved = false; break }
                }
                var ok_cp: nylon_types.CopyPayload? = none
                if ok_n.kind.is(NodeKind.TypeApply) {
                    let (op, om, ow) = resolve_unit_type_apply(context, declaration.module_index, generic, actual_types, ok_n)
                    if let present(p) = op { ok_cp = present(nylon_types.CopyPayload.Product(p)) }
                    else if om.is_present() { missing_origin = om; missing_wanted = take ow }
                } else if ok_n.kind.is(NodeKind.TypeName) {
                    let osp = read decl_bytes[ok_n.span.begin as usize..ok_n.span.end as usize]
                    if let present(sc) = primitive_scalar(osp) { ok_cp = present(nylon_types.CopyPayload.Scalar(sc)) }
                    else if let success(present(NominalType.Product(p))) = capture annotation_nominal(context.sources, context.declarations,
                        context.package_mounts[context.sources[declaration.module_index].package_index], context.libraries, declaration.module_index, ok_n) {
                        ok_cp = present(nylon_types.CopyPayload.Product(p))
                    } else {
                        for si in 0usize..generic.names.len() {
                            if generic.names[si].as_slice() == osp && si < actual_types.len(),
                                let present(pt) = generic_arg_pointee(context.types.store, actual_types[si]) {
                                ok_cp = context.types.store.copy_payload(context.types.store.pointee_value_type(pt))
                                break
                            }
                        }
                    }
                }
                var err_cp: nylon_types.CopyPayload? = none
                if err_n.kind.is(NodeKind.TypeApply) {
                    let (ep, em, ew) = resolve_unit_type_apply(context, declaration.module_index, generic, actual_types, err_n)
                    if let present(p) = ep { err_cp = present(nylon_types.CopyPayload.Product(p)) }
                    else if em.is_present() { missing_origin = em; missing_wanted = take ew }
                } else if err_n.kind.is(NodeKind.TypeName) {
                    let esp = read decl_bytes[err_n.span.begin as usize..err_n.span.end as usize]
                    if let present(sc) = primitive_scalar(esp) { err_cp = present(nylon_types.CopyPayload.Scalar(sc)) }
                    else if let success(present(NominalType.Product(p))) = capture annotation_nominal(context.sources, context.declarations,
                        context.package_mounts[context.sources[declaration.module_index].package_index], context.libraries, declaration.module_index, err_n) {
                        err_cp = present(nylon_types.CopyPayload.Product(p))
                    }
                }
                if let present(oc) = ok_cp, let present(ec) = err_cp {
                    elems.push(ValueType.Outcome(OutcomeType(EffectPayload.Value(oc), EffectPayload.Value(ec))))
                } else { all_resolved = false; break }
            } else if e_ptr.is_none() && e_target.kind.is(NodeKind.TypeName) && e_target.children.end - e_target.children.begin == 1u32 {
                let sp = read decl_bytes[e_target.span.begin as usize..e_target.span.end as usize]
                if let present(sc) = primitive_scalar(sp) {
                    elems.push(ValueType.Concrete(sc))
                } else {
                    var matched_slot: usize? = none
                    for si in 0usize..generic.names.len() {
                        if generic.names[si].as_slice() == sp { matched_slot = present(si); break }
                    }
                    if let present(si) = matched_slot, si < actual_types.len(),
                        let present(pt) = generic_arg_pointee(context.types.store, actual_types[si]) {
                        elems.push(ValueType.from_data(context.types.store, context.types.store.pointee_value_type(pt)))
                    } else { all_resolved = false; break }
                }
            } else { all_resolved = false; break }
        }
        if all_resolved && !elems.is_empty() {
            if let present(key) = tuple_key_from_values(context.types.store, elems.as_slice()),
                let present(tid) = context.tuples.get(key) {
                found_res = present(context.types.store.product_data(*tid))
            } else {
                body.product_demand = present(ProductDemand.TupleExpr(declaration.module_index, res_id, take elems, span))
                throw unsupported_reason(span, CheckReason.UnsupportedGenericProductDemand)
            }
        }
    } else if !is_optional && ptr_acc.is_none() && target_node.kind.is(NodeKind.TypeOutcome) &&
        target_node.children.end - target_node.children.begin == 2u32 {
        // A written `Outcome<R, E>` result over a generic parameter was deferred as Unit.
        let out_args = node(decl_parsed, child(decl_parsed, target_node, 1u32))
        if out_args.children.end - out_args.children.begin == 2u32,
            let success(ok_n) = capture generic_type_argument(decl_parsed, child(decl_parsed, out_args, 0u32)),
            let success(err_n) = capture generic_type_argument(decl_parsed, child(decl_parsed, out_args, 1u32)),
            let present(ok_cp) = unit_annotation_payload(context, declaration.module_index, generic, actual_types, ok_n),
            let present(err_cp) = unit_annotation_payload(context, declaration.module_index, generic, actual_types, err_n) {
            let outcome = OutcomeType(EffectPayload.Value(ok_cp), EffectPayload.Value(err_cp))
            return (context.types.store.find_outcome_data(outcome), ValueType.Outcome(outcome))
        }
    }
    if found_res.is_none() && ptr_acc.is_none() {
        found_res = projection_unit_result(context, declaration.module_index, generic, actual_types, target_node)
    }
    if found_res.is_none() && !is_optional && ptr_acc.is_none() {
        // A borrowed nominal result (`mut T from r`, `read T from r`) is a place of that product.
        let mutable_borrow = (try sourced_borrow(decl_bytes, decl_parsed, res_node, b"mut")).is_present()
        let borrowed = if mutable_borrow { try sourced_borrow(decl_bytes, decl_parsed, res_node, b"mut") }
            else { try sourced_borrow(decl_bytes, decl_parsed, res_node, b"read") }
        if let present((payload, _)) = borrowed {
            var borrowed_product: ProductId? = none
            if payload.kind.is(NodeKind.TypeApply) {
                let (matched, _, _) = resolve_unit_type_apply(context, declaration.module_index, generic, actual_types, payload)
                borrowed_product = matched
            } else if payload.kind.is(NodeKind.TypeName),
                let success(present(NominalType.Product(p))) = capture annotation_nominal(context.sources, context.declarations,
                    context.package_mounts[context.sources[declaration.module_index].package_index], context.libraries, declaration.module_index, payload) {
                borrowed_product = present(p)
            }
            if borrowed_product.is_none(),
                let present(projected) = projection_unit_result(context, declaration.module_index, generic, actual_types, payload) {
                // `read F.(I).Assoc from r` over a generic parameter: a place of the projected type.
                let projected_pointee = context.types.store.pointee_form(projected.id())
                if let Pointee.Product(p) = projected_pointee { borrowed_product = present(p) }
                else if let present(place_tid) = context.types.store.find_place(projected_pointee,
                    if mutable_borrow { PointerAccess.Mut } else { PointerAccess.Read }) {
                    found_res = present(DataType.Store(place_tid))
                }
            }
            if let present(p) = borrowed_product {
                found_res = present(if mutable_borrow { context.types.store.place(Pointee.Product(p), PointerAccess.Mut) }
                    else if has_byte_tail(context.types.store, context.layouts[p.module_index][p.index]) { context.types.store.read_byte_product(p) }
                    else { context.types.store.place(Pointee.Product(p), PointerAccess.Read) })
            }
        }
    }
    if let present(resolved) = found_res {
        if is_optional {
            if let present(cp) = context.types.store.copy_payload(resolved) {
                if let present(opt_dt) = context.types.store.find_optional_data(cp) {
                    return (present(opt_dt), ValueType.from_result(context.types.store, opt_dt))
                }
                return (present(resolved), ValueType.Optional(cp))
            }
            if let present(opt_dt) = context.types.store.find_optional_data(nylon_types.CopyPayload.Store(resolved.id())) {
                return (present(opt_dt), ValueType.from_result(context.types.store, opt_dt))
            }
        }
        return (present(resolved), ValueType.from_result(context.types.store, resolved))
    }
    if let present(origin) = missing_origin {
        let origin_params = read context.declarations[origin.module_index].products[origin.index].parameters
        if missing_wanted.len() == 1usize {
            var trailing_defaults = origin_params.len() >= 1usize
            for pi in 1usize..origin_params.len() {
                if origin_params[pi].default_type.is_none() { trailing_defaults = false; break }
            }
            if trailing_defaults, let present(demand_arg) = identity_to_generic_arg(context, missing_wanted[0usize]) {
                body.product_demand = present(ProductDemand.UnaryDefault(origin, demand_arg, span))
                throw unsupported_reason(span, CheckReason.UnsupportedGenericProductDemand)
            }
        } else if missing_wanted.len() == 2usize && origin_params.len() == 2usize,
            let present(p1) = context.types.store.product_of(DataType.Store(missing_wanted[0usize].id())),
            let present(p2) = context.types.store.product_of(DataType.Store(missing_wanted[1usize].id())) {
            body.product_demand = present(ProductDemand.Binary(BinaryProductDemand(origin, p1, p2, span)))
            throw unsupported_reason(span, CheckReason.UnsupportedGenericProductDemand)
        } else if missing_wanted.len() >= 2usize && missing_wanted.len() <= origin_params.len() && {
            var defaults = true
            for pi in missing_wanted.len()..origin_params.len() {
                if origin_params[pi].default_type.is_none() { defaults = false; break }
            }
            defaults
        } {
            body.product_demand = present(ProductDemand.MultiGeneric(context.owner.module_index, origin, take missing_wanted, span))
            throw unsupported_reason(span, CheckReason.UnsupportedGenericProductDemand)
        }
    }
    if let present(eorigin) = missing_enum_origin {
        let eparams = read context.declarations[eorigin.module_index].enumerations[eorigin.index].parameters
        if missing_enum_wanted.len() == 1usize {
            var trailing_defaults = eparams.len() >= 1usize
            for pi in 1usize..eparams.len() {
                if eparams[pi].default_type.is_none() { trailing_defaults = false; break }
            }
            if trailing_defaults, let present(demand_arg) = identity_to_generic_arg(context, missing_enum_wanted[0usize]) {
                body.product_demand = present(ProductDemand.UnaryEnumDefault(eorigin, demand_arg, span))
                throw unsupported_reason(span, CheckReason.UnsupportedGenericEnumerationDemand)
            }
        } else if missing_enum_wanted.len() >= 2usize && missing_enum_wanted.len() <= eparams.len() && {
            var defaults = true
            for pi in missing_enum_wanted.len()..eparams.len() {
                if eparams[pi].default_type.is_none() { defaults = false; break }
            }
            defaults
        } {
            body.product_demand = present(ProductDemand.MultiGenericEnum(context.owner.module_index, eorigin, take missing_enum_wanted, span))
            throw unsupported_reason(span, CheckReason.UnsupportedGenericEnumerationDemand)
        }
    }
    if ptr_acc.is_none(), let present(ValueType.Product(exp)) = expected_value,
        context.declarations[exp.module_index].products[exp.index].application.is_present() {
        let dt = context.types.store.product_data(exp)
        return (present(dt), ValueType.from_result(context.types.store, dt))
    }
    let dt = DataType.from_scalar(Scalar.Unit)
    (present(dt), ValueType.from_result(context.types.store, dt))
}
