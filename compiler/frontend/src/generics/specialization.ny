import alloc.hash_map.{ Map, Set };
import alloc.vec.{ List, with_capacity };
import alloc.vec_deque.Deque;
import core.iter.Iterator;
import nylon_foundation.Span;
import nylon_syntax.{ NodeId, NodeKind, Parsed, SyntaxNode };
import nylon_types.{ DataType, EffectPayload, EnumId, FieldType, InlineHint, OutcomeType, Pointee, PointerAccess, ProductId, Scalar,
    SliceBacking, SliceElement };
import nylon_types.TypeIdentity;
import super.super.declaration.declaration_syntax.scalar_array_annotation;
import super.super.types.type_resolution.tuple_key_from_values;
import super.super.interface_solving.interfaces;
import super.super.{ BinaryProductDemand, Binding, Body, CallbackBound, CallbackOutput, CheckError, CheckPhase, CheckedPlace, ClosureCapture, ClosureCaptureSpec, ClosureDemand, Context, Declarations,
    DefaultArguments, DefinitionWork, Fact, Function, FunctionDeclaration, FunctionId, GenericArgument, GenericBounds, GenericSignature, GenericType,
    InherentOwner, MutArgument, NominalType, ProductDemand, ProductState, SourceModule, Specialization, SpecializationArguments, SpecializedEffect,
    ValueType, child, has_byte_tail, integer, name, node, owned_product_value, primitive_scalar, ref_cell_instance,
    ref_cell_payload, require_type, source_file, take_owned_place, unsupported };
import super.super.types.nominal_types.{ annotation_nominal, inherited_read_contract, product_pointee, read_product_type, signature_type,
    sourced_borrow, thin_pointee };
import super.super.declaration.declaration_syntax.{ contains_generic_parameter, enumeration, generic_parameter, parameter_annotation,
    parameter_default, required_parameter_count, thin_pointer_access };
import super.generic_bodies.{ dependent_product_parts, generic_type_argument, require_call_safety };
import super.super.resolution.name_lookup.{ function_target, module_target, same_type_identity, static_method_path };
import super.super.resolution.intrinsics.macro_reference_scope;
import super.applications.binary_product_key;
import super.obligations.{ dependent_copy_product, dependent_enum_instance, dependent_product_instance, dependent_product2_instance,
    generic_obligations, has_resolved_obligations, nominal_bound, require_all_concrete_bounds, require_concrete_bounds, typed_bound_method };
import super.super.checking.places.{ checked_fact, checked_place, ungroup };
import super.super.checking.body_checking.expression;
import super.super.checking.arguments.{ call_argument, call_argument_value, format_argument, optional_cell_argument, place_argument };
import super.super.checking.store_support.{ copy_payload_to_store_id, generic_arg_erased, generic_arg_is_slice, generic_arg_is_text, generic_arg_optional_payload, generic_arg_pointee, generic_arg_product, generic_arg_scalar, generic_arg_slice_element, identity_to_generic_arg, scalar_to_store, slice_element_to_pointee, store_enum_id, store_product_id, store_scalar, value_type_to_store_id };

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

fn resolve_unit_type_apply<region r>(read context: Context<region r>, declaration_module: usize,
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
fn projection_unit_result<region r>(read context: Context<region r>, declaration_module: usize,
    read generic: GenericSignature, read actual_types: [GenericArgument], target_node: SyntaxNode): DataType? {
    let decl_src = source_file(context.sources, declaration_module)
    let decl_parsed = read decl_src.syntax
    let decl_bytes = decl_src.bytes.as_slice()
    let arity = target_node.children.end - target_node.children.begin
    var base_node = target_node
    var assoc_node = target_node
    if target_node.kind.is(NodeKind.TypeName) && arity == 2u32 {
        base_node = node(decl_parsed, child(decl_parsed, target_node, 0u32))
        assoc_node = node(decl_parsed, child(decl_parsed, target_node, 1u32))
    } else if target_node.kind.is(NodeKind.TypeProjection) && arity == 3u32 {
        let base = node(decl_parsed, child(decl_parsed, target_node, 0u32))
        if !base.kind.is(NodeKind.TypeName) || base.children.end - base.children.begin != 1u32 { return none }
        base_node = node(decl_parsed, child(decl_parsed, base, 0u32))
        assoc_node = node(decl_parsed, child(decl_parsed, target_node, 2u32))
    } else { return none }
    let success(base_name) = take capture name(decl_bytes, decl_parsed, base_node) else { return none }
    let success(assoc_name) = take capture name(decl_bytes, decl_parsed, assoc_node) else { return none }
    var slot_opt: usize? = none
    for ni in 0usize..generic.names.len() {
        if generic.names[ni].as_slice() == base_name.as_slice() { slot_opt = present(ni); break }
    }
    let present(slot) = slot_opt else { return none }
    if slot >= actual_types.len() || slot >= generic.bounds.len() { return none }
    let present(pointee) = generic_arg_pointee(context.types.store, actual_types[slot]) else { return none }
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
    for obligation in generic_obligations(generic.bounds[slot]) {
        let table = read context.declarations[obligation.contract.module_index].interfaces
        let success(assoc_slot) = capture table.associated_index(obligation.contract.index, assoc_name, target_node.span) else { continue }
        let success(instance) = capture table.erasure_instance(obligation.contract.index, target, target_node.span) else { continue }
        if table.deferred_associated_type(instance, assoc_slot).is_present() ||
            table.deferred_associated_default(instance, assoc_slot).is_present() { continue }
        return present(table.associated_value_type(context.types.store, instance, assoc_slot))
    }
    none
}

fn unit_owner_product<region r>(read context: Context<region r>, declaration_module: usize, target: SyntaxNode): ProductId? {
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
                throw unsupported(span)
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
                throw unsupported(span)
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
                throw unsupported(span)
            }
        } else if missing_wanted.len() == 2usize && origin_params.len() == 2usize,
            let present(p1) = context.types.store.product_of(DataType.Store(missing_wanted[0usize].id())),
            let present(p2) = context.types.store.product_of(DataType.Store(missing_wanted[1usize].id())) {
            body.product_demand = present(ProductDemand.Binary(BinaryProductDemand(origin, p1, p2, span)))
            throw unsupported(span)
        } else if missing_wanted.len() >= 2usize && missing_wanted.len() <= origin_params.len() && {
            var defaults = true
            for pi in missing_wanted.len()..origin_params.len() {
                if origin_params[pi].default_type.is_none() { defaults = false; break }
            }
            defaults
        } {
            body.product_demand = present(ProductDemand.MultiGeneric(context.owner.module_index, origin, take missing_wanted, span))
            throw unsupported(span)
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
                throw unsupported(span)
            }
        } else if missing_enum_wanted.len() >= 2usize && missing_enum_wanted.len() <= eparams.len() && {
            var defaults = true
            for pi in missing_enum_wanted.len()..eparams.len() {
                if eparams[pi].default_type.is_none() { defaults = false; break }
            }
            defaults
        } {
            body.product_demand = present(ProductDemand.MultiGenericEnum(context.owner.module_index, eorigin, take missing_enum_wanted, span))
            throw unsupported(span)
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

internal fn escaping_closure_key(declaration: usize, read arguments: [GenericArgument]): (usize, List<(usize, usize, usize)>) {
    var keys = List<(usize, usize, usize)>()
    for argument in arguments { keys.push(argument.key()) }
    (declaration, take keys)
}

fn escaping_local_type(read bytes: [u8], read parsed: Parsed, root: NodeId, read spelling: List<u8>,
    read generic: GenericSignature, read arguments: [GenericArgument], read parameters: Map<List<u8>, usize>,
    read store: nylon_types.TypeStore, read declarations: List<Declarations>, owner: usize): DataType? throws CheckError {
    var pending = List<NodeId>()
    pending.push(root)
    while let present(current) = pending.pop() {
        let part = node(parsed, current)
        if part.kind.is(NodeKind.Binding) && part.children.end - part.children.begin >= 2u32 {
            let pattern = node(parsed, child(parsed, part, 0u32))
            if pattern.kind.is(NodeKind.Name), let success(found) = capture name(bytes, parsed, pattern), found == spelling {
                var value = child(parsed, part, 1u32)
                while node(parsed, value).kind.is(NodeKind.Group) || node(parsed, value).kind.is(NodeKind.Unary),
                    node(parsed, value).children.end > node(parsed, value).children.begin {
                    value = child(parsed, node(parsed, value), 0u32)
                }
                let item = node(parsed, value)
                if item.kind.is(NodeKind.Name), let success(found) = capture name(bytes, parsed, item),
                    let present(slot) = parameters.get(found), *slot < generic.parameters.len() {
                    let parameter = generic.parameters[*slot]
                    if let GenericType.Store(tid) = parameter, let present(index) = store.generic_param_slot(tid),
                        index < arguments.len(), let present(dt) = generic_value_argument(store, arguments[index]) { return present(dt) }
                    if let GenericType.Store(tid) = parameter, let present(index) = store.read_generic_param_slot(tid),
                        index < arguments.len(), let present(dt) = generic_value_argument(store, arguments[index]) { return present(dt) }
                    if let present(dt) = concrete_generic_type(store, parameter) { return present(dt) }
                } else if item.kind.is(NodeKind.Integer) {
                    let (scalar, _) = try integer(bytes, item.span)
                    return present(DataType.from_scalar(scalar.or(Scalar.I32)))
                } else if item.kind.is(NodeKind.Boolean) {
                    return present(DataType.from_scalar(Scalar.Bool))
                } else if item.kind.is(NodeKind.Character) {
                    return present(DataType.from_scalar(Scalar.Char))
                } else if item.kind.is(NodeKind.Call) && item.children.end > item.children.begin {
                    let callee = node(parsed, child(parsed, item, 0u32))
                    if callee.kind.is(NodeKind.Name), let success(found) = capture name(bytes, parsed, callee),
                        let present(nominal) = declarations[owner].type_names.get(found),
                        let NominalType.Product(product) = *nominal {
                        return present(store.product_data(product))
                    }
                }
                return none
            }
        }
        var pos = part.children.end
        while pos > part.children.begin {
            pos -= 1u32
            let child_node = parsed.children[pos as usize]
            pending.push(child_node)
        }
    }
    none
}

fn escaping_binding_initializer(read bytes: [u8], read parsed: Parsed, root: NodeId, read spelling: List<u8>): NodeId? throws CheckError {
    var pending = List<NodeId>()
    pending.push(root)
    while let present(current) = pending.pop() {
        let part = node(parsed, current)
        if part.kind.is(NodeKind.Binding) && part.children.end - part.children.begin >= 2u32 {
            let pattern = node(parsed, child(parsed, part, 0u32))
            if pattern.kind.is(NodeKind.Name), let success(found) = capture name(bytes, parsed, pattern), found == spelling {
                return present(child(parsed, part, 1u32))
            }
        }
        var pos = part.children.end
        while pos > part.children.begin {
            pos -= 1u32
            let child_node = parsed.children[pos as usize]
            pending.push(child_node)
        }
    }
    none
}

internal fn escaping_local_closure<region r>(read context: Context<region r>, mut body: Body, literal: NodeId): ProductDemand? throws CheckError {
    let owner = context.owner.module_index
    let index = context.owner.index
    if index >= context.declarations[owner].parameter_owners.len() { return none }
    let declaration = context.declarations[owner].parameter_owners[index]
    if declaration >= context.declarations[owner].function_headers.len() { return none }
    if context.declarations[owner].closure_envs.contains_key((index, literal.index)) { return none }
    let header = read context.declarations[owner].function_headers[declaration]
    if header.generics.is_present() || !node(context.source.syntax, header.declaration).kind.is(NodeKind.Function) { return none }
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let item = node(parsed, literal)
    let arity = item.children.end - item.children.begin
    if arity < 2u32 { return none }
    let modifier = node(parsed, child(parsed, item, 0u32))
    let offset = if modifier.kind.is(NodeKind.Modifier) { 1u32 } else { 0u32 }
    let taking = if modifier.kind.is(NodeKind.Modifier) {
        read bytes[modifier.span.begin as usize..modifier.span.end as usize] == b"take"
    } else { false }
    let parameters = node(parsed, child(parsed, item, offset))
    if !parameters.kind.is(NodeKind.Parameters) { return none }
    let root = child(parsed, item, arity - 1u32)
    if !node(parsed, root).kind.is(NodeKind.Block) { return none }
    var locals = Set<List<u8>>()
    var names = List<List<u8>>()
    var types = List<DataType>()
    for pos in parameters.children.begin..parameters.children.end {
        let param = node(parsed, parsed.children[pos as usize])
        if param.children.end == param.children.begin { return none }
        let spelling = try name(bytes, parsed, node(parsed, child(parsed, param, 0u32)))
        let _ = locals.insert(spelling.as_slice().to_vec())
        names.push(take spelling)
        let present(fact) = checked_fact(body, parsed.children[pos as usize]) else { return none }
        let present(value) = fact.scalar else { return none }
        let present(dt) = capture_data_type(context, mut body, value) else { return none }
        types.push(dt)
    }
    let result = if arity == offset + 3u32 {
        let annotation = node(parsed, child(parsed, item, offset + 1u32))
        try signature_type(context.types.store, context.sources, context.declarations, context.layouts, context.mounts,
            context.libraries, owner, annotation, true, true, false, true)
    } else if let present(fact) = checked_fact(body, root), let present(value) = fact.scalar,
        let present(dt) = capture_data_type(context, mut body, value) { dt }
    else { DataType.from_scalar(Scalar.Unit) }
    let (nodes, written) = consuming_scan_captures(bytes, parsed, root, take locals)
    var captures = List<ClosureCaptureSpec>()
    for ci in 0usize..nodes.len() {
        let spelling = read nodes[ci].0
        let id = nodes[ci].1
        let (value, binding) = if let present(found) = context.resolve(body, spelling) { (found.scalar, present(found.binding)) }
            else if let present(fact) = checked_fact(body, id), fact.scalar.is_present() { (fact.scalar, fact.binding) }
            else if let present(initializer) = try escaping_binding_initializer(bytes, parsed, header.body, spelling) {
                if node(parsed, initializer).kind.is(NodeKind.Closure) {
                    if let present(fact) = checked_fact(body, initializer), fact.scalar.is_present() { (fact.scalar, present(Binding.Local(0usize))) }
                    else { (present(ValueType.Closure(initializer)), present(Binding.Local(0usize))) }
                } else if let present(fact) = checked_fact(body, initializer) { (fact.scalar, present(Binding.Local(0usize))) }
                else { continue }
            } else { continue }
        let present(value) = value else { continue }
        var captured_value = value
        if !taking, let present(Binding.Local(_) | Binding.TakeLocal(_)) = binding {
            throw CheckError(CheckPhase.Region, node(parsed, id).span, "viewed source does not outlive the required region")
        }
        if let ValueType.Closure(inner) = captured_value, inner.index != literal.index {
            if let present(environment) = context.declarations[owner].closure_envs.get((index, inner.index)) {
                captured_value = ValueType.Product(environment.0)
            } else {
                let nested = try escaping_local_closure(context, mut body, inner)
                match take nested {
                    present(demand) => { return present(take demand) },
                    none => {}
                }
            }
        }
        let present(dt) = capture_data_type(context, mut body, captured_value) else { return none }
        if !taking && !context.types.store.is_copy(dt.id()) {
            throw CheckError(CheckPhase.Region, node(parsed, id).span, "viewed source does not outlive the required region")
        }
        let writable = written.contains(spelling) || taking
        captures.push(ClosureCaptureSpec(spelling.as_slice().to_vec(), dt, writable))
    }
    present(ProductDemand.EscapingClosure(FunctionDeclaration(owner, declaration), literal, List<GenericArgument>(),
        take captures, take names, take types, result, taking, item.span))
}

fn escaping_closure_shape<region r>(read context: Context<region r>, declaration: FunctionDeclaration,
    read generic: GenericSignature, read arguments: [GenericArgument]): (NodeId, DataType, List<List<u8>>, List<DataType>, List<ClosureCaptureSpec>, bool)? throws CheckError {
    let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
    let source = source_file(context.sources, declaration.module_index)
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    var cursor = header.body
    while node(parsed, cursor).kind.is(NodeKind.Block) && node(parsed, cursor).children.end > node(parsed, cursor).children.begin {
        let block = node(parsed, cursor)
        cursor = child(parsed, block, block.children.end - block.children.begin - 1u32)
        if node(parsed, cursor).kind.is(NodeKind.Return) && node(parsed, cursor).children.end > node(parsed, cursor).children.begin {
            cursor = child(parsed, node(parsed, cursor), 0u32)
        }
        if node(parsed, cursor).kind.is(NodeKind.Group) && node(parsed, cursor).children.end > node(parsed, cursor).children.begin {
            cursor = child(parsed, node(parsed, cursor), 0u32)
        }
    }
    let literal = node(parsed, cursor)
    if !literal.kind.is(NodeKind.Closure) { return none }
    let arity = literal.children.end - literal.children.begin
    if arity < 2u32 { return none }
    let modifier = node(parsed, child(parsed, literal, 0u32))
    let offset = if modifier.kind.is(NodeKind.Modifier) { 1u32 } else { 0u32 }
    let taking = if modifier.kind.is(NodeKind.Modifier) {
        read bytes[modifier.span.begin as usize..modifier.span.end as usize] == b"take"
    } else { false }
    let parameters = node(parsed, child(parsed, literal, offset))
    if !parameters.kind.is(NodeKind.Parameters) { return none }
    let root = child(parsed, literal, arity - 1u32)
    if !node(parsed, root).kind.is(NodeKind.Block) { return none }
    var locals = Set<List<u8>>()
    var names = List<List<u8>>()
    var types = List<DataType>()
    for pos in parameters.children.begin..parameters.children.end {
        let param = node(parsed, parsed.children[pos as usize])
        if param.children.end == param.children.begin { return none }
        let spelling = try name(bytes, parsed, node(parsed, child(parsed, param, 0u32)))
        let _ = locals.insert(spelling.as_slice().to_vec())
        names.push(take spelling)
        if param.children.end - param.children.begin < 2u32 { return none }
        let ty = node(parsed, child(parsed, param, 1u32))
        if let present(slot) = try generic_parameter(bytes, parsed, ty, generic.names), slot < arguments.len(),
            let present(dt) = generic_value_argument(context.types.store, arguments[slot]) { types.push(dt) }
        else {
            types.push(try signature_type(context.types.store, context.sources, context.declarations, context.layouts,
                context.package_mounts[context.sources[declaration.module_index].package_index], context.libraries,
                declaration.module_index, ty, true, false, false, true))
        }
    }
    let result = if arity == offset + 3u32 {
        let ty = node(parsed, child(parsed, literal, offset + 1u32))
        if let present(slot) = try generic_parameter(bytes, parsed, ty, generic.names), slot < arguments.len(),
            let present(dt) = generic_value_argument(context.types.store, arguments[slot]) { dt }
        else {
            try signature_type(context.types.store, context.sources, context.declarations, context.layouts,
                context.package_mounts[context.sources[declaration.module_index].package_index], context.libraries,
                declaration.module_index, ty, true, true, false, true)
        }
    } else { DataType.from_scalar(Scalar.Unit) }
    let (nodes, written) = consuming_scan_captures(bytes, parsed, root, take locals)
    var captures = List<ClosureCaptureSpec>()
    for ci in 0usize..nodes.len() {
        let spelling = read nodes[ci].0
        let id = nodes[ci].1
        let dt = if let present(slot) = context.declarations[declaration.module_index].parameters[declaration.index].get(spelling) {
            if *slot >= generic.parameters.len() || *slot >= header.parameters.len() { continue }
            let parameter = generic.parameters[*slot]
            if let GenericType.Store(tid) = parameter, let present(index) = context.types.store.generic_param_slot(tid),
                index < arguments.len(), let present(dt) = generic_value_argument(context.types.store, arguments[index]) { dt }
            else if let GenericType.Store(tid) = parameter, let present(index) = context.types.store.read_generic_param_slot(tid),
                index < arguments.len(), let present(dt) = generic_value_argument(context.types.store, arguments[index]) { dt }
            else if let present(dt) = concrete_generic_type(context.types.store, parameter) { dt }
            else { return none }
        } else if let present(dt) = try escaping_local_type(bytes, parsed, header.body, spelling, generic, arguments,
            context.declarations[declaration.module_index].parameters[declaration.index], context.types.store,
            context.declarations, declaration.module_index) { dt }
        else { continue }
        if !taking && !context.types.store.is_copy(dt.id()) { throw CheckError(CheckPhase.Region, node(parsed, id).span, "viewed source does not outlive the required region") }
        let writable = written.contains(spelling) || taking
        captures.push(ClosureCaptureSpec(spelling.as_slice().to_vec(), dt, writable))
    }
    present((cursor, result, take names, take types, take captures, taking))
}

internal fn concrete_generic_type(read store: nylon_types.TypeStore, value: GenericType): DataType? {
    if let GenericType.Store(id) = value {
        if store.is_symbolic_generic_type(id) { return none }
        if store.is_text_data(DataType.Store(id)) {
            return store.find_text_data(SliceBacking.Anonymous)
        }
        return present(DataType.Store(id))
    }
    none
}

fn concrete_generic_type_mut(mut store: nylon_types.TypeStore, value: GenericType): DataType? {
    if let GenericType.Store(id) = value {
        if store.is_symbolic_generic_type(id) { return none }
        if store.is_text_data(DataType.Store(id)) {
            return present(store.text_data(SliceBacking.Anonymous))
        }
        return present(DataType.Store(id))
    }
    none
}

fn substitute_pointer(read store: nylon_types.TypeStore, access: PointerAccess, argument: GenericArgument,
    read layouts: List<List<ProductState>>): DataType? {
    if let present(Pointee.Scalar(element)) = generic_arg_slice_element(store, argument), element.is(Scalar.U8) {
        return present(store.byte_slice_pointer(access))
    }
    if generic_arg_is_text(store, argument) {
        return present(store.byte_slice_pointer(access))
    }
    if let GenericArgument.Store(id) = argument, store.is_pointer(id) {
        if let present(found) = store.find_thin_pointer(nylon_types.ThinPointer(access, Pointee.Store(id))) {
            return present(DataType.Store(found))
        }
        return none
    }
    if let GenericArgument.DirectCallback(_) = argument {
        return present(store.thin_pointer(nylon_types.ThinPointer(access, Pointee.Scalar(Scalar.U8))))
    }
    let GenericArgument.Store(id) = argument else { return none }
    let target = if let present(elem) = store.identity_slice_element(TypeIdentity.Store(id)) {
        elem
    } else if let present(payload) = store.optional_payload_of(DataType.Store(id)) {
        Pointee.from_optional(payload)
    } else {
        store.pointee_form(id)
    }
    if !thin_pointee(store, target, layouts) { return none }
    present(store.thin_pointer(nylon_types.ThinPointer(access, target)))
}

internal fn substitute(read store: nylon_types.TypeStore, value: GenericType, read arguments: [GenericArgument], read layouts: List<List<ProductState>>): DataType? {
    match value {
        GenericType.ConstArray(element, slot, mode) => {
            let GenericArgument.Constant(scalar, count) = arguments[slot] else { return none }
            if scalar.integer_width() == 0u32 || count > usize.MAX as u128 ||
                (scalar.is_signed() && (count & (1u128 << (scalar.integer_width() - 1u32))) != 0u128) { return none }
            let array = nylon_types.ScalarArray(element, count as usize)
            if array.hosted_layout().is_none() { return none }
            if mode == 1u8 {
                if let present(found) = store.find_place(Pointee.Array(array), PointerAccess.Read) { present(DataType.Store(found)) } else { none }
            } else if mode == 2u8 {
                if let present(found) = store.find_place(Pointee.Array(array), PointerAccess.Mut) { present(DataType.Store(found)) } else { none }
            } else { store.find_array_data(array) }
        },
        GenericType.DirectCallback(slot, _) => match arguments[slot] {
            GenericArgument.Store(_) => generic_value_argument(store, arguments[slot]),
            _ => present(DataType.from_scalar(Scalar.Unit))
        },
        GenericType.Store(tid) => {
            if let present(index) = store.generic_param_slot(tid) {
                generic_value_argument(store, arguments[index])
            } else if let present(index) = store.read_generic_param_slot(tid) {
                readonly_generic_type(store, arguments[index], layouts)
            } else if let present((index, _)) = store.read_slice_generic_param_of(tid) {
                if let GenericArgument.Store(id) = arguments[index], let present(pt) = store.identity_pointee(TypeIdentity.Store(id)) {
                    if let Pointee.Store(inner_id) = pt {
                        store.find_backing_view(SliceBacking.Anonymous, SliceElement.Store(inner_id))
                    } else if let present(se) = SliceElement.from_pointee(pt) {
                        store.find_backing_view(SliceBacking.Anonymous, se)
                    } else { none }
                } else { none }
            } else if let present(index) = store.mut_generic_param_slot(tid) {
                mutable_generic_type(store, arguments[index], layouts)
            } else if let present((access, index)) = store.pointer_generic_param_of(tid) {
                substitute_pointer(store, access, arguments[index], layouts)
            } else if let present(index) = store.optional_generic_param_slot(tid) {
                let present(v) = generic_value_argument(store, arguments[index]) else { return none }
                let present(payload) = store.copy_payload(v) else { return none }
                store.find_optional_data(payload)
            } else {
                concrete_generic_type(store, value)
            }
        },
        GenericType.Outcome(index, error) => {
            let present(value) = generic_value_argument(store, arguments[index]) else { return none }
            let present(ok) = store.effect_payload(value) else { return none }
            store.find_outcome_data(OutcomeType(ok, error))
        },
        _ => concrete_generic_type(store, value)
    }
}

internal fn substitute_value(read store: nylon_types.TypeStore, value: GenericType, read arguments: [GenericArgument], read layouts: List<List<ProductState>>): ValueType? {
    match value {
        GenericType.ConstArray(element, slot, mode) => {
            let GenericArgument.Constant(scalar, count) = arguments[slot] else { return none }
            if scalar.integer_width() == 0u32 || count > usize.MAX as u128 ||
                (scalar.is_signed() && (count & (1u128 << (scalar.integer_width() - 1u32))) != 0u128) { return none }
            let array = nylon_types.ScalarArray(element, count as usize)
            if array.hosted_layout().is_none() { return none }
            if mode == 1u8 {
                let present(found) = store.find_place(Pointee.Array(array), PointerAccess.Read) else { return none }
                present(ValueType.from_data(store, DataType.Store(found)))
            } else if mode == 2u8 {
                let present(found) = store.find_place(Pointee.Array(array), PointerAccess.Mut) else { return none }
                present(ValueType.from_data(store, DataType.Store(found)))
            } else { present(ValueType.Array(array)) }
        },
        GenericType.Store(id) => {
            if let present((index, _)) = store.read_slice_generic_param_of(id) {
                if let GenericArgument.Store(arg_id) = arguments[index], let present(pt) = store.identity_pointee(TypeIdentity.Store(arg_id)) {
                    if let Pointee.Store(inner_id) = pt {
                        present(ValueType.TrackedSlice(SliceElement.Store(inner_id), SliceBacking.Anonymous))
                    } else if let present(se) = SliceElement.from_pointee(pt) {
                        present(ValueType.TrackedSlice(se, SliceBacking.Anonymous))
                    } else { none }
                } else { none }
            } else if let present(index) = store.optional_generic_param_slot(id) {
                let present(v) = generic_value_argument(store, arguments[index]) else { return none }
                let present(payload) = store.copy_payload(v) else { return none }
                present(ValueType.Optional(payload))
            } else if let present(index) = store.generic_param_slot(id) {
                if let present(dt) = generic_value_argument(store, arguments[index]) {
                    present(ValueType.from_data(store, dt))
                } else if let present(cp) = generic_arg_optional_payload(store, arguments[index]) {
                    present(ValueType.Optional(cp))
                } else { none }
            } else if store.is_symbolic_generic_type(id) {
                if let present(dt) = substitute(store, value, arguments, layouts) {
                    present(ValueType.from_data(store, dt))
                } else { none }
            } else {
                let dt = DataType.Store(id)
                if store.is_text_data(dt) { present(ValueType.Text(SliceBacking.Static)) }
                else { present(ValueType.from_data(store, dt)) }
            }
        },
        GenericType.Outcome(index, error) => {
            let ok = if let present(v) = generic_value_argument(store, arguments[index]) {
                let present(p) = store.effect_payload(v) else { return none }
                p
            } else if let present(cp) = generic_arg_optional_payload(store, arguments[index]) {
                EffectPayload.Optional(cp)
            } else { return none }
            present(ValueType.Outcome(OutcomeType(ok, error)))
        },
        _ => {
            if let present(dt) = substitute(store, value, arguments, layouts) {
                present(ValueType.from_data(store, dt))
            } else { none }
        }
    }
}

fn substitute_mut(mut store: nylon_types.TypeStore, value: GenericType, read arguments: [GenericArgument], read layouts: List<List<ProductState>>): DataType? {
    match value {
        GenericType.ConstArray(element, slot, mode) => {
            let GenericArgument.Constant(scalar, count) = arguments[slot] else { return none }
            if scalar.integer_width() == 0u32 || count > usize.MAX as u128 ||
                (scalar.is_signed() && (count & (1u128 << (scalar.integer_width() - 1u32))) != 0u128) { return none }
            let array = nylon_types.ScalarArray(element, count as usize)
            if array.hosted_layout().is_none() { return none }
            present(if mode == 1u8 { store.ensure_place(Pointee.Array(array), PointerAccess.Read) }
                else if mode == 2u8 { store.ensure_place(Pointee.Array(array), PointerAccess.Mut) } else { store.array_data(array) })
        },
        GenericType.Store(tid) => {
            if let present(index) = store.generic_param_slot(tid) {
                generic_value_argument_mut(mut store, arguments[index])
            } else if let present(index) = store.read_generic_param_slot(tid) {
                readonly_generic_type_mut(mut store, arguments[index], layouts)
            } else if let present((index, _)) = store.read_slice_generic_param_of(tid) {
                if let GenericArgument.Store(id) = arguments[index], let present(pt) = store.identity_pointee(TypeIdentity.Store(id)) {
                    if let Pointee.Store(inner_id) = pt {
                        present(store.backing_view(SliceBacking.Anonymous, SliceElement.Store(inner_id)))
                    } else if let present(se) = SliceElement.from_pointee(pt) {
                        present(store.backing_view(SliceBacking.Anonymous, se))
                    } else { none }
                } else { none }
            } else if let present(index) = store.optional_generic_param_slot(tid) {
                let present(v) = generic_value_argument_mut(mut store, arguments[index]) else { return none }
                let present(payload) = store.copy_payload(v) else { return none }
                present(store.optional_data(payload))
            } else {
                substitute(store, value, arguments, layouts)
            }
        },
        GenericType.Outcome(index, error) => {
            let present(value) = generic_value_argument_mut(mut store, arguments[index]) else { return none }
            let present(ok) = store.effect_payload(value) else { return none }
            present(store.outcome_data(OutcomeType(ok, error)))
        },
        _ => substitute(store, value, arguments, layouts)
    }
}

internal fn generic_tuple_component<region r>(read context: Context<region r>, owner: usize,
    read generic: GenericSignature, component: SyntaxNode): GenericType throws CheckError {
    let source = source_file(context.sources, owner)
    if let present(slot) = try generic_parameter(source.bytes.as_slice(), source.syntax, component, generic.names) {
        if generic.bounds[slot].unsized {
            throw CheckError(CheckPhase.Type, component.span, "tuple component requires a sized type")
        }
        if generic.bounds[slot].callback.is_present() { throw unsupported(component.span) }
        return GenericType.Store(context.types.store.find_generic_param(slot).or_panic())
    }
    if component.kind.is(NodeKind.TypeOutcome) {
        let parsed = read source.syntax
        let arguments = node(parsed, child(parsed, component, 1u32))
        if arguments.children.end - arguments.children.begin != 2u32 { throw unsupported(component.span) }
        let ok_node = try generic_type_argument(parsed, child(parsed, arguments, 0u32))
        let err_node = try generic_type_argument(parsed, child(parsed, arguments, 1u32))
        if let present(slot) = try generic_parameter(source.bytes.as_slice(), parsed, ok_node, generic.names) {
            let err = try signature_type(context.types.store, context.sources, context.declarations, context.layouts,
                context.package_mounts[context.sources[owner].package_index], context.libraries, owner, err_node, true, false)
            let present(err_payload) = context.types.store.effect_payload(err) else { throw unsupported(err_node.span) }
            return GenericType.Outcome(slot, err_payload)
        }
    }
    if component.kind.is(NodeKind.TypeApply),
        let success(dp) = capture super.obligations.dependent_product_type(context.sources, context.declarations,
            context.package_mounts, context.libraries, owner, generic, component, true) {
        return dp
    }
    let resolved_comp = try signature_type(context.types.store, context.sources, context.declarations, context.layouts,
        context.package_mounts[context.sources[owner].package_index], context.libraries, owner, component, true, false)
    if context.types.store.is_ordering(resolved_comp) || context.types.store.read_atomic_of(resolved_comp).is_present() || context.types.store.byte_slice_pointer_of(resolved_comp).is_present() {
        throw unsupported(component.span)
    }
    GenericType.Store(resolved_comp.id())
}

fn specialize_tuple_result<region r>(read context: Context<region r>, mut body: Body, owner: usize,
    read generic: GenericSignature, id: NodeId, read arguments: [GenericArgument]): DataType throws CheckError {
    let parsed = read source_file(context.sources, owner).syntax
    let tuple = node(parsed, id)
    let count = tuple.children.end - tuple.children.begin
    var components = with_capacity<ValueType>(count as usize)
    let decl_bytes = source_file(context.sources, owner).bytes.as_slice()
    for index in 0u32..count {
        let component = node(parsed, child(parsed, tuple, index))
        let resolved_vt = if component.kind.is(NodeKind.TypeOutcome) {
            let direct_dt: DataType? = if !(try contains_generic_parameter(decl_bytes, parsed, component, generic.names)),
                let success(dt) = capture signature_type(context.types.store, context.sources, context.declarations, context.layouts,
                    context.package_mounts[context.sources[owner].package_index], context.libraries, owner, component, true, false) {
                present(dt)
            } else { none }
            if let present(dt) = direct_dt {
                present(ValueType.from_data(context.types.store, dt))
            } else if component.children.end - component.children.begin == 2u32 {
                let out_args = node(parsed, child(parsed, component, 1u32))
                if out_args.children.end - out_args.children.begin != 2u32 { throw unsupported(component.span) }
                let ok_n = try generic_type_argument(parsed, child(parsed, out_args, 0u32))
                let err_n = try generic_type_argument(parsed, child(parsed, out_args, 1u32))
                var ok_cp: nylon_types.CopyPayload? = none
                var err_cp: nylon_types.CopyPayload? = none
                var miss_org: ProductId? = none
                var miss_want = List<TypeIdentity>()
                var miss_span = component.span
                if ok_n.kind.is(NodeKind.TypeApply) {
                    let (op, om, ow) = resolve_unit_type_apply(context, owner, generic, arguments, ok_n)
                    if let present(p) = op { ok_cp = present(nylon_types.CopyPayload.Product(p)) }
                    else if om.is_present() { miss_org = om; miss_want = take ow; miss_span = ok_n.span }
                } else if ok_n.kind.is(NodeKind.TypeName) {
                    let osp = read decl_bytes[ok_n.span.begin as usize..ok_n.span.end as usize]
                    if let present(sc) = primitive_scalar(osp) { ok_cp = present(nylon_types.CopyPayload.Scalar(sc)) }
                    else if let success(present(NominalType.Product(p))) = capture annotation_nominal(context.sources, context.declarations,
                        context.package_mounts[context.sources[owner].package_index], context.libraries, owner, ok_n) {
                        ok_cp = present(nylon_types.CopyPayload.Product(p))
                    } else if let success(present(NominalType.Enumeration(e))) = capture annotation_nominal(context.sources, context.declarations,
                        context.package_mounts[context.sources[owner].package_index], context.libraries, owner, ok_n) {
                        ok_cp = present(nylon_types.CopyPayload.Enumeration(e))
                    } else {
                        for si in 0usize..generic.names.len() {
                            if generic.names[si].as_slice() == osp && si < arguments.len(),
                                let present(pt) = generic_arg_pointee(context.types.store, arguments[si]) {
                                ok_cp = context.types.store.copy_payload(context.types.store.pointee_value_type(pt))
                                break
                            }
                        }
                    }
                }
                if err_n.kind.is(NodeKind.TypeApply) {
                    let (ep, em, ew) = resolve_unit_type_apply(context, owner, generic, arguments, err_n)
                    if let present(p) = ep { err_cp = present(nylon_types.CopyPayload.Product(p)) }
                    else if em.is_present() && miss_org.is_none() { miss_org = em; miss_want = take ew; miss_span = err_n.span }
                } else if err_n.kind.is(NodeKind.TypeName) {
                    let esp = read decl_bytes[err_n.span.begin as usize..err_n.span.end as usize]
                    if let present(sc) = primitive_scalar(esp) { err_cp = present(nylon_types.CopyPayload.Scalar(sc)) }
                    else if let success(present(NominalType.Product(p))) = capture annotation_nominal(context.sources, context.declarations,
                        context.package_mounts[context.sources[owner].package_index], context.libraries, owner, err_n) {
                        err_cp = present(nylon_types.CopyPayload.Product(p))
                    } else if let success(present(NominalType.Enumeration(e))) = capture annotation_nominal(context.sources, context.declarations,
                        context.package_mounts[context.sources[owner].package_index], context.libraries, owner, err_n) {
                        err_cp = present(nylon_types.CopyPayload.Enumeration(e))
                    } else {
                        for si in 0usize..generic.names.len() {
                            if generic.names[si].as_slice() == esp && si < arguments.len(),
                                let present(pt) = generic_arg_pointee(context.types.store, arguments[si]) {
                                err_cp = context.types.store.copy_payload(context.types.store.pointee_value_type(pt))
                                break
                            }
                        }
                    }
                }
                if let present(oc) = ok_cp, let present(ec) = err_cp {
                    present(ValueType.Outcome(OutcomeType(EffectPayload.Value(oc), EffectPayload.Value(ec))))
                } else if let present(origin) = miss_org {
                    let origin_params = read context.declarations[origin.module_index].products[origin.index].parameters
                    if miss_want.len() == 1usize {
                        var trailing_defaults = origin_params.len() >= 1usize
                        for pi in 1usize..origin_params.len() {
                            if origin_params[pi].default_type.is_none() { trailing_defaults = false; break }
                        }
                        if trailing_defaults, let present(demand_arg) = identity_to_generic_arg(context, miss_want[0usize]) {
                            body.product_demand = present(ProductDemand.UnaryDefault(origin, demand_arg, miss_span))
                            throw unsupported(miss_span)
                        }
                    } else if miss_want.len() >= 2usize && miss_want.len() <= origin_params.len() {
                        body.product_demand = present(ProductDemand.MultiGeneric(context.owner.module_index, origin, take miss_want, miss_span))
                        throw unsupported(miss_span)
                    }
                    throw unsupported(miss_span)
                } else {
                    throw unsupported(component.span)
                }
            } else {
                throw unsupported(component.span)
            }
        } else if (component.kind.is(NodeKind.TypePointer) || component.kind.is(NodeKind.TypeApply)) &&
            (try contains_generic_parameter(decl_bytes, parsed, component, generic.names)) {
            let c_ptr: PointerAccess? = if component.kind.is(NodeKind.TypePointer),
                let success(acc) = capture thin_pointer_access(decl_bytes, parsed, component) {
                present(acc)
            } else { none }
            let c_target = if c_ptr.is_present() { node(parsed, child(parsed, component, 0u32)) } else { component }
            if c_target.kind.is(NodeKind.TypeApply) {
                let (m_prod, m_org, m_want) = resolve_unit_type_apply(context, owner, generic, arguments, c_target)
                if let present(prod) = m_prod {
                    if let present(acc) = c_ptr {
                        present(ValueType.Store(context.types.store.thin_pointer(nylon_types.ThinPointer(acc, Pointee.Product(prod))).id()))
                    } else {
                        present(ValueType.Product(prod))
                    }
                } else if let present(origin) = m_org {
                    let origin_params = read context.declarations[origin.module_index].products[origin.index].parameters
                    if m_want.len() == 1usize {
                        var trailing_defaults = origin_params.len() >= 1usize
                        for pi in 1usize..origin_params.len() {
                            if origin_params[pi].default_type.is_none() { trailing_defaults = false; break }
                        }
                        if trailing_defaults, let present(demand_arg) = identity_to_generic_arg(context, m_want[0usize]) {
                            body.product_demand = present(ProductDemand.UnaryDefault(origin, demand_arg, component.span))
                            throw unsupported(component.span)
                        }
                    } else if m_want.len() == 2usize && origin_params.len() == 2usize,
                        let present(p1) = context.types.store.product_of(DataType.Store(m_want[0usize].id())),
                        let present(p2) = context.types.store.product_of(DataType.Store(m_want[1usize].id())) {
                        body.product_demand = present(ProductDemand.Binary(BinaryProductDemand(origin, p1, p2, component.span)))
                        throw unsupported(component.span)
                    } else if m_want.len() >= 2usize && m_want.len() <= origin_params.len() && {
                        var defaults = true
                        for pi in m_want.len()..origin_params.len() {
                            if origin_params[pi].default_type.is_none() { defaults = false; break }
                        }
                        defaults
                    } {
                        body.product_demand = present(ProductDemand.MultiGeneric(context.owner.module_index, origin, take m_want, component.span))
                        throw unsupported(component.span)
                    }
                    throw unsupported(component.span)
                } else {
                    throw unsupported(component.span)
                }
            } else if let present(acc) = c_ptr,
                let present(slot) = try generic_parameter(decl_bytes, parsed, c_target, generic.names),
                slot < arguments.len(),
                let present(pt) = generic_arg_pointee(context.types.store, arguments[slot]) {
                present(ValueType.Store(context.types.store.thin_pointer(nylon_types.ThinPointer(acc, pt)).id()))
            } else {
                throw unsupported(component.span)
            }
        } else {
            let required = try generic_tuple_component(context, owner, generic, component)
            if let GenericType.DependentProduct(origin, slot) = required {
                let present(prod) = dependent_product_instance(context.declarations, origin, arguments[slot]) else {
                    body.product_demand = present(ProductDemand.UnaryDefault(origin, arguments[slot], component.span))
                    throw unsupported(component.span)
                }
                present(ValueType.Product(prod))
            } else {
                substitute_value(context.types.store, required, arguments, context.layouts)
            }
        }
        let ty = match resolved_vt {
            present(ValueType.Concrete(scalar)) => ValueType.Concrete(scalar),
            present(ValueType.Product(product)) => {
                if !context.layouts[product.module_index][product.index].value_eligible &&
                    !owned_product_value(context.types.store, context.declarations, context.layouts, product) {
                    throw unsupported(component.span)
                }
                ValueType.Product(product)
            },
            present(ValueType.Enumeration(id)) => {
                let enumeration = read context.declarations[id.module_index].enumerations[id.index]
                if !enumeration.copyable || !enumeration.value_eligible { throw unsupported(component.span) }
                ValueType.Enumeration(id)
            },
            present(ValueType.Outcome(outcome)) => ValueType.Outcome(outcome),
            present(ValueType.Optional(payload)) => ValueType.Optional(payload),
            present(ValueType.Store(id)) => {
                let dt = DataType.Store(id)
                if context.types.store.is_ordering(dt) || context.types.store.read_atomic_of(dt).is_present() || context.types.store.byte_slice_pointer_of(dt).is_present() {
                    throw unsupported(component.span)
                }
                ValueType.Store(id)
            },
            _ => { throw unsupported(component.span) }
        }
        components.push(ty)
    }
    if let present(key) = tuple_key_from_values(context.types.store, components.as_slice()),
        let present(product) = context.tuples.get(key) {
        return context.types.store.product_data(*product)
    }
    body.product_demand = present(ProductDemand.Tuple(owner, id, take components))
    throw unsupported(tuple.span)
}

fn generic_value_argument(read store: nylon_types.TypeStore, argument: GenericArgument): DataType? {
    match argument {
        GenericArgument.DirectCallback(_) => present(DataType.from_scalar(Scalar.Unit)),
        GenericArgument.Constant(_, _) => none,
        GenericArgument.Store(id) => {
            let ident = TypeIdentity.Store(id)
            if store.identity_is_text(ident) { store.find_text_data(SliceBacking.Anonymous) }
            else if let present(pt) = store.identity_slice_element(ident) {
                if let Pointee.Scalar(Scalar.U8) = pt { store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous) }
                else if let present(se) = SliceElement.from_pointee(pt) { store.find_backing_view(SliceBacking.Anonymous, se) }
                else { none }
            } else { present(DataType.Store(id)) }
        }
    }
}

fn generic_value_argument_mut(mut store: nylon_types.TypeStore, argument: GenericArgument): DataType? {
    match argument {
        GenericArgument.DirectCallback(_) => present(DataType.from_scalar(Scalar.Unit)),
        GenericArgument.Constant(_, _) => none,
        GenericArgument.Store(id) => {
            let ident = TypeIdentity.Store(id)
            if store.identity_is_text(ident) { present(store.text_data(SliceBacking.Anonymous)) }
            else if let present(pt) = store.identity_slice_element(ident) {
                if let Pointee.Scalar(Scalar.U8) = pt { present(store.tracked_slice(SliceElement.Byte, SliceBacking.Anonymous)) }
                else if let present(se) = SliceElement.from_pointee(pt) { present(store.backing_view(SliceBacking.Anonymous, se)) }
                else { none }
            } else { present(DataType.Store(id)) }
        }
    }
}

fn outcome_success_identity(read store: nylon_types.TypeStore, payload: EffectPayload, span: Span): GenericArgument throws CheckError {
    match payload {
        EffectPayload.Value(inner) =>
            if let present(tid) = copy_payload_to_store_id(store, inner) { GenericArgument.Store(tid) } else { throw unsupported(span) },
        EffectPayload.Optional(inner) =>
            if let present(dt) = store.find_optional_data(inner) { GenericArgument.Store(dt.id()) } else { throw unsupported(span) },
        EffectPayload.BorrowedBytes =>
            if let present(id) = store.find_identity_slice(Pointee.Scalar(Scalar.U8)) { GenericArgument.Store(id.id()) } else { throw unsupported(span) },
        EffectPayload.ByteSlicePointer(_) => throw unsupported(span)
    }
}

fn readonly_generic_type(read store: nylon_types.TypeStore, argument: GenericArgument, read layouts: List<List<ProductState>>): DataType? {
    let GenericArgument.Store(id) = argument else { return none }
    let ident = TypeIdentity.Store(id)
    if store.identity_is_text(ident) { return store.find_text_data(SliceBacking.Anonymous) }
    if let present(pt) = store.identity_slice_element(ident) {
        let present(element) = SliceElement.from_pointee(pt) else { return none }
        return store.find_backing_view(SliceBacking.Anonymous, element)
    }
    if store.erased_of(DataType.Store(id)).is_present() || store.optional_payload_of(DataType.Store(id)).is_present() {
        return present(DataType.Store(id))
    }
    if let present(scalar) = store_scalar(id) { return store.as_read_place(DataType.from_scalar(scalar)) }
    if let present(pid) = store.product_of(DataType.Store(id)) {
        let state = read layouts[pid.module_index][pid.index]
        if !state.read_eligible && !state.value_eligible && !has_byte_tail(store, state) && state.layout.is_none() { return none }
        return present(read_product_type(store, pid, state))
    }
    if let present(eid) = store.enumeration_of(DataType.Store(id)) {
        return present(store.place(Pointee.Enumeration(eid), PointerAccess.Read))
    }
    present(DataType.Store(id))
}

fn readonly_generic_type_mut(mut store: nylon_types.TypeStore, argument: GenericArgument, read layouts: List<List<ProductState>>): DataType? {
    let GenericArgument.Store(id) = argument else { return none }
    let ident = TypeIdentity.Store(id)
    if store.identity_is_text(ident) { return present(store.text_data(SliceBacking.Anonymous)) }
    if let present(pt) = store.identity_slice_element(ident) {
        let present(element) = SliceElement.from_pointee(pt) else { return none }
        return present(store.backing_view(SliceBacking.Anonymous, element))
    }
    readonly_generic_type(store, argument, layouts)
}

fn mutable_generic_type(read store: nylon_types.TypeStore, argument: GenericArgument, read layouts: List<List<ProductState>>): DataType? {
    let GenericArgument.Store(id) = argument else { return none }
    if let present(pid) = store.product_of(DataType.Store(id)) {
        let state = read layouts[pid.module_index][pid.index]
        if (!state.value_eligible && state.layout.is_none()) || has_byte_tail(store, state) { return none }
        return present(store.place(Pointee.Product(pid), PointerAccess.Mut))
    }
    present(DataType.Store(id))
}

fn readonly_generic_identity(read store: nylon_types.TypeStore, mut body: Body, value: ValueType): GenericArgument? {
    if let ValueType.Integer(_) = value, body.integers.known(value).is_none() {
        return present(GenericArgument.Store(nylon_types.store.records.TypeId.i32()))
    }
    if let ValueType.TrackedSlice(_, SliceBacking.Temporary(_)) = value { return none }
    if let present(tid) = value_type_to_store_id(store, body.integers, value) {
        present(GenericArgument.Store(tid))
    } else { none }
}

internal fn require_generic_bounds(read bounds: GenericBounds, unsized: bool, is_static: bool, span: Span): Unit throws CheckError {
    if unsized && !bounds.unsized {
        throw CheckError(CheckPhase.Type, span, "generic type argument must be sized")
    }
    if bounds.static_bound.is_present() && !is_static {
        throw CheckError(CheckPhase.Region, span, "viewed source does not outlive the required region")
    }
}

// A result whose application names the body's own parameters (`Wrap<(T, Flag)>`, `ExtractIf<region self, T, A, F>`)
// is deferred as Unit in the template's signature; a specialized body expects that application of its arguments.
internal fn specialized_body_result<region r>(read context: Context<region r>, declared: DataType): DataType {
    if !declared.is_scalar(Scalar.Unit) { return declared }
    let scope = read context.declarations[context.owner.module_index]
    if context.type_arguments.is_empty() && !scope.member_substitutions.contains_key(context.owner.index) { return declared }
    if context.owner.index >= scope.parameter_owners.len() { return declared }
    let origin = scope.parameter_owners[context.owner.index]
    if origin >= scope.function_headers.len() { return declared }
    let parsed = read context.source.syntax
    let annotation = node(parsed, scope.function_headers[origin].result)
    if !annotation.kind.is(NodeKind.TypeApply) { return declared }
    if let success(GenericArgument.Store(tid)) = capture generic_call_argument(context, annotation) {
        let candidate = DataType.Store(tid)
        // An application it cannot resolve comes back as a byte placeholder, which is no result.
        if !candidate.is_scalar(Scalar.U8) && !candidate.is_scalar(Scalar.Unit) &&
            context.types.store.product_of(candidate).is_present() { return candidate }
    }
    declared
}

internal fn generic_call_argument<region r>(read context: Context<region r>, annotation: SyntaxNode): GenericArgument throws CheckError {
    let owner = context.owner.module_index
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    if !context.type_arguments.is_empty() {
        let scope = read context.declarations[owner]
        let origin = scope.parameter_owners[context.owner.index]
        if origin < scope.function_headers.len(),
            let present(signature) = scope.function_headers[origin].generics.as_view(),
            let present(index) = try generic_parameter(bytes, parsed, annotation, signature.names) {
            return context.type_arguments[index]
        }
        // `F.Assoc` or `F.(I).Assoc` over a generic parameter: the argument's associated type.
        if origin < scope.function_headers.len(),
            let present(signature) = scope.function_headers[origin].generics.as_view(),
            let present(projected) = projection_unit_result(context, owner, signature, context.type_arguments, annotation) {
            return GenericArgument.Store(projected.id())
        }
    }
    if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32,
        let present(subs) = context.declarations[owner].member_substitutions.get(context.owner.index) {
        let sp = try name(bytes, parsed, node(parsed, child(parsed, annotation, 0u32)))
        if let present(ident) = subs.get(sp) {
            let present(arg) = identity_to_generic_arg(context, *ident) else { throw unsupported(annotation.span) }
            return arg
        }
    }
    if annotation.kind.is(NodeKind.TypeApply),
        context.declarations[owner].product_applications.get(annotation.span.begin).is_none() {
        let head = node(parsed, child(parsed, annotation, 0u32))
        if let success(present(nom)) = capture annotation_nominal(context.sources, context.declarations,
            context.mounts, context.libraries, owner, head) {
            let args_node = node(parsed, child(parsed, annotation, 1u32))
            var wanted = List<TypeIdentity>()
            var all_ok = true
            for ai in args_node.children.begin..args_node.children.end {
                let targ = node(parsed, parsed.children[ai as usize])
                if targ.kind.is(NodeKind.TypeRegionArgument) { continue }
                let inner = if targ.kind.is(NodeKind.TypeArgument) && targ.children.end - targ.children.begin == 1u32 {
                    node(parsed, child(parsed, targ, 0u32))
                } else { targ }
                var resolved_ti: TypeIdentity? = none
                if let success(arg) = capture generic_call_argument(context, inner) {
                    resolved_ti = arg.find_identity(context.types.store)
                }
                if let present(ti) = resolved_ti { wanted.push(ti) }
                else { all_ok = false; break }
            }
            if all_ok {
                match nom {
                    NominalType.Product(target) => {
                        let origin_params = read context.declarations[target.module_index].products[target.index].parameters
                        let orig_mounts = read context.package_mounts[context.sources[target.module_index].package_index]
                        if wanted.len() < origin_params.len() {
                            for pi in wanted.len()..origin_params.len() {
                                let present(def_node) = origin_params[pi].default_type else { all_ok = false; break }
                                if let success(pt) = capture product_pointee(context.sources, context.declarations, orig_mounts,
                                    context.libraries, target.module_index, none, def_node),
                                    let present(dti) = context.types.store.find_identity_named(pt) {
                                    wanted.push(dti)
                                } else { all_ok = false; break }
                            }
                        }
                        if all_ok && wanted.len() == origin_params.len() {
                            let candidates = read context.declarations[target.module_index].products
                            for ci in 0usize..candidates.len() {
                                if let present(app) = candidates[ci].application.as_view(),
                                    app.origin.is(target) && app.arguments.len() == wanted.len() {
                                    var eq = true
                                    for pi in 0usize..wanted.len() {
                                        if !same_type_identity(app.arguments[pi], wanted[pi]) { eq = false; break }
                                    }
                                    if eq { return GenericArgument.Store(context.types.store.product_data(ProductId(target.module_index, ci)).id()) }
                                }
                            }
                        }
                    },
                    NominalType.Enumeration(target) => {
                        let origin_params = read context.declarations[target.module_index].enumerations[target.index].parameters
                        let orig_mounts = read context.package_mounts[context.sources[target.module_index].package_index]
                        if wanted.len() < origin_params.len() {
                            for pi in wanted.len()..origin_params.len() {
                                let present(def_node) = origin_params[pi].default_type else { all_ok = false; break }
                                if let success(pt) = capture product_pointee(context.sources, context.declarations, orig_mounts,
                                    context.libraries, target.module_index, none, def_node),
                                    let present(dti) = context.types.store.find_identity_named(pt) {
                                    wanted.push(dti)
                                } else { all_ok = false; break }
                            }
                        }
                        if all_ok && wanted.len() == origin_params.len() {
                            let candidates = read context.declarations[target.module_index].enumerations
                            for ci in 0usize..candidates.len() {
                                if let present(app) = candidates[ci].application.as_view(),
                                    app.origin.is(target) && app.arguments.len() == wanted.len() {
                                    var eq = true
                                    for pi in 0usize..wanted.len() {
                                        if !same_type_identity(app.arguments[pi], wanted[pi]) { eq = false; break }
                                    }
                                    if eq { return GenericArgument.Store(context.types.store.enumeration_data(EnumId(target.module_index, ci)).id()) }
                                }
                            }
                        }
                    },
                    _ => {}
                }
            }
        }
        if context.declarations[owner].member_substitutions.contains_key(context.owner.index) || !context.type_arguments.is_empty() {
            throw unsupported(annotation.span)
        }
    }
    if annotation.kind.is(NodeKind.TypePointer) {
        if !context.declarations[owner].member_substitutions.contains_key(context.owner.index),
            context.type_arguments.is_empty(),
            let present(tid) = context.declarations[owner].typed_annotations.get(annotation.span.begin) {
            return GenericArgument.Store(*tid)
        }
        let acc = try thin_pointer_access(bytes, parsed, annotation)
        let inner = node(parsed, child(parsed, annotation, 0u32))
        if let success(GenericArgument.Store(inner_tid)) = capture generic_call_argument(context, inner) {
            let inner_pt = context.types.store.identity_pointee(TypeIdentity.Store(inner_tid)).or(Pointee.Store(inner_tid))
            if let present(found) = context.types.store.find_thin_pointer(nylon_types.ThinPointer(acc, inner_pt)) {
                return GenericArgument.Store(found)
            }
            if let present(found) = context.types.store.find_thin_pointer(nylon_types.ThinPointer(acc, Pointee.Store(inner_tid))) {
                return GenericArgument.Store(found)
            }
        }
        let pt = try product_pointee(context.sources, context.declarations, context.mounts, context.libraries, owner, none, inner)
        let present(found) = context.types.store.find_thin_pointer(nylon_types.ThinPointer(acc, pt)) else {
            throw unsupported(annotation.span)
        }
        return GenericArgument.Store(found)
    }
    if annotation.kind.is(NodeKind.TypeArray) {
        if let success(arr) = capture scalar_array_annotation(bytes, parsed, annotation),
            let present(DataType.Store(aid)) = context.types.store.find_array_data(arr) {
            return GenericArgument.Store(aid)
        }
        if let present(tid) = context.declarations[owner].typed_annotations.get(annotation.span.begin) {
            return GenericArgument.Store(*tid)
        }
    }
    if annotation.kind.is(NodeKind.TypeSlice) && annotation.children.end - annotation.children.begin == 1u32 {
        let element = node(parsed, child(parsed, annotation, 0u32))
        let pointee = try product_pointee(context.sources, context.declarations, context.mounts, context.libraries, owner, none, element)
        if let Pointee.Product(id) = pointee, has_byte_tail(context.types.store, context.layouts[id.module_index][id.index]) {
            throw CheckError(CheckPhase.Type, element.span, "slice element must be sized")
        }
        if let present(id) = context.types.store.find_identity_slice(pointee) {
            return GenericArgument.Store(id.id())
        }
        if let present(tid) = context.declarations[owner].typed_annotations.get(annotation.span.begin) {
            return GenericArgument.Store(*tid)
        }
        throw unsupported(element.span)
    }
    if annotation.kind.is(NodeKind.TypeOptional) {
        let inner = node(parsed, child(parsed, annotation, 0u32))
        let GenericArgument.Store(inner_id) = try generic_call_argument(context, inner) else {
            throw unsupported(inner.span)
        }
        let inner_ident = TypeIdentity.Store(inner_id)
        if context.types.store.identity_is_erased(inner_ident) || context.types.store.identity_is_text(inner_ident) ||
            context.types.store.identity_slice_element(inner_ident).is_present() {
            throw CheckError(CheckPhase.Type, inner.span, "Optional payload requires a sized type")
        }
        if nylon_types.store.layout.object_layout(context.types.store, inner_id).is_none() {
            throw CheckError(CheckPhase.Type, inner.span, "Optional payload requires a sized type")
        }
        if let present(pt) = context.types.store.identity_pointee(inner_ident) {
            let cp = if let Pointee.Optional(_) = pt {
                present(nylon_types.CopyPayload.Store(inner_id))
            } else {
                match capture super.super.types.type_resolution.copy_payload_from_pointee(pt, inner.span) {
                    success(payload) => present(payload),
                    failure(_) => none
                }
            }
            if let present(payload) = cp, let present(opt_id) = context.types.store.find_identity_optional(payload) {
                return GenericArgument.Store(opt_id.id())
            }
        }
        if let present(tid) = context.declarations[owner].typed_annotations.get(annotation.span.begin) {
            return GenericArgument.Store(*tid)
        }
        throw unsupported(inner.span)
    }
    if annotation.kind.is(NodeKind.TypeGroup) {
        return try generic_call_argument(context, node(parsed, child(parsed, annotation, 0u32)))
    }
    // A tuple naming the body's parameters (`(T, Flag)`) is the tuple of its resolved components.
    if annotation.kind.is(NodeKind.TypeTuple) && annotation.children.end > annotation.children.begin &&
        (!context.type_arguments.is_empty() || context.declarations[owner].member_substitutions.contains_key(context.owner.index)) {
        var components = List<ValueType>()
        for ci in annotation.children.begin..annotation.children.end {
            let component = try generic_call_argument(context, node(parsed, parsed.children[ci as usize]))
            let GenericArgument.Store(ctid) = component else { throw unsupported(annotation.span) }
            components.push(ValueType.from_data(context.types.store, DataType.Store(ctid)))
        }
        if let present(key) = tuple_key_from_values(context.types.store, components.as_slice()),
            let present(found) = context.tuples.get(key) {
            return GenericArgument.Store(context.types.store.product_data(*found).id())
        }
        throw unsupported(annotation.span)
    }
    if annotation.kind.is(NodeKind.TypeSources) || annotation.kind.is(NodeKind.TypeBorrow) {
        return GenericArgument.Store(context.types.store.thin_pointer_id(nylon_types.ThinPointer(PointerAccess.Read, Pointee.Scalar(Scalar.U8))))
    }
    if annotation.kind.is(NodeKind.TypeName) {
        if annotation.children.end - annotation.children.begin == 1u32,
            let present(scalar) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]) {
            return GenericArgument.Store(scalar_to_store(scalar))
        }
        if let present(NominalType.Text) = try annotation_nominal(context.sources, context.declarations, context.mounts,
            context.libraries, owner, annotation),
            let present(text_id) = context.types.store.find_identity_text() {
            return GenericArgument.Store(text_id.id())
        }
    }
    if let success(pt) = capture product_pointee(context.sources, context.declarations, context.mounts,
        context.libraries, owner, none, annotation),
        let present(found) = context.types.store.find_identity_named(pt) {
        return GenericArgument.Store(found.id())
    }
    if let present(tid) = context.declarations[owner].typed_annotations.get(annotation.span.begin) {
        return GenericArgument.Store(*tid)
    }
    let pt = try product_pointee(context.sources, context.declarations, context.mounts, context.libraries, owner, none, annotation)
    let present(found) = context.types.store.find_identity_named(pt) else { throw unsupported(annotation.span) }
    GenericArgument.Store(found.id())
}

internal fn type_query_annotation(read parsed: Parsed, callee: SyntaxNode, arguments: SyntaxNode): SyntaxNode throws CheckError {
    let types = node(parsed, child(parsed, callee, 1u32))
    if types.children.end - types.children.begin != 1u32 {
        throw CheckError(CheckPhase.Type, callee.span, "primitive operation requires one type argument")
    }
    if arguments.children.begin != arguments.children.end {
        throw CheckError(CheckPhase.Type, callee.span, "invalid primitive operation or operand types")
    }
    try generic_type_argument(parsed, child(parsed, types, 0u32))
}

internal fn named_type_identity<region r>(read context: Context<region r>, annotation: SyntaxNode): TypeIdentity throws CheckError {
    let present(identity) = (try generic_call_argument(context, annotation)).identity(context.types.store) else { throw unsupported(annotation.span) }
    identity
}

internal fn checked_type_identity<region r>(read context: Context<region r>, annotation: SyntaxNode): TypeIdentity throws CheckError {
    let identity = try named_type_identity(context, annotation)
    let eligible = if let present(id) = context.types.store.product_of(DataType.Store(identity.id())) {
        let layout = read context.layouts[id.module_index][id.index]
        layout.value_eligible || layout.region_field.is_present() || has_byte_tail(context.types.store, layout)
    } else if let present(id) = context.types.store.enumeration_of(DataType.Store(identity.id())) {
        let nominal = read context.declarations[id.module_index].enumerations[id.index]
        nominal.copyable && nominal.regions.is_empty() && !nominal.variants.is_empty()
    } else if let present(Pointee.Product(id)) = context.types.store.identity_slice_element(identity) {
        let layout = read context.layouts[id.module_index][id.index]
        layout.value_eligible || layout.region_field.is_present() || has_byte_tail(context.types.store, layout)
    } else if let present(Pointee.Enumeration(id)) = context.types.store.identity_slice_element(identity) {
        let nominal = read context.declarations[id.module_index].enumerations[id.index]
        nominal.copyable && nominal.regions.is_empty() && !nominal.variants.is_empty()
    } else { true }
    if !eligible { throw unsupported(annotation.span) }
    identity
}

internal fn static_argument<region r>(read context: Context<region r>, value: GenericArgument): bool {
    var pending = List<Pointee>()
    match take value {
        GenericArgument.Store(id) => {
            if generic_arg_erased(context.types.store, GenericArgument.Store(id)).is_present() { return false }
            if generic_arg_is_text(context.types.store, GenericArgument.Store(id)) { return true }
            if let present(elem) = context.types.store.identity_slice_element(TypeIdentity.Store(id)) {
                pending.push(elem)
            } else if let present(cp) = context.types.store.optional_payload_of(DataType.Store(id)) {
                pending.push(Pointee.from_optional(cp))
            } else if let present(pt) = context.types.store.identity_pointee(TypeIdentity.Store(id)) {
                pending.push(pt)
            } else {
                return !context.types.store.contains_views(id, true)
            }
        },
        GenericArgument.DirectCallback(_) | GenericArgument.Constant(_, _) => { return true }
    }
    var seen = Set<(usize, usize, usize)>()
    while let present(value) = pending.pop() {
        if !seen.insert(value.identity_key()) { continue }
        match value {
            Pointee.Optional(nylon_types.CopyPayload.Product(id)) => pending.push(Pointee.Product(id)),
            Pointee.Optional(nylon_types.CopyPayload.Enumeration(id)) => pending.push(Pointee.Enumeration(id)),
            Pointee.Optional(nylon_types.CopyPayload.ReadProduct(_)) => { return false },
            Pointee.Optional(nylon_types.CopyPayload.Store(id)) => {
                if context.types.store.contains_views(id, true) { return false }
            },
            Pointee.Scalar(_) => {},
            Pointee.Product(id) => {
                let header = read context.declarations[id.module_index].products[id.index]
                if !header.regions.is_empty() { return false }
                let store = read context.types.store
                for field in context.layouts[id.module_index][id.index].fields.as_slice() {
                    let ftid = field.field_type.id()
                    let dt = DataType.Store(ftid)
                    if let present((_, SliceBacking.Parameter(_))) = store.field_slice_of(field.field_type) { return false }
                    if let present(SliceBacking.Parameter(_)) = store.text_backing_of(dt) { return false }
                    if let present((_, _, PointerAccess.Read)) = store.field_region_product_of(field.field_type) { return false }
                    if store.is_mutable_region_bytes_field(field.field_type) { return false }
                    if let present(sub_p) = store.product_of(dt) {
                        pending.push(Pointee.Product(sub_p))
                    } else if let present(sub_e) = store.enumeration_of(dt) {
                        pending.push(Pointee.Enumeration(sub_e))
                    } else if let present(cp) = store.optional_payload_of(dt) {
                        match cp {
                            nylon_types.CopyPayload.Product(sub_p) => pending.push(Pointee.Product(sub_p)),
                            nylon_types.CopyPayload.Enumeration(sub_e) => pending.push(Pointee.Enumeration(sub_e)),
                            _ => {}
                        }
                    }
                }
            },
            Pointee.Enumeration(id) => {
                for variant in context.declarations[id.module_index].enumerations[id.index].variants.as_slice() {
                    for ty in variant.types.as_slice() {
                        if let present(id) = context.types.store.product_of(ty) {
                            pending.push(Pointee.Product(id))
                        } else if let present(id) = context.types.store.enumeration_of(ty) {
                            pending.push(Pointee.Enumeration(id))
                        } else if let present(payload) = context.types.store.optional_payload_of(ty) {
                            match payload {
                                nylon_types.CopyPayload.Product(id) =>
                                    pending.push(Pointee.Product(id)),
                                nylon_types.CopyPayload.Enumeration(id) =>
                                    pending.push(Pointee.Enumeration(id)),
                                _ => {}
                            }
                        }
                    }
                }
            },
            _ => {}
        }
    }
    true
}

fn consuming_place(read parsed: Parsed, read body: Body, argument: NodeId): bool {
    var id = argument
    loop {
        let item = node(parsed, id)
        if let present(fact) = body.expressions[id.index as usize - body.first] {
            match fact.binding {
                present(Binding.Local(_)) | present(Binding.Parameter(_)) => { return true },
                present(Binding.Constant(_)) => { return false },
                _ => {}
            }
        }
        if !(item.kind.is(NodeKind.Group) || item.kind.is(NodeKind.Field) || item.kind.is(NodeKind.Index)) {
            return false
        }
        id = child(parsed, item, 0u32)
    }
}

internal fn specialize_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    path: SyntaxNode, types: SyntaxNode, arguments: SyntaxNode, reachable: bool, capturing: bool,
    projecting: bool, expected_value: ValueType? = none): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let declaration = if let present(method) = try static_method_path(context, body, path) { method } else {
        var module_index = context.owner.module_index
        var identifier = path
        if path.kind.is(NodeKind.Field) {
            module_index = try module_target(context, body, node(parsed, child(parsed, path, 0u32)), path.span)
            identifier = node(parsed, child(parsed, path, 1u32))
        } else if !path.kind.is(NodeKind.Name) { throw unsupported(path.span) }
        let spelling = try name(bytes, parsed, identifier)
        if path.kind.is(NodeKind.Name) && context.resolve(body, spelling).is_present() {
            throw CheckError(CheckPhase.Type, path.span, "expression is not callable")
        }
        try function_target(context, module_index, spelling, path.span)
    }
    let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
    let present(generic) = header.generics.as_view() else {
        throw CheckError(CheckPhase.Type, path.span, "function does not take type arguments")
    }
    if generic.implicit_read { throw unsupported(types.span) }
    try specialize_typed_call(context, mut body, id, declaration, generic, present(types), arguments, reachable, capturing, projecting, expected_value)
}

copy enum DirectCallbackTarget {
    Direct(FunctionId)
    ClosureEnv(ProductId, FunctionId, bool)
    // A function-pointer value: its callable type and result type.
    Value(DataType, DataType)
}

fn capture_data_type<region r>(read context: Context<region r>, mut body: Body, value: ValueType): DataType? {
    let store = read context.types.store
    match value {
        ValueType.Integer(slot) => present(DataType.from_scalar(body.integers.known(ValueType.Integer(slot)).or(Scalar.I32))),
        ValueType.Concrete(scalar) => present(DataType.from_scalar(scalar)),
        ValueType.Product(id) => present(store.product_data(id)),
        ValueType.ReadProduct(id) => present(store.place(Pointee.Product(id), PointerAccess.Read)),
        ValueType.MutReceiverResult(id) => present(store.place(Pointee.Product(id), PointerAccess.Mut)),
        ValueType.ReadByteProduct(id) => present(store.read_byte_product(id)),
        ValueType.Enumeration(id) => present(store.enumeration_data(id)),
        ValueType.Optional(payload) => store.find_optional_data(payload),
        ValueType.Outcome(outcome) => store.find_outcome_data(outcome),
        ValueType.Array(array) => store.find_array_data(array),
        ValueType.ByteArray(count) | ValueType.ConstantArray(count) => store.find_array_data(nylon_types.ScalarArray(Scalar.U8, count)),
        ValueType.Store(tid) => present(DataType.Store(tid)),
        ValueType.ByteSlicePointer(acc) => present(store.byte_slice_pointer(acc)),
        ValueType.DoublePointer(access, inner) => {
            let inner_id = store.thin_pointer(inner).id()
            if let present(found) = store.find_thin_pointer(nylon_types.ThinPointer(access, Pointee.Store(inner_id))) {
                present(DataType.Store(found))
            } else { none }
        },
        ValueType.Text(SliceBacking.Temporary(_)) => store.find_text_data(SliceBacking.Anonymous),
        ValueType.Text(b) => store.find_text_data(b),
        ValueType.TrackedSlice(se, b) => store.find_backing_view(b, se),
        ValueType.MutableBytes(b) => store.find_mutable_bytes(b),
        ValueType.RegionProduct(id, b) => store.find_region_product(id, b),
        ValueType.ExclusiveByteDescriptor(id, b) => store.find_exclusive_byte_descriptor(id, b),
        ValueType.ScalarView(sc, m) => present(store.place(Pointee.Scalar(sc), if m { PointerAccess.Mut } else { PointerAccess.Read })),
        ValueType.AtomicPlace(sc) => present(store.read_atomic_pointer(sc)),
        ValueType.AtomicOrdering => present(store.ordering_data()),
        ValueType.VaList => present(store.va_list_data()),
        ValueType.Callable(id) => present(store.callable_data(id)),
        ValueType.Erased(shape) | ValueType.ErasedPointer(_, shape) => present(store.erased_data(shape)),
        ValueType.RawBytePointer(id, _) => present(store.raw_byte_pointer(id)),
        _ => none
    }
}

fn closure_env_from_value<region r>(read context: Context<region r>, value: ValueType?): (ProductId, FunctionId)? {
    let present(val) = value else { return none }
    let env_opt: ProductId? = match val {
        ValueType.Product(p) | ValueType.ReadProduct(p) | ValueType.MutReceiverResult(p) => present(p),
        ValueType.Store(tid) => store_product_id(context, tid),
        _ => none
    }
    let present(env_id) = env_opt else { return none }
    let present(invoke_fn) = context.declarations[env_id.module_index].closure_product_fns.get(env_id.index) else { return none }
    present((env_id, *invoke_fn))
}

// The local or parameter that a name in a local closure's body captured where the closure was defined.
fn alias_capture_source(read body: Body, id: NodeId): (bool, usize)? {
    let present(fact) = checked_fact(body, id) else { return none }
    match fact.binding {
        present(Binding.Local(index) | Binding.TakeLocal(index)) => present((false, index)),
        present(Binding.Parameter(index)) => present((true, index)),
        present(Binding.TakeOwned(parameter, index)) => present((parameter, index)),
        _ => none
    }
}

// A local closure's capture at an argument: its source, value and writability, when the name still
// names that source here, or, for a `take fn` closure, the local it moved the capture into.
fn alias_capture<region r>(read context: Context<region r>, read body: Body, read spelling: List<u8>, id: NodeId,
    owning: bool): (bool, usize, ValueType?, bool)? {
    let present((parameter, index)) = alias_capture_source(body, id) else { return none }
    if let present(found) = context.resolve(body, spelling) {
        let same = match found.binding {
            Binding.Local(slot) => !parameter && slot == index,
            Binding.Parameter(slot) => parameter && slot == index,
            _ => false
        }
        if same { return present((parameter, index, found.scalar, found.writable)) }
    }
    if !owning { return none }
    let present(fact) = checked_fact(body, id) else { return none }
    present((parameter, index, fact.scalar, true))
}

fn resolve_deferred_callback_output<region r>(read context: Context<region r>, declaration: FunctionDeclaration,
    out_id: NodeId): DataType throws CheckError {
    let decl_module = declaration.module_index
    let decl_src = source_file(context.sources, decl_module)
    let decl_parsed = read decl_src.syntax
    let decl_bytes = decl_src.bytes.as_slice()
    let decl_mounts = read context.package_mounts[context.sources[decl_module].package_index]
    let out_node = node(decl_parsed, out_id)
    if out_node.kind.is(NodeKind.TypeName) && out_node.children.end - out_node.children.begin == 1u32,
        let success(out_name) = capture name(decl_bytes, decl_parsed, node(decl_parsed, child(decl_parsed, out_node, 0u32))) {
        let header = read context.declarations[decl_module].function_headers[declaration.index]
        if let present(mr) = header.method_receiver {
            if let InherentOwner.Product(recv_prod) = mr.owner {
                if let present(app) = context.declarations[recv_prod.module_index].products[recv_prod.index].application.as_view() {
                    let origin_params = read context.declarations[app.origin.module_index].products[app.origin.index].parameters
                    let limit = if origin_params.len() < app.arguments.len() { origin_params.len() } else { app.arguments.len() }
                    for pi in 0usize..limit {
                        if origin_params[pi].name == out_name {
                            return DataType.Store(app.arguments[pi].id())
                        }
                    }
                }
            } else if let InherentOwner.Enumeration(recv_enum) = mr.owner {
                if let present(app) = context.declarations[recv_enum.module_index].enumerations[recv_enum.index].application.as_view() {
                    let origin_params = read context.declarations[app.origin.module_index].enumerations[app.origin.index].parameters
                    let limit = if origin_params.len() < app.arguments.len() { origin_params.len() } else { app.arguments.len() }
                    for pi in 0usize..limit {
                        if origin_params[pi].name == out_name {
                            return DataType.Store(app.arguments[pi].id())
                        }
                    }
                }
            }
        }
        // Owner parameters bound when the member was materialized (`extend<T> T?`, `extend<K, V> Entry<K, V>`).
        if let present(subs) = context.declarations[decl_module].header_substitutions.get(declaration.index),
            let present(identity) = subs.get(out_name.as_slice().to_vec()) {
            return DataType.Store(identity.id())
        }
    }
    try signature_type(context.types.store, context.sources, context.declarations, context.layouts, decl_mounts,
        context.libraries, decl_module, out_node, true, true, false, true)
}

fn direct_callback_argument<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    declaration: FunctionDeclaration, bound: CallbackBound, read inferred: List<GenericArgument?>): DirectCallbackTarget throws CheckError {
    let decl_module = declaration.module_index
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let argument_node = ungroup(parsed, id)
    // A local closure passed by name (`let reader = fn(x: i32): i32 { value + x }`, `apply(reader, 1)`):
    // its literal supplies the callback with the captures it resolved where it was defined, and its
    // environment is built at the argument.
    let alias_closure: NodeId? = if node(parsed, argument_node).kind.is(NodeKind.Name),
        let success(alias_name) = take capture name(bytes, parsed, node(parsed, argument_node)),
        let present(found) = context.resolve(body, alias_name),
        let present(ValueType.Closure(literal)) = found.scalar {
        if let present(literal_fact) = checked_fact(body, literal),
            let present(Binding.Closure(true, _, _)) = literal_fact.binding, !found.writable {
            throw CheckError(CheckPhase.Ownership, node(parsed, argument_node).span, "mut view requires a mutable place")
        }
        present(literal)
    } else { none }
    let operand = if let present(literal) = alias_closure { literal } else { argument_node }
    let item = node(parsed, operand)
    let owner = context.owner.module_index
    let taking = bound.taking
    let bound_inputs = node(source_file(context.sources, decl_module).syntax, bound.inputs)
    let expected_arity = (bound_inputs.children.end - bound_inputs.children.begin) as usize
    if item.kind.is(NodeKind.Closure) {
        let arity = item.children.end - item.children.begin
        if arity < 2u32 || arity > 5u32 { throw unsupported(item.span) }
        let has_mode = node(parsed, child(parsed, item, 0u32)).kind.is(NodeKind.Modifier)
        let offset = has_mode as u32
        let mode_taking = taking
        var owned_capture_refused = false
        // Only an explicit `take fn` closure owns its captures; satisfying a `take fn`
        // bound alone consumes the environment, whose plain captures stay views.
        var capture_taking = false
        if has_mode {
            let mode = node(parsed, child(parsed, item, 0u32)).span
            let mode_sp = read bytes[mode.begin as usize..mode.end as usize]
            // An owned-capture closure stays repeatedly callable when the bound does not consume
            // it, as long as no capture is an owned value its body could consume (checked below).
            if mode_sp == b"take" { capture_taking = true }
            if mode_sp == b"take" && !taking { owned_capture_refused = true }
            if mode_sp != b"take" && mode_sp != b"mut" && mode_sp != b"read" && mode_sp != b"unsafe" {
                throw unsupported(mode)
            }
        }
        let parameters = node(parsed, child(parsed, item, offset))
        if !parameters.kind.is(NodeKind.Parameters) {
            throw unsupported(item.span)
        }
        if (parameters.children.end - parameters.children.begin) as usize != expected_arity {
            throw CheckError(CheckPhase.Type, parameters.span, "callable parameter count does not match its bound")
        }
        let root_pos = arity - 1u32
        let root = child(parsed, item, root_pos).index
        if !node(parsed, NodeId(root)).kind.is(NodeKind.Block) { throw unsupported(item.span) }
        var closure_locals = Set<List<u8>>()
        var param_names = List<List<u8>>()
        var param_types = List<DataType>()
        let decl_src = source_file(context.sources, decl_module)
        let decl_mounts = read context.package_mounts[context.sources[decl_module].package_index]
        for pos in 0usize..expected_arity {
            let pnode = node(parsed, child(parsed, parameters, pos as u32))
            let pname = if pnode.children.end > pnode.children.begin {
                match take capture name(bytes, parsed, node(parsed, child(parsed, pnode, 0u32))) {
                    success(pn) => {
                        let _ = closure_locals.insert(pn.as_slice().to_vec())
                        pn
                    },
                    failure(_) => List<u8>()
                }
            } else { List<u8>() }
            param_names.push(take pname)
            let pty = if pnode.children.end - pnode.children.begin == 2u32 {
                let p_ann = node(parsed, child(parsed, pnode, 1u32))
                let sub_data: DataType? = if p_ann.kind.is(NodeKind.TypeName) && p_ann.children.end - p_ann.children.begin == 1u32,
                    let present(subs) = context.declarations[owner].member_substitutions.get(context.owner.index),
                    let success(sp) = capture name(bytes, parsed, node(parsed, child(parsed, p_ann, 0u32))),
                    let present(ident) = subs.get(sp) {
                    present(DataType.Store(ident.id()))
                } else { none }
                let base_data = if let present(sd) = sub_data { sd } else {
                    try signature_type(context.types.store, context.sources, context.declarations, context.layouts, context.mounts,
                        context.libraries, owner, p_ann, true, false, false, true)
                }
                if let present(op) = pnode.operation {
                    let osp = parsed.tokens[op as usize].span
                    let mode_b = read bytes[osp.begin as usize..osp.end as usize]
                    let acc_opt: PointerAccess? = if mode_b == b"mut" { present(PointerAccess.Mut) }
                        else if mode_b == b"read" { present(PointerAccess.Read) } else { none }
                    if let present(acc) = acc_opt {
                        if let present(sc) = base_data.scalar() { context.types.store.place(Pointee.Scalar(sc), acc) }
                        else if let present(p) = context.types.store.product_of(base_data) { context.types.store.place(Pointee.Product(p), acc) }
                        else if let present(e) = context.types.store.enumeration_of(base_data) { context.types.store.place(Pointee.Enumeration(e), acc) }
                        else if let present(a) = context.types.store.array_of(base_data) { context.types.store.place(Pointee.Array(a), acc) }
                        else { base_data }
                    } else { base_data }
                } else { base_data }
            } else {
                let bound_p = node(decl_src.syntax, child(decl_src.syntax, bound_inputs, pos as u32))
                try signature_type(context.types.store, context.sources, context.declarations, context.layouts, decl_mounts,
                    context.libraries, decl_module, bound_p, true, false, false, true)
            }
            param_types.push(pty)
        }
        var seen_captures = Set<List<u8>>()
        var written_captures = Set<List<u8>>()
        var capture_nodes = List<(List<u8>, NodeId)>()
        var pending = List<NodeId>()
        pending.push(NodeId(root))
        while let present(current) = pending.pop() {
            let part = node(parsed, current)
            if part.kind.is(NodeKind.Binding) && part.children.end - part.children.begin >= 2u32 {
                let pat = node(parsed, child(parsed, part, 0u32))
                if pat.kind.is(NodeKind.Name) {
                    match take capture name(bytes, parsed, pat) {
                        success(lname) => { let _ = closure_locals.insert(take lname) },
                        failure(_) => {}
                    }
                }
                pending.push(child(parsed, part, 1u32))
                continue
            }
            if part.kind.is(NodeKind.For) && part.children.end - part.children.begin >= 3u32 {
                let pat = node(parsed, child(parsed, part, 0u32))
                if pat.kind.is(NodeKind.Name) {
                    match take capture name(bytes, parsed, pat) {
                        success(lname) => { let _ = closure_locals.insert(take lname) },
                        failure(_) => {}
                    }
                }
                pending.push(child(parsed, part, 2u32))
                pending.push(child(parsed, part, 1u32))
                continue
            }
            if part.kind.is(NodeKind.Assign) && part.children.end - part.children.begin >= 2u32 {
                var lhs = child(parsed, part, 0u32)
                while (node(parsed, lhs).kind.is(NodeKind.Field) || node(parsed, lhs).kind.is(NodeKind.Index)) && node(parsed, lhs).children.end > node(parsed, lhs).children.begin {
                    lhs = child(parsed, node(parsed, lhs), 0u32)
                }
                if node(parsed, lhs).kind.is(NodeKind.Name),
                    let success(wname) = take capture name(bytes, parsed, node(parsed, lhs)) {
                    let _ = written_captures.insert(wname.as_slice().to_vec())
                }
            }
            if part.kind.is(NodeKind.Field) && part.children.end - part.children.begin >= 1u32 {
                pending.push(child(parsed, part, 0u32))
                continue
            }
            if part.kind.is(NodeKind.Name),
                let success(spelling) = take capture name(bytes, parsed, part),
                !closure_locals.contains(spelling),
                !seen_captures.contains(spelling) {
                // A local closure's body names what it captured by the bindings recorded where it
                // was defined; a literal's by what its names resolve to here.
                let captured_here = if alias_closure.is_present() { alias_capture_source(body, current).is_present() }
                    else { context.resolve(body, spelling).is_present() }
                if captured_here {
                    let _ = seen_captures.insert(spelling.as_slice().to_vec())
                    capture_nodes.push((spelling.as_slice().to_vec(), current))
                }
            }
            var cpos = part.children.end
            while cpos > part.children.begin {
                cpos -= 1u32
                let next_node = parsed.children[cpos as usize]
                pending.push(next_node)
            }
        }
        if let present(env_entry) = context.declarations[owner].closure_envs.get((context.owner.index, operand.index)) {
            let env_id = env_entry.0
            let invoke_fn = env_entry.1
            if alias_closure.is_present() {
                // One local closure can be passed under several bounds; the environment built for
                // the first must be passed the way this bound takes it.
                let invoke = read context.declarations[invoke_fn.module_index].functions[invoke_fn.index]
                let by_value = invoke.parameters.is_empty() || !context.types.store.is_place(invoke.parameters[0usize])
                let copyable = context.layouts[env_id.module_index][env_id.index].value_eligible
                if (taking && !by_value) || (!taking && by_value && !copyable) { throw unsupported(node(parsed, argument_node).span) }
            }
            for ci in 0usize..capture_nodes.len() {
                let cap_name = read capture_nodes[ci].0
                let cap_node = capture_nodes[ci].1
                let (is_param, src_slot, cap_scalar) = if alias_closure.is_present() {
                    let present((alias_param, alias_slot, alias_scalar, _)) = alias_capture(context, body, cap_name, cap_node, capture_taking) else {
                        throw unsupported(node(parsed, argument_node).span)
                    }
                    (alias_param, alias_slot, alias_scalar)
                } else {
                    let present(captured) = context.resolve(body, cap_name) else { continue }
                    match captured.binding {
                        Binding.Local(idx) => (false, idx, captured.scalar),
                        Binding.Parameter(idx) => (true, idx, captured.scalar),
                        _ => { continue }
                    }
                }
                let is_owned = context.owns_value(cap_scalar)
                if owned_capture_refused && is_owned {
                    throw CheckError(CheckPhase.Type, item.span, "callable does not satisfy its declared invocation mode")
                }
                let moved = capture_taking && is_owned
                if moved && alias_closure.is_present() {
                    // A `take fn` local closure moved its captures into its own locals where it was
                    // defined; passing it moves them on into the environment.
                    let _ = body.taken_places.insert((is_param, src_slot + 0usize))
                } else if moved {
                    let _ = try take_owned_place(context, mut body, cap_node, cap_node, true, true)
                } else if !capture_taking && (is_owned || written_captures.contains(cap_name)) {
                    if is_param { let _ = body.addressed_parameters.insert(src_slot + 0usize) }
                    else { let _ = body.addressed_locals.insert(src_slot + 0usize) }
                }
                body.captures.push(ClosureCapture(argument_node, is_param, src_slot, ci, moved))
            }
            body.record(argument_node, Fact(present(ValueType.Product(env_id)), present(Binding.ClosureConstruct(env_id)), none))
            if id.index != argument_node.index {
                body.record(id, Fact(present(ValueType.Product(env_id)), present(Binding.ClosureConstruct(env_id)), none))
            }
            return DirectCallbackTarget.ClosureEnv(env_id, invoke_fn, true)
        }
        var capture_specs = List<ClosureCaptureSpec>()
        for ci in 0usize..capture_nodes.len() {
            let cap_name = read capture_nodes[ci].0
            let cap_node = capture_nodes[ci].1
            let (cap_scalar, cap_source_writable) = if alias_closure.is_present() {
                let present((_, _, alias_scalar, alias_writable)) = alias_capture(context, body, cap_name, cap_node, capture_taking) else {
                    throw unsupported(node(parsed, argument_node).span)
                }
                (alias_scalar, alias_writable)
            } else {
                let present(captured) = context.resolve(body, cap_name) else { continue }
                (captured.scalar, captured.writable)
            }
            let present(val) = cap_scalar else { throw unsupported(node(parsed, cap_node).span) }
            let present(base_dt) = capture_data_type(context, mut body, val) else { throw unsupported(node(parsed, cap_node).span) }
            let is_owned = context.owns_value(cap_scalar)
            if owned_capture_refused && is_owned {
                throw CheckError(CheckPhase.Type, item.span, "callable does not satisfy its declared invocation mode")
            }
            let is_written = written_captures.contains(cap_name)
            // A view capture becomes a place unless it already is one (`as_place` maps a value to
            // its place type, so it cannot tell). A writable binding is captured exclusively: the
            // body may mutate it through a method or `mut` argument, not only by assignment.
            let cap_dt = if !capture_taking && (is_owned || is_written) && !context.types.store.is_place(base_dt) {
                let acc = if is_written || (cap_source_writable && context.types.store.enumeration_of(base_dt).is_none()) { PointerAccess.Mut } else { PointerAccess.Read }
                if let present(sc) = base_dt.scalar() { context.types.store.place(Pointee.Scalar(sc), acc) }
                else if let present(p) = context.types.store.product_of(base_dt) { context.types.store.place(Pointee.Product(p), acc) }
                else if let present(e) = context.types.store.enumeration_of(base_dt) { context.types.store.place(Pointee.Enumeration(e), acc) }
                else if let present(a) = context.types.store.array_of(base_dt) { context.types.store.place(Pointee.Array(a), acc) }
                else { base_dt }
            } else { base_dt }
            let cap_writable = cap_source_writable || capture_taking
            capture_specs.push(ClosureCaptureSpec(cap_name.as_slice().to_vec(), cap_dt, cap_writable))
        }
        let result = if root_pos >= offset + 2u32 {
            let annotation_id = child(parsed, item, offset + 1u32)
            let annotation = node(parsed, annotation_id)
            if annotation.kind.is(NodeKind.TypeApply) &&
                context.declarations[owner].product_applications.get(annotation.span.begin).is_none() {
                body.product_demand = present(ProductDemand.GenericApplyProduct(owner, annotation_id, annotation.span))
                throw unsupported(annotation.span)
            }
            let sub_res: DataType? = if annotation.kind.is(NodeKind.TypeName) && annotation.children.end - annotation.children.begin == 1u32,
                let present(subs) = context.declarations[owner].member_substitutions.get(context.owner.index),
                let success(sp) = capture name(bytes, parsed, node(parsed, child(parsed, annotation, 0u32))),
                let present(ident) = subs.get(sp) {
                present(DataType.Store(ident.id()))
            } else { none }
            if let present(sr) = sub_res { sr } else {
                try signature_type(context.types.store, context.sources, context.declarations, context.layouts, context.mounts,
                    context.libraries, owner, annotation, true, true, false, true)
            }
        } else {
            match bound.output {
                CallbackOutput.Scalar(sc) => DataType.from_scalar(sc),
                CallbackOutput.Parameter(out_slot) => {
                    if let present(arg) = inferred[out_slot], let present(dt) = generic_value_argument(context.types.store, arg) { dt }
                    else { DataType.from_scalar(Scalar.Unit) }
                },
                CallbackOutput.Deferred(out_id) => {
                    try resolve_deferred_callback_output(context, declaration, out_id)
                }
            }
        }
        body.closure_demand = present(ClosureDemand(operand, NodeId(root), result, none, take capture_specs, take param_names, take param_types, true, mode_taking))
        throw unsupported(item.span)
    }
    if item.kind.is(NodeKind.Name) {
        let spelling = try name(bytes, parsed, item)
        if context.resolve(body, spelling).is_none() {
            let scope = macro_reference_scope(context.source, item.span.begin).or(owner)
            let declaration = try function_target(context, scope, spelling, item.span)
            let functions = read context.declarations[declaration.module_index]
            let present(index) = functions.definition_ids[declaration.index] else { throw unsupported(item.span) }
            let target = read functions.functions[index]
            if target.parameters.len() != expected_arity {
                throw CheckError(CheckPhase.Type, item.span, "callable parameter count does not match its bound")
            }
            try require_call_safety(target.unsafe_call, body.unsafe_context, item.span)
            if target.c_symbol.is_present() || target.track_caller {
                throw unsupported(item.span)
            }
            return DirectCallbackTarget.Direct(FunctionId(declaration.module_index, index))
        }
    }
    let actual = try expression(context, mut body, id, true, false, false, none, false, false, true)
    if let present((env_id, invoke_fn)) = closure_env_from_value(context, actual) {
        let target = read context.declarations[invoke_fn.module_index].functions[invoke_fn.index]
        if target.parameters.len() != expected_arity + 1usize {
            throw CheckError(CheckPhase.Type, item.span, "callable parameter count does not match its bound")
        }
        return DirectCallbackTarget.ClosureEnv(env_id, invoke_fn, false)
    }
    if let present(ValueType.Callable(callable)) = actual {
        let signature = read context.declarations[0usize].callables[callable]
        if signature.parameters.len() != expected_arity {
            throw CheckError(CheckPhase.Type, item.span, "callable parameter count does not match its bound")
        }
        // The bound is called from safe generic code, so the pointer's type must not require more.
        if signature.unsafe_call || signature.c_abi || signature.error.is_present() || signature.outcome.is_present() {
            throw unsupported(item.span)
        }
        let result = signature.result
        return DirectCallbackTarget.Value(context.types.store.callable_data(callable), result)
    }
    throw unsupported(item.span)
}

// A generic field can store a closure just like a generic callable parameter. The
// field's generic bound supplies the contextual signature, not a thin pointer.
internal fn field_closure_identity<region r>(read context: Context<region r>, mut body: Body,
    product: ProductId, parameter: usize, argument: NodeId, read inferred: List<TypeIdentity?>): TypeIdentity? throws CheckError {
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let operand = ungroup(parsed, argument)
    let item = node(parsed, operand)
    let field_alias = if item.kind.is(NodeKind.Name),
        let success(spelling) = capture name(bytes, parsed, item),
        let present(found) = context.resolve(body, spelling),
        let present(ValueType.Closure(literal)) = found.scalar { present(literal) } else { none }
    if !item.kind.is(NodeKind.Closure) && field_alias.is_none() { return none }
    let literal = if let present(id) = field_alias { id } else { operand }
    let closure = node(parsed, literal)
    let parameters = if node(parsed, child(parsed, closure, 0u32)).kind.is(NodeKind.Parameters) {
        child(parsed, closure, 0u32)
    } else if closure.children.end - closure.children.begin >= 2u32 &&
        node(parsed, child(parsed, closure, 1u32)).kind.is(NodeKind.Parameters) {
        child(parsed, closure, 1u32)
    } else { return none }
    let header = read context.declarations[product.module_index].products[product.index]
    if parameter >= header.parameters.len() { return none }
    let source = source_file(context.sources, product.module_index)
    var bound: CallbackBound? = none
    if let present(bounds) = header.parameters[parameter].bound {
        for pos in bounds.children.begin..bounds.children.end {
            let raw = node(source.syntax, source.syntax.children[pos as usize])
            let candidate = if raw.kind.is(NodeKind.TypeFor) && raw.children.end > raw.children.begin {
                node(source.syntax, child(source.syntax, raw, raw.children.end - raw.children.begin - 1u32))
            } else { raw }
            if !candidate.kind.is(NodeKind.TypeCallable) { continue }
            var cursor = 0u32
            var taking = false
            var mutable = false
            while cursor < candidate.children.end - candidate.children.begin {
                let modifier = node(source.syntax, child(source.syntax, candidate, cursor))
                if modifier.kind.is(NodeKind.TypeBinders) { cursor += 1u32; continue }
                if !modifier.kind.is(NodeKind.TypeModifier) && !modifier.kind.is(NodeKind.Modifier) { break }
                let word = read source.bytes[modifier.span.begin as usize..modifier.span.end as usize]
                if word == b"take" { taking = true }
                if word == b"mut" { mutable = true }
                cursor += 1u32
            }
            if cursor + 2u32 > candidate.children.end - candidate.children.begin { return none }
            let inputs = child(source.syntax, candidate, cursor)
            let output = node(source.syntax, child(source.syntax, candidate, cursor + 1u32))
            let value = if let present(scalar) = primitive_scalar(read source.bytes[output.span.begin as usize..output.span.end as usize]) {
                CallbackOutput.Scalar(scalar)
            } else {
                var output_parameter: usize? = none
                if output.kind.is(NodeKind.TypeName) && output.children.end - output.children.begin == 1u32,
                    let success(spelling) = capture name(source.bytes.as_slice(), source.syntax, node(source.syntax, child(source.syntax, output, 0u32))) {
                    for pi in 0usize..header.parameters.len() {
                        if header.parameters[pi].name == spelling { output_parameter = present(pi); break }
                    }
                }
                if let present(slot) = output_parameter { CallbackOutput.Parameter(slot) }
                else { CallbackOutput.Deferred(child(source.syntax, candidate, cursor + 1u32)) }
            }
            bound = present(CallbackBound(inputs, value, taking, mutable))
            break
        }
    }
    let contextual = bound.is_present()
    if bound.is_none() {
        let inputs = node(parsed, parameters)
        for pos in inputs.children.begin..inputs.children.end {
            let param = node(parsed, parsed.children[pos as usize])
            if param.children.end - param.children.begin < 2u32 { return none }
        }
        let root = child(parsed, closure, closure.children.end - closure.children.begin - 1u32)
        let explicit = if node(parsed, child(parsed, closure, 0u32)).kind.is(NodeKind.Modifier) {
            closure.children.end - closure.children.begin == 4u32
        } else { closure.children.end - closure.children.begin == 3u32 }
        var output = CallbackOutput.Scalar(Scalar.Unit)
        if !explicit {
            let _ = try expression(context, mut body, argument, true, false, false, none)
            let present(fact) = checked_fact(body, root) else { return none }
            let present(value) = fact.scalar else { return none }
            let scalar = match value {
                ValueType.Integer(_) => body.integers.known(value).or(Scalar.I32),
                ValueType.Concrete(sc) => sc,
                _ => { return none }
            }
            output = CallbackOutput.Scalar(scalar)
        }
        bound = present(CallbackBound(parameters, output, false, false))
    }
    let present(callback) = bound else { return none }
    if contextual {
        let bound_inputs = node(source.syntax, callback.inputs)
        let closure_parameters = node(parsed, parameters)
        let closure_offset = if node(parsed, child(parsed, closure, 0u32)).kind.is(NodeKind.Modifier) { 1u32 } else { 0u32 }
        for pi in 0u32..(closure_parameters.children.end - closure_parameters.children.begin) {
            if pi >= bound_inputs.children.end - bound_inputs.children.begin { break }
            let parameter = node(parsed, child(parsed, closure_parameters, pi))
            if parameter.children.end - parameter.children.begin < 2u32 { continue }
            let annotation = node(parsed, child(parsed, parameter, 1u32))
            let bound_input = node(source.syntax, child(source.syntax, bound_inputs, pi))
            if let present(actual) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]),
                let present(expected) = primitive_scalar(read source.bytes[bound_input.span.begin as usize..bound_input.span.end as usize]),
                !actual.is(expected) {
                throw CheckError(CheckPhase.Type, annotation.span, "callable parameter type does not match its bound")
            }
        }
        if closure.children.end - closure.children.begin == closure_offset + 3u32, let CallbackOutput.Scalar(expected) = callback.output {
            let annotation = node(parsed, child(parsed, closure, closure_offset + 1u32))
            if let present(actual) = primitive_scalar(read bytes[annotation.span.begin as usize..annotation.span.end as usize]),
                !actual.is(expected) {
                throw CheckError(CheckPhase.Type, annotation.span, "callable result type does not match its bound")
            }
        }
    }
    var callback_inferred = List<GenericArgument?>()
    for argument in inferred.as_slice() {
        if let present(identity) = argument { callback_inferred.push(present(GenericArgument.Store(identity.id()))) }
        else { callback_inferred.push(none) }
    }
    let target = try direct_callback_argument(context, mut body, argument, FunctionDeclaration(product.module_index, 0usize), callback, callback_inferred)
    match target {
        DirectCallbackTarget.ClosureEnv(env, _, _) => present(TypeIdentity.Store(context.types.store.product_data(env).id())),
        _ => none
    }
}

internal fn specialize_typed_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    declaration: FunctionDeclaration, read generic: GenericSignature, types: SyntaxNode?, arguments: SyntaxNode,
    reachable: bool, capturing: bool, projecting: bool, expected_value: ValueType? = none): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let decl_parsed = read source_file(context.sources, declaration.module_index).syntax
    let header = read context.declarations[declaration.module_index].function_headers[declaration.index]
    try require_call_safety(header.unsafe_call, body.unsafe_context, node(parsed, id).span)
    if let present(prod) = header.constructor,
        header.parameters.is_empty() && generic.names.is_empty() && types.is_none() {
        if arguments.children.begin != arguments.children.end {
            throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
        }
        if capturing {
            throw CheckError(CheckPhase.Effects, node(parsed, id).span, "try/capture requires a typed throwing expression")
        }
        let product_vt = ValueType.Product(prod)
        if reachable {
            body.record(id, Fact(present(product_vt), present(Binding.Construct(prod)), none))
        }
        return present(product_vt)
    }
    let owner_slot = if let GenericType.DependentProduct(_, slot) = generic.result, types.is_none() {
        present(slot)
    } else { none }
    var type_arg_nodes = List<NodeId>()
    var region_arg_nodes = List<NodeId>()
    if let present(list) = types {
        for pos in list.children.begin..list.children.end {
            let child_id = parsed.children[pos as usize]
            if node(parsed, child_id).kind.is(NodeKind.TypeRegionArgument) {
                region_arg_nodes.push(child_id)
            } else {
                type_arg_nodes.push(child_id)
            }
        }
        if region_arg_nodes.len() > generic.regions.len() {
            throw CheckError(CheckPhase.Region, list.span, "excess explicit region arguments")
        }
        if type_arg_nodes.len() > generic.names.len() {
            // Reported at the call, which starts at its callee.
            let call = node(parsed, id).span
            let span = if call.source == list.span.source && call.begin <= list.span.begin {
                Span(call.source, call.begin, list.span.end)
            } else { list.span }
            throw CheckError(CheckPhase.Type, span, "excess explicit generic arguments")
        }
    }
    var inferred = with_capacity<GenericArgument?>(generic.names.len())
    for index in 0usize..generic.names.len() {
        if index < type_arg_nodes.len() {
            let raw = node(parsed, type_arg_nodes[index])
            if raw.kind.is(NodeKind.TypeArgument), raw.children.end - raw.children.begin == 1u32 {
                let annotation = node(parsed, child(parsed, raw, 0u32))
                if read context.source.bytes[annotation.span.begin as usize..annotation.span.end as usize] == b"_" {
                    inferred.push(none)
                    continue
                }
            }
            if let present(parameter) = generic.const_parameters.get(index) {
                let value_id = try super.generic_bodies.constant_argument(parsed, type_arg_nodes[index])
                let bits = match capture super.super.declaration.constants.scalar_expression(context, value_id, parameter.scalar) {
                    success(bits) => bits,
                    failure(error) => {
                        // An explicit const argument of another scalar type is reported at the call.
                        if let CheckPhase.Type = error.phase, error.message == "scalar type does not match the expected type" {
                            throw CheckError(CheckPhase.Type, node(parsed, id).span, "const argument does not match its declared type")
                        }
                        throw error
                    }
                }
                inferred.push(present(GenericArgument.Constant(parameter.scalar, bits)))
                continue
            }
            let annotation = try generic_type_argument(parsed, type_arg_nodes[index])
            let actual = try generic_call_argument(context, annotation)
            if generic.bounds[index].callback.is_present() {
                let is_env = if let present(pid) = generic_arg_product(context.types.store, actual) {
                    context.declarations[pid.module_index].closure_product_fns.get(pid.index).is_present()
                } else { false }
                if !is_env { throw unsupported(annotation.span) }
            }
            // A view type argument borrowed from a non-static source cannot satisfy a Static bound.
            if generic.bounds[index].static_bound.is_present(),
                annotation.kind.is(NodeKind.TypeSources), annotation.children.end - annotation.children.begin == 2u32 {
                let source_bytes = context.source.bytes.as_slice()
                let origin = node(parsed, child(parsed, annotation, 1u32))
                if read source_bytes[origin.span.begin as usize..origin.span.end as usize] != b"static" {
                    throw CheckError(CheckPhase.Region, node(parsed, id).span, "viewed source does not outlive the required region")
                }
            }
            // An explicit argument's bound failure is reported at the call.
            match capture require_concrete_bounds(context, generic.bounds[index], actual, node(parsed, id).span) {
                success(_) => {},
                failure(error) => {
                    super.obligations.describe_unsatisfied_obligation(context, mut body, generic.bounds[index], actual, error)
                    throw error
                }
            }
            inferred.push(present(actual))
        } else { inferred.push(none) }
    }
    if let present(expected) = expected_value {
        try super.super.checking.calls.infer_from_expected_result(context, mut body, declaration, generic, expected, mut inferred)
    }
    let supplied = (arguments.children.end - arguments.children.begin) as usize
    let decl_parsed = read source_file(context.sources, declaration.module_index).syntax
    if supplied > generic.parameters.len() ||
        (supplied < generic.parameters.len() && supplied < required_parameter_count(decl_parsed, header.parameters)) {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    var region_backings = Map<usize, SliceBacking>()
    var completes = true
    for index in 0usize..supplied {
        let argument = child(parsed, arguments, index as u32)
        let parameter = generic.parameters[index]
        let span = node(parsed, argument).span
        let static_slot = match parameter {
            GenericType.Store(tid) => context.types.store.generic_param_slot(tid),
            GenericType.DirectCallback(slot, _) => present(slot),
            _ => none
        }
        if let present(slot) = static_slot, generic.bounds[slot].static_bound.is_present() {
            let source = node(parsed, ungroup(parsed, argument))
            if source.kind.is(NodeKind.Name),
                let present(found) = context.resolve(body, try name(context.source.bytes.as_slice(), parsed, source)),
                let present(ValueType.Closure(closure)) = found.scalar,
                let present(info) = body.expressions[closure.index as usize - body.first],
                let present(Binding.Closure(_, true, _)) = info.binding {
                throw CheckError(CheckPhase.Region, node(parsed, id).span, "viewed source does not outlive the required region")
            }
        }
        if let GenericType.ConstArray(element, slot, mode) = parameter {
            let expected = if let present(GenericArgument.Constant(_, count)) = inferred[slot], count <= usize.MAX as u128 {
                present(ValueType.Array(nylon_types.ScalarArray(element, count as usize)))
            } else { none }
            let actual = try expression(context, mut body, argument, reachable && completes, false, false, expected,
                false, false, true)
            if let present(value) = actual {
                let count = match value {
                    ValueType.Array(array) => {
                        if !array.element.is(element) {
                            throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                        }
                        array.count
                    },
                    ValueType.ByteArray(count) => {
                        if !element.is(Scalar.U8) {
                            throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                        }
                        count
                    },
                    _ => { throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type") }
                }
                let scalar = generic.const_parameters.get(slot).or_panic().scalar
                let maximum = if scalar.is_signed() { scalar.integer_mask() >> 1u32 } else { scalar.integer_mask() }
                if count as u128 > maximum {
                    throw CheckError(CheckPhase.Type, span, "inferred array length is outside the const parameter type range")
                }
                let identity = GenericArgument.Constant(scalar, count as u128)
                if let present(previous) = inferred[slot], previous.key() != identity.key() {
                    throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                }
                inferred[slot] = present(identity)
                let array = nylon_types.ScalarArray(element, count)
                // An inferred length can name an array whose views were never interned.
                if mode != 0u8 && context.types.store.find_place(Pointee.Array(array),
                    if mode == 1u8 { PointerAccess.Read } else { PointerAccess.Mut }).is_none() {
                    body.product_demand = present(ProductDemand.ArrayType(array, span))
                    throw unsupported(span)
                }
                if mode == 1u8 {
                    let required = context.types.store.place(Pointee.Array(array), PointerAccess.Read)
                    completes = (try call_argument(context, mut body, argument, reachable && completes, required)) && completes
                } else if mode == 2u8 {
                    let required = context.types.store.place(Pointee.Array(array), PointerAccess.Mut)
                    completes = (try call_argument(context, mut body, argument, reachable && completes, required)) && completes
                } else {
                    completes = (try call_argument_value(context, mut body, argument, reachable && completes, ValueType.Array(array))) && completes
                }
            } else { completes = false }
            continue
        }
        if let GenericType.RefCellParameter(owner, slot) = parameter {
            let (source, cell) = try optional_cell_argument(context, body, argument)
            let present(payload) = ref_cell_payload(context.types.store, context.declarations, context.layouts, cell) else {
                throw CheckError(CheckPhase.Type, span, "cell payload does not match the parameter type")
            }
            if cell.module_index != owner { throw CheckError(CheckPhase.Type, span, "cell payload does not match the parameter type") }
            let identity = if let present(id) = context.types.store.find_identity_named(payload) {
                GenericArgument.Store(id.id())
            } else { throw unsupported(span) }
            if let present(previous) = inferred[slot] {
                if previous.key() != identity.key() {
                    throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                }
            } else {
                try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                inferred[slot] = present(identity)
            }
            body.record(argument, Fact(none, present(Binding.OptionalCellArgument(source, cell)), none))
            continue
        }
        if let GenericType.DirectCallback(slot, bound) = parameter {
            let cb_target = try direct_callback_argument(context, mut body, argument, declaration, bound, inferred)
            let result = match cb_target {
                DirectCallbackTarget.Direct(t) | DirectCallbackTarget.ClosureEnv(_, t, _) =>
                    context.declarations[t.module_index].functions[t.index].result,
                DirectCallbackTarget.Value(_, result) => result
            }
            let res_tid = result.id()
            if context.types.store.is_ordering(result) || context.types.store.read_atomic_of(result).is_present() || context.types.store.byte_slice_pointer_of(result).is_present() ||
                context.types.store.tracked_slice_of(result).is_present() &&
                !(if let present((SliceElement.Byte, sb)) = context.types.store.tracked_slice_of(result), let SliceBacking.Anonymous | SliceBacking.Static = sb { true } else { false }) ||
                context.types.store.mutable_bytes_of(result).is_present() ||
                context.types.store.region_product_of(result).is_present() ||
                context.types.store.exclusive_byte_descriptor_of(result).is_present() {
                throw unsupported(span)
            }
            let identity = if context.types.store.is_text_data(result) {
                GenericArgument.Store(context.types.store.find_identity_text().or_panic().id())
            } else if let present((SliceElement.Byte, sb)) = context.types.store.tracked_slice_of(result), let SliceBacking.Anonymous | SliceBacking.Static = sb {
                GenericArgument.Store(context.types.store.find_identity_slice(Pointee.Scalar(Scalar.U8)).or_panic().id())
            } else if let present(cp) = context.types.store.optional_payload_of(result) {
                let present(opt_id) = context.types.store.find_identity_optional(cp) else { throw unsupported(span) }
                GenericArgument.Store(opt_id.id())
            } else {
                GenericArgument.Store(res_tid)
            }
            if let CallbackOutput.Parameter(output) = bound.output {
                if let present(previous) = inferred[output], previous.key() != identity.key() {
                    throw CheckError(CheckPhase.Type, span, "callback result does not match the generic type argument")
                }
                try require_concrete_bounds(context, generic.bounds[output], identity, span)
                inferred[output] = present(identity)
            } else if let CallbackOutput.Scalar(scalar) = bound.output, !result.is_scalar(scalar) {
                throw CheckError(CheckPhase.Type, span, "callback result does not match the callable bound")
            } else if let CallbackOutput.Deferred(output_id) = bound.output {
                let expected_cb = try resolve_deferred_callback_output(context, declaration, output_id)
                if !result.is(expected_cb) {
                    throw CheckError(CheckPhase.Type, span, "callback result does not match the callable bound")
                }
            }
            match cb_target {
                DirectCallbackTarget.Direct(fn_target) => {
                    let callback = GenericArgument.DirectCallback(fn_target)
                    if let present(previous) = inferred[slot], previous.key() != callback.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred callback types")
                    }
                    inferred[slot] = present(callback)
                    body.record(argument, Fact(present(ValueType.Concrete(Scalar.Unit)), present(Binding.DirectCallbackArgument), none))
                },
                DirectCallbackTarget.ClosureEnv(env_id, _, _) => {
                    let env_tid = context.types.store.product_data(env_id).id()
                    let callback = GenericArgument.Store(env_tid)
                    if let present(previous) = inferred[slot], previous.key() != callback.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred callback types")
                    }
                    try require_concrete_bounds(context, generic.bounds[slot], callback, span)
                    inferred[slot] = present(callback)
                },
                DirectCallbackTarget.Value(callable, _) => {
                    let callback = GenericArgument.Store(callable.id())
                    if let present(previous) = inferred[slot], previous.key() != callback.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred callback types")
                    }
                    try require_concrete_bounds(context, generic.bounds[slot], callback, span)
                    inferred[slot] = present(callback)
                }
            }
            continue
        }
        if let GenericType.Store(p_tid) = parameter, let present((slot, region_slot)) = context.types.store.read_slice_generic_param_of(p_tid) {
            let expected_dt = if let present(actual_arg) = inferred[slot],
                let present(pt) = generic_arg_pointee(context.types.store, actual_arg),
                let present(se) = SliceElement.from_pointee(pt) {
                context.types.store.find_backing_view(SliceBacking.Anonymous, se)
            } else { none }
            if let present(view) = expected_dt {
                completes = (try call_argument(context, mut body, argument, reachable && completes, view, true)) && completes
                if let present(fact) = body.expressions[argument.index as usize - body.first],
                    let present(val) = fact.scalar, let present((_, b)) = val.slice() {
                    let _ = region_backings.insert(region_slot, b)
                }
            } else {
                let actual = try expression(context, mut body, argument, reachable && completes, true, false, none, false, false, true)
                if let present(value) = actual {
                    let (identity, backing) = if let present((se, b)) = value.slice() {
                        let present(pt) = slice_element_to_pointee(se) else { throw unsupported(span) }
                        let present(id) = context.types.store.find_identity_named(pt) else { throw unsupported(span) }
                        (GenericArgument.Store(id.id()), b)
                    } else if let ValueType.MutableBytes(b) = value {
                        (GenericArgument.Store(nylon_types.store.records.TypeId.u8()), b)
                    } else if let ValueType.Array(arr) = value {
                        (GenericArgument.Store(scalar_to_store(arr.element)), SliceBacking.Anonymous)
                    } else {
                        throw CheckError(CheckPhase.Type, span, "argument does not match the slice parameter type")
                    }
                    if let present(previous) = inferred[slot] {
                        if previous.key() != identity.key() {
                            throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                        }
                    } else {
                        try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                        inferred[slot] = present(identity)
                    }
                    let _ = region_backings.insert(region_slot, backing)
                }
                completes = completes && actual.is_present()
            }
            continue
        }
        if let GenericType.FormatMessage(product) = parameter {
            let present(view) = context.types.store.find_region_product(product, SliceBacking.Parameter(index)) else {
                throw unsupported(span)
            }
            if let present(value) = try format_argument(context, mut body, argument, view) {
                let ValueType.RegionProduct(found, _) = value else { throw unsupported(span) }
                if !product.is(found) {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the region parameter type")
                }
            } else { completes = false }
            continue
        }
        if let GenericType.MutDependentProduct(origin, slot) = parameter {
            let actual = try place_argument(context, mut body, argument, reachable && completes, false)
            if let present(value) = actual {
                let ValueType.Product(product) = value else {
                    throw CheckError(CheckPhase.Type, span, "mutable argument requires the declared generic product")
                }
                let present(application) = context.declarations[product.module_index].products[product.index].application.as_view() else {
                    throw CheckError(CheckPhase.Type, span, "mutable argument requires the declared generic product")
                }
                if !application.origin.is(origin) || application.arguments.len() != 1usize {
                    throw CheckError(CheckPhase.Type, span, "mutable argument requires the declared generic product")
                }
                let present(identity) = identity_to_generic_arg(context, application.arguments[0usize]) else {
                    throw unsupported(span)
                }
                if let present(previous) = inferred[slot] {
                    if previous.key() != identity.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                    }
                } else {
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
            }
            if let present(identity) = inferred[slot],
                dependent_product_instance(context.declarations, origin, identity).is_none() {
                body.product_demand = present(ProductDemand.UnaryDefault(origin, identity, span))
                throw unsupported(span)
            }
            completes = completes && actual.is_present()
            continue
        }
        if let GenericType.Store(p_tid) = parameter, let present(slot) = context.types.store.mut_generic_param_slot(p_tid) {
            if let present(identity) = inferred[slot] {
                let present(view) = mutable_generic_type(context.types.store, identity, context.layouts) else { throw unsupported(span) }
                completes = (try call_argument(context, mut body, argument, reachable && completes, view)) && completes
            } else {
                if node(parsed, argument).kind.is(NodeKind.NamedArgument) { throw unsupported(span) }
                let actual = try place_argument(context, mut body, argument, reachable && completes, false)
                if let present(value) = actual {
                    let product = match value {
                        ValueType.Product(p) | ValueType.ReadProduct(p) => p,
                        _ => { throw unsupported(span) }
                    }
                    let identity = if let present(id) = context.types.store.product_id_type(product) {
                        GenericArgument.Store(id)
                    } else { throw unsupported(span) }
                    if mutable_generic_type(context.types.store, identity, context.layouts).is_none() { throw unsupported(span) }
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
                completes = completes && actual.is_present()
            }
            continue
        }
        if let GenericType.Store(p_tid) = parameter,
            let present((access, slot)) = context.types.store.pointer_generic_param_of(p_tid),
            (owner_slot == present(slot) || inferred[slot].is_none()) {
            if node(parsed, argument).kind.is(NodeKind.NamedArgument) { throw unsupported(span) }
            let actual = try expression(context, mut body, argument, reachable && completes)
            if let present(value) = actual {
                let ValueType.Store(tid) = value else {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                }
                let present(pointer) = context.types.store.thin_pointer_parts(tid) else {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                }
                if owner_slot == present(slot), let Pointee.Scalar(_) | Pointee.Enumeration(_) = pointer.pointee {
                    throw CheckError(CheckPhase.Type, span, "dependent owner inference requires a nominal product pointer")
                }
                if pointer.access as u32 != access as u32 {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                }
                if !thin_pointee(context.types.store, pointer.pointee, context.layouts) { throw unsupported(span) }
                let identity = if let Pointee.Store(inner) = pointer.pointee { GenericArgument.Store(inner) }
                    else if let present(id) = context.types.store.find_identity_named(pointer.pointee) { GenericArgument.Store(id.id()) }
                    else { throw unsupported(span) }
                if let present(previous) = inferred[slot] {
                    if previous.key() != identity.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                    }
                } else {
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
            }
            completes = completes && actual.is_present()
            continue
        }
        let direct = match parameter {
            GenericType.DependentProduct2(origin, first, slot) => {
                if inferred[slot].is_none() {
                    let actual = try expression(context, mut body, argument, reachable && completes)
                    if let present(ValueType.Product(prod)) = actual,
                        let present(app) = context.declarations[prod.module_index].products[prod.index].application.as_view(),
                        app.origin.is(origin), app.arguments.len() == 2usize {
                        if let present(identity) = identity_to_generic_arg(context, app.arguments[1usize]) {
                            inferred[slot] = present(identity)
                        }
                    }
                    completes = completes && actual.is_present()
                    continue
                }
                let present(actual) = inferred[slot] else {
                    throw CheckError(CheckPhase.Type, span, "cannot infer generic type argument")
                }
                let present(product) = dependent_product2_instance(context.types.store, context.declarations, origin, first, actual) else {
                    throw unsupported(span)
                }
                if !owned_product_value(context.types.store, context.declarations, context.layouts, product) &&
                    context.layouts[product.module_index][product.index].layout.is_none() {
                    throw unsupported(span)
                }
                present(context.types.store.product_data(product))
            },
            GenericType.DependentProduct(origin, slot) => {
                if inferred[slot].is_none() {
                    // A `read` parameter views a named place (`raw_waker_from_shared(handle)` inside a
                    // `read handle` body); evaluating the name as a value would move out of it.
                    let viewed_place = index < generic.takes.len() && !generic.takes[index] && {
                        let kind = node(parsed, ungroup(parsed, argument)).kind
                        kind.is(NodeKind.Name) || kind.is(NodeKind.Field)
                    }
                    let actual = if viewed_place {
                        try place_argument(context, mut body, argument, reachable && completes, true)
                    } else { try expression(context, mut body, argument, reachable && completes) }
                    let actual_prod: ProductId? = match actual {
                        present(ValueType.Product(prod)) | present(ValueType.ReadProduct(prod)) => present(prod),
                        present(ValueType.Store(tid)) => context.types.store.product_of(DataType.Store(tid)),
                        _ => none
                    }
                    if let present(prod) = actual_prod,
                        let present(app) = context.declarations[prod.module_index].products[prod.index].application.as_view(),
                        app.origin.is(origin), !app.arguments.is_empty() {
                        let origin_hdr = read context.declarations[origin.module_index].products[origin.index]
                        let ti = if app.arguments.len() > 1usize && origin_hdr.parameters.len() > 1usize &&
                            origin_hdr.parameters[1usize].default_type.is_none() {
                            app.arguments[app.arguments.len() - 1usize]
                        } else { app.arguments[0usize] }
                        if let present(identity) = identity_to_generic_arg(context, ti) {
                            inferred[slot] = present(identity)
                        }
                    }
                    completes = completes && actual.is_present()
                    continue
                }
                let present(actual) = inferred[slot] else {
                    throw CheckError(CheckPhase.Type, span, "cannot infer generic type argument")
                }
                let present(product) = dependent_product_instance(context.declarations, origin, actual) else {
                    body.product_demand = present(ProductDemand.UnaryDefault(origin, actual, span))
                    throw unsupported(span)
                }
                if !owned_product_value(context.types.store, context.declarations, context.layouts, product) &&
                    context.layouts[product.module_index][product.index].layout.is_none() {
                    throw unsupported(span)
                }
                if index < generic.takes.len() && !generic.takes[index] {
                    present(read_product_type(context.types.store, product, context.layouts[product.module_index][product.index]))
                } else {
                    present(context.types.store.product_data(product))
                }
            },
            GenericType.DependentEnumeration(origin, slot) => {
                let present(actual) = inferred[slot] else {
                    throw CheckError(CheckPhase.Type, span, "cannot infer generic type argument")
                }
                let present(enumeration) = dependent_enum_instance(context.declarations, origin, actual) else {
                    body.product_demand = present(ProductDemand.UnaryEnumDefault(origin, actual, span))
                    throw unsupported(span)
                }
                present(context.types.store.enumeration_data(enumeration))
            },
            GenericType.CopyProductParameter(origin, slot) => {
                let present(actual) = inferred[slot] else {
                    throw CheckError(CheckPhase.Type, span, "cannot infer generic type argument")
                }
                present(context.types.store.product_data(try dependent_copy_product(context, mut body, origin, actual, span)))
            },
            GenericType.Store(tid) => {
                if let present((access, slot)) = context.types.store.pointer_generic_param_of(tid) {
                    let present(actual) = inferred[slot] else {
                        throw CheckError(CheckPhase.Type, span, "cannot infer generic type argument")
                    }
                    let present(concrete) = substitute_pointer(context.types.store, access, actual, context.layouts) else { throw unsupported(span) }
                    present(concrete)
                } else if let present(slot) = context.types.store.generic_param_slot(tid) {
                    match inferred[slot] {
                        present(arg) => {
                            if let present(product) = generic_arg_product(context.types.store, arg) {
                                let is_copy = context.declarations[product.module_index].products[product.index].copyable &&
                                    context.layouts[product.module_index][product.index].value_eligible
                                if !is_copy && !owned_product_value(context.types.store, context.declarations, context.layouts, product) {
                                    throw unsupported(span)
                                }
                                present(context.types.store.product_data(product))
                            } else if let GenericArgument.Store(arg_tid) = arg,
                                let present(id) = context.types.store.enumeration_of(DataType.Store(arg_tid)) {
                                let enumeration = read context.declarations[id.module_index].enumerations[id.index]
                                if (!enumeration.copyable || !enumeration.value_eligible) &&
                                    !(!enumeration.copyable && enumeration.payload_layout.is_present()) {
                                    throw unsupported(span)
                                }
                                present(context.types.store.enumeration_data(id))
                            } else {
                                generic_value_argument(context.types.store, arg)
                            }
                        },
                        none => none
                    }
                } else if context.types.store.is_symbolic_generic_type(tid) {
                    none
                } else if context.types.store.is_text_data(DataType.Store(tid)) {
                    context.types.store.find_text_data(SliceBacking.Anonymous)
                } else if store_scalar(tid).is_present() {
                    none
                } else {
                    present(DataType.Store(tid))
                }
            },
            _ => concrete_generic_type(context.types.store, parameter)
        }
        if let present(concrete) = direct {
            completes = (try call_argument(context, mut body, argument, reachable && completes, concrete)) && completes
            continue
        }
        if let GenericType.Outcome(slot, err) = parameter {
            let expected = if let present(identity) = inferred[slot] {
                let present(value) = generic_value_argument(context.types.store, identity) else { throw unsupported(span) }
                let present(ok) = context.types.store.effect_payload(value) else { throw unsupported(span) }
                present(ValueType.Outcome(OutcomeType(ok, err)))
            } else { none }
            let actual = try expression(context, mut body, argument, reachable && completes, false, false, expected)
            if let present(value) = actual {
                let ValueType.Outcome(outcome) = value else {
                    throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
                }
                if !context.types.store.effect_value_type(outcome.err).is(context.types.store.effect_value_type(err)) {
                    throw CheckError(CheckPhase.Type, span, "Outcome failure does not match the parameter type")
                }
                let identity = try outcome_success_identity(context.types.store, outcome.ok, span)
                if let present(previous) = inferred[slot] {
                    if previous.key() != identity.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                    }
                } else {
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
            }
            completes = completes && actual.is_present()
            continue
        }
        if let GenericType.Store(p_tid) = parameter, let present(slot) = context.types.store.read_generic_param_slot(p_tid) {
            let expected = if let present(ty) = inferred[slot] {
                let present(view) = readonly_generic_type(context.types.store, ty, context.layouts) else { throw unsupported(span) }
                if let present((scalar, access)) = context.types.store.scalar_place(view), let PointerAccess.Read = access { present(ValueType.Concrete(scalar)) } else { none }
            } else { none }
            let actual = try place_argument(context, mut body, argument, reachable && completes, true, true, expected)
            if let present(value) = actual {
                let present(identity) = readonly_generic_identity(context.types.store, mut body, value) else { throw unsupported(span) }
                if readonly_generic_type(context.types.store, identity, context.layouts).is_none() { throw unsupported(span) }
                if let present(previous) = inferred[slot] {
                    if previous.key() != identity.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                    }
                } else {
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
                if let present(scalar) = generic_arg_scalar(identity) {
                    try require_type(context.types.store, mut body, actual, ValueType.Concrete(scalar), span)
                }
            }
            completes = completes && actual.is_present()
            continue
        }
        if let GenericType.Store(p_tid) = parameter, let present(slot) = context.types.store.generic_param_slot(p_tid) {
            let actual = try expression(context, mut body, argument, reachable && completes)
            if let present(value) = actual {
                let present(tid) = value_type_to_store_id(context.types.store, body.integers, value) else {
                    throw unsupported(span)
                }
                let identity = GenericArgument.Store(tid)
                if let present(previous) = inferred[slot] {
                    if previous.key() != identity.key() {
                        throw CheckError(CheckPhase.Type, span, "conflicting inferred generic arguments")
                    }
                } else {
                    if generic.bounds[slot].static_bound.is_present() && !static_argument(context, identity) {
                        throw CheckError(CheckPhase.Region, node(parsed, id).span, "viewed source does not outlive the required region")
                    }
                    try require_concrete_bounds(context, generic.bounds[slot], identity, span)
                    inferred[slot] = present(identity)
                }
                if let present(scalar) = generic_arg_scalar(identity) {
                    try require_type(context.types.store, mut body, actual, ValueType.Concrete(scalar), span)
                }
                if generic.takes[index] && context.owns_value(actual) && consuming_place(parsed, body, argument) {
                    if let present(fact) = body.expressions[argument.index as usize - body.first] {
                        let already_taken = match fact.binding {
                            present(Binding.TakeOwned(_, _)) | present(Binding.TakeProductField(_, _, _, _)) => true,
                            _ => false
                        }
                        if !already_taken {
                            let _ = try take_owned_place(context, mut body, argument, argument, reachable && completes, true)
                        }
                    }
                }
            }
            completes = completes && actual.is_present()
            continue
        }
        if let GenericType.Store(p_tid) = parameter, p_tid.same(nylon_types.store.records.TypeId.unit()),
            let present(ok) = try check_generic_apply_param(context, mut body, declaration, generic, index, argument, reachable && completes, span, mut inferred) {
            completes = completes && ok
            continue
        }
        let expected = match parameter {
            GenericType.Store(tid) => {
                let present(sc) = store_scalar(tid) else { throw unsupported(span) }
                sc
            },
            _ => { throw unsupported(span) }
        }
        let actual = try expression(context, mut body, argument, reachable && completes)
        if let present(value) = actual {
            if !body.integers.unify(value, ValueType.Concrete(expected)) {
                throw CheckError(CheckPhase.Type, span, "argument does not match the parameter type")
            }
            if generic.takes[index] && consuming_place(parsed, body, argument) {
                if let present(place) = try checked_place(context, mut body, argument),
                    let Binding.Local(slot) = place.target.binding {
                    let _ = body.taken_places.insert((false, slot))
                }
            }
        }
        completes = completes && actual.is_present()
    }
    var actual_types = with_capacity<GenericArgument>(inferred.len())
    var any_missing = false
    for i in 0usize..inferred.len() {
        if inferred[i].is_none() { any_missing = true; break }
    }
    if any_missing, let present(ValueType.Product(exp)) = expected_value,
        let present(exp_app) = context.declarations[exp.module_index].products[exp.index].application.as_view() {
        let decl_src = source_file(context.sources, declaration.module_index)
        let decl_parsed = read decl_src.syntax
        let decl_bytes = decl_src.bytes.as_slice()
        let res_node = node(decl_parsed, header.result)
        if res_node.kind.is(NodeKind.TypeApply) {
            let head = node(decl_parsed, child(decl_parsed, res_node, 0u32))
            let decl_mounts = read context.package_mounts[context.sources[declaration.module_index].package_index]
            if let success(present(NominalType.Product(origin))) = capture annotation_nominal(context.sources, context.declarations,
                decl_mounts, context.libraries, declaration.module_index, head), origin.is(exp_app.origin) {
                let res_args = node(decl_parsed, child(decl_parsed, res_node, 1u32))
                var arg_idx = 0usize
                for pos in res_args.children.begin..res_args.children.end {
                    let raw = node(decl_parsed, decl_parsed.children[pos as usize])
                    if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                    if arg_idx < exp_app.arguments.len(),
                        let success(arg_ann) = capture generic_type_argument(decl_parsed, decl_parsed.children[pos as usize]),
                        arg_ann.kind.is(NodeKind.TypeName) && arg_ann.children.end - arg_ann.children.begin == 1u32,
                        let success(sp) = take capture name(decl_bytes, decl_parsed, node(decl_parsed, child(decl_parsed, arg_ann, 0u32))) {
                        for ni in 0usize..generic.names.len() {
                            if generic.names[ni].as_slice() == sp.as_slice() && inferred[ni].is_none() {
                                if let present(ga) = identity_to_generic_arg(context, exp_app.arguments[arg_idx]) {
                                    inferred[ni] = present(ga)
                                }
                                break
                            }
                        }
                    }
                    arg_idx += 1usize
                }
            }
        }
    }
    var assoc_progress = true
    while assoc_progress {
        assoc_progress = false
        for slot in 0usize..inferred.len() {
            let present(actual) = inferred[slot] else { continue }
            if slot >= generic.bounds.len() || !has_resolved_obligations(generic.bounds[slot]) { continue }
            let target_opt: interfaces.Target? = if let GenericArgument.Store(tid) = actual {
                if let present(product) = store_product_id(context, tid) { present(interfaces.Target.Product(product)) }
                else if let present(en) = store_enum_id(context, tid) { present(interfaces.Target.Enumeration(en)) }
                else if let present(sc) = store_scalar(tid) { present(interfaces.Target.Scalar(sc)) }
                else { none }
            } else { none }
            let present(target) = target_opt else { continue }
            for obligation in generic_obligations(generic.bounds[slot]) {
                if !obligation.positional.is_empty() {
                    if let interfaces.Target.Product(target_prod) = target {
                        if let present(app) = context.declarations[target_prod.module_index].products[target_prod.index].application.as_view() {
                            for pi in 0usize..obligation.positional.len() {
                                let target_slot = obligation.positional[pi]
                                if target_slot < inferred.len() && inferred[target_slot].is_none() && pi < app.arguments.len() {
                                    if let present(ga) = identity_to_generic_arg(context, app.arguments[pi]) {
                                        inferred[target_slot] = present(ga)
                                        assoc_progress = true
                                    }
                                }
                            }
                        }
                    }
                }
                if obligation.param_equalities.is_empty() { continue }
                let table = read context.declarations[obligation.contract.module_index].interfaces
                let success(instance) = capture table.erasure_instance(obligation.contract.index, target, arguments.span) else { continue }
                let assoc_len = table.associated_count(obligation.contract.index)
                for eq_entry in obligation.param_equalities {
                    let assoc_idx = eq_entry.key
                    let target_slot = eq_entry.value
                    if target_slot >= inferred.len() || inferred[target_slot].is_present() { continue }
                    if assoc_idx >= assoc_len || table.deferred_associated_type(instance, assoc_idx).is_present() ||
                        table.deferred_associated_default(instance, assoc_idx).is_present() { continue }
                    let pt = table.associated_type(instance, assoc_idx)
                    let resolved_ga: GenericArgument? = match pt {
                        Pointee.Scalar(sc) => present(GenericArgument.Store(scalar_to_store(sc))),
                        Pointee.Product(p) => present(GenericArgument.Store(context.types.store.product_data(p).id())),
                        Pointee.Enumeration(e) => present(GenericArgument.Store(context.types.store.enumeration_data(e).id())),
                        Pointee.Store(tid) => present(GenericArgument.Store(tid)),
                        _ => if let present(ti) = context.types.store.find_identity_named(pt) { identity_to_generic_arg(context, ti) } else { none }
                    }
                    if let present(ga) = resolved_ga {
                        inferred[target_slot] = present(ga)
                        assoc_progress = true
                    }
                }
            }
        }
    }
    if let present(expected) = expected_value {
        if let GenericType.Store(rtid) = generic.result {
            if let present(rslot) = context.types.store.generic_param_slot(rtid) {
                if rslot < inferred.len() && inferred[rslot].is_none() {
                    if let present(stid) = value_type_to_store_id(context.types.store, body.integers, expected) {
                        inferred[rslot] = present(GenericArgument.Store(stid))
                    }
                }
            }
        }
    }
    for i in 0usize..inferred.len() {
        let argument = inferred[i]
        if let present(actual) = argument {
            actual_types.push(actual)
        } else if let present(parameter) = generic.const_parameters.get(i), let present(initializer) = parameter.default_value {
            let owner = declaration.module_index
            let empty = List<GenericArgument>()
            let definition = Context(source_file(context.sources, owner), context.sources, FunctionId(owner, declaration.index), context.declarations,
                context.layouts, context.constants, read context.package_mounts[context.sources[owner].package_index],
                context.package_mounts, context.libraries, empty.as_slice(), context.tuples, context.types)
            let bits = try super.super.declaration.constants.scalar_expression(definition, initializer, parameter.scalar)
            actual_types.push(GenericArgument.Constant(parameter.scalar, bits))
        } else {
            throw CheckError(CheckPhase.Type, arguments.span, "cannot infer generic type argument")
        }
    }
    try super.obligations.check_thread_bounds(context, generic, actual_types, node(parsed, id).span)
    try super.obligations.check_composite_where_obligations(context, mut body, declaration, generic, actual_types, node(parsed, id).span)
    try require_all_concrete_bounds(context, generic, actual_types, arguments.span)
    var result_source: usize? = none
    let (result_data, computed_value): (DataType?, ValueType) = if let GenericType.ReadRefCell(slot, source) = generic.result {
        let returning_read = if let present(ValueType.ReadProduct(_)) = expected_value { true } else { false }
        if !projecting && !returning_read { throw unsupported(node(parsed, id).span) }
        let GenericType.RefCellParameter(owner, _) = generic.parameters[source] else { throw unsupported(arguments.span) }
        let present(cell) = ref_cell_instance(context.types.store, context.declarations, owner, actual_types[slot]) else { throw unsupported(arguments.span) }
        result_source = present(source)
        let dt = context.types.store.place(Pointee.Product(cell), PointerAccess.Read)
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else if let GenericType.DependentProduct(origin, slot) = generic.result {
        let present(product) = dependent_product_instance(context.declarations, origin, actual_types[slot]) else {
            body.product_demand = present(ProductDemand.UnaryDefault(origin, actual_types[slot], arguments.span))
            throw unsupported(arguments.span)
        }
        if !owned_product_value(context.types.store, context.declarations, context.layouts, product) &&
            context.layouts[product.module_index][product.index].layout.is_none() { throw unsupported(arguments.span) }
        let dt = context.types.store.product_data(product)
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else if let GenericType.CopyProductParameter(origin, slot) = generic.result {
        let dt = context.types.store.product_data(try dependent_copy_product(context, mut body, origin, actual_types[slot], arguments.span))
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else if let GenericType.DependentEnumeration(origin, slot) = generic.result {
        let present(enumeration) = dependent_enum_instance(context.declarations, origin, actual_types[slot]) else {
            body.product_demand = present(ProductDemand.UnaryEnumDefault(origin, actual_types[slot], arguments.span))
            throw unsupported(arguments.span)
        }
        let dt = context.types.store.enumeration_data(enumeration)
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else if let GenericType.Store(res_tid) = generic.result, let present((slot, region_slot)) = context.types.store.read_slice_generic_param_of(res_tid) {
        let present(pt) = generic_arg_pointee(context.types.store, actual_types[slot]) else { throw unsupported(arguments.span) }
        let present(se) = SliceElement.from_pointee(pt) else { throw unsupported(arguments.span) }
        let backing = if let present(b) = region_backings.get(region_slot) { *b } else { SliceBacking.Anonymous }
        (context.types.store.find_backing_view(backing, se), ValueType.TrackedSlice(se, backing))
    } else if let GenericType.TupleResult(id) = generic.result {
        let dt = try specialize_tuple_result(context, mut body, declaration.module_index, generic, id, actual_types.as_slice())
        (present(dt), ValueType.from_result(context.types.store, dt))
    } else if let GenericType.Store(res_tid) = generic.result, res_tid.same(nylon_types.store.records.TypeId.unit()) {
        try resolve_generic_unit_result(context, mut body, declaration, generic, actual_types.as_slice(), expected_value, arguments.span)
    } else if let GenericType.DeferredResult(result_id) = generic.result,
        unit_owner_product(context, declaration.module_index, node(decl_parsed, result_id)).is_present() {
        try resolve_generic_unit_result(context, mut body, declaration, generic, actual_types.as_slice(), expected_value, arguments.span)
    } else if let present(substituted) = substitute(context.types.store, generic.result, actual_types.as_slice(), context.layouts) {
        let dt = if let present(product) = context.types.store.product_of(substituted),
            context.layouts[product.module_index][product.index].region_field.is_present(),
            !generic.parameters.is_empty(),
            (if let GenericType.Store(p0) = generic.parameters[0usize] { context.types.store.mut_generic_param_slot(p0).is_present() } else { false }) {
            context.types.store.find_region_product(product, SliceBacking.Parameter(0usize))
        } else {
            present(substituted)
        }
        let vt = if let present(dt_val) = dt,
            let present((rp, SliceBacking.Parameter(src_param))) = context.types.store.region_product_of(dt_val),
            src_param < (arguments.children.end - arguments.children.begin) as usize {
            let src_arg = child(parsed, arguments, src_param as u32)
            let caller_backing = if let present(found_mut) = body.mutable_arguments.get(src_arg.index),
                let MutArgument.Parameter(caller_param) = *found_mut {
                SliceBacking.Parameter(caller_param)
            } else {
                SliceBacking.Anonymous
            }
            ValueType.RegionProduct(rp, caller_backing)
        } else if dt.is_none(), let present(product) = context.types.store.product_of(substituted),
            0usize < (arguments.children.end - arguments.children.begin) as usize {
            let src_arg = child(parsed, arguments, 0u32)
            let caller_backing = if let present(found_mut) = body.mutable_arguments.get(src_arg.index),
                let MutArgument.Parameter(caller_param) = *found_mut {
                SliceBacking.Parameter(caller_param)
            } else {
                SliceBacking.Anonymous
            }
            ValueType.RegionProduct(product, caller_backing)
        } else {
            let copied = dt
            ValueType.from_result(context.types.store, copied.or_panic())
        }
        (dt, vt)
    } else if let present(sub_vt) = substitute_value(context.types.store, generic.result, actual_types.as_slice(), context.layouts) {
        (none, sub_vt)
    } else {
        throw unsupported(arguments.span)
    }
    // A region-product result views its by-value region-product argument.
    let regional_value = if header.method_receiver.is_none(), let present(dt) = result_data {
        try regional_generic_result(context, body, generic, arguments, dt, arguments.span)
    } else { none }
    let result_value = if let present(regional) = regional_value { regional } else { computed_value }
    let span = node(parsed, id).span
    let result_never = if let present(dt) = result_data { dt.is_scalar(Scalar.Never) } else { false }
    let result_eff_ok = if let present(dt) = result_data { context.types.store.is_effect_success(dt) }
        else { if let ValueType.Optional(_) = result_value { true } else { false } }
    let (error, effect, value) = if let present(abstract) = generic.error {
        let error = if let GenericType.DependentProduct(origin, slot) = abstract {
            let present(err_prod) = dependent_product_instance(context.declarations, origin, actual_types[slot]) else {
                body.product_demand = present(ProductDemand.UnaryDefault(origin, actual_types[slot], span))
                throw unsupported(span)
            }
            if !owned_product_value(context.types.store, context.declarations, context.layouts, err_prod) &&
                context.layouts[err_prod.module_index][err_prod.index].layout.is_none() {
                throw unsupported(span)
            }
            context.types.store.product_data(err_prod)
        } else if let GenericType.Store(err_tid) = abstract, err_tid.same(nylon_types.store.records.TypeId.unit()),
            let present(err_node) = header.error {
            // A nested generic throws type (`E<P<T>>`) was deferred as Unit; resolve it per call.
            let (err_data, _) = try resolve_generic_unit_result(context, mut body, declaration, generic,
                actual_types.as_slice(), none, span, present(err_node))
            let present(resolved) = err_data else { throw unsupported(span) }
            resolved
        } else {
            let present(resolved) = substitute(context.types.store, abstract, actual_types.as_slice(), context.layouts) else { throw unsupported(span) }
            resolved
        }
        if context.types.store.effect_payload(error).is_none() || !result_eff_ok {
            throw unsupported(span)
        }
        if capturing {
            let ok = if let present(dt) = result_data, let present(p) = context.types.store.effect_payload(dt) { p }
                else if let ValueType.Optional(cp) = result_value { EffectPayload.Optional(cp) }
                else if result_never { EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.Never)) }
                else { throw unsupported(span) }
            let err = if let present(p) = context.types.store.effect_payload(error) { p }
                else { throw unsupported(span) }
            let outcome = OutcomeType(ok, err)
            (present(error), SpecializedEffect.Capture(outcome), ValueType.Outcome(outcome))
        } else {
            if !body.propagating { throw CheckError(CheckPhase.Effects, span, "throwing call requires try or capture") }
            try body.add_effect(error, span)
            (present(error), SpecializedEffect.Propagate(error), result_value)
        }
    } else {
        (none, SpecializedEffect.Plain, result_value)
    }
    body.specializations.push(Specialization(id, declaration,
        SpecializationArguments.Explicit(take actual_types, result_data, error, result_source, present(result_value)), effect))
    if completes && (!result_never || capturing) { present(value) } else { none }
}

internal fn specialize_read_call<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    declaration: FunctionDeclaration, read signature: GenericSignature, arguments: SyntaxNode,
    reachable: bool, capturing: bool = false): ValueType? throws CheckError {
    let parsed = read context.source.syntax
    let supplied = (arguments.children.end - arguments.children.begin) as usize
    let decl_header = read context.declarations[declaration.module_index].function_headers[declaration.index]
    let decl_parsed = read source_file(context.sources, declaration.module_index).syntax
    let decl_bytes = source_file(context.sources, declaration.module_index).bytes.as_slice()
    if supplied > signature.parameters.len() ||
        (supplied < signature.parameters.len() && supplied < required_parameter_count(decl_parsed, decl_header.parameters)) {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    var read_types = List<DataType>()
    var completes = true
    for index in 0usize..supplied {
        let argument = child(parsed, arguments, index as u32)
        let span = node(parsed, argument).span
        match signature.parameters[index] {
            GenericType.ReadInterface(bound) => {
                let param_mut = if index < decl_header.parameters.len(),
                    let present(op) = node(decl_parsed, decl_header.parameters[index]).operation {
                    let sp = decl_parsed.tokens[op as usize].span
                    read decl_bytes[sp.begin as usize..sp.end as usize] == b"mut"
                } else { false }
                if let success(present(value)) = capture place_argument(context, mut body, argument, reachable && completes, !param_mut) {
                    let product = if let ValueType.Product(product) = value { present(product) }
                        else if let ValueType.ReadProduct(product) = value { present(product) }
                        else if let ValueType.ReadByteProduct(product) = value { present(product) }
                        else if let ValueType.Store(tid) = value {
                            let dt = DataType.Store(tid)
                            if let present(p) = context.types.store.read_byte_product_of(dt) { present(p) }
                            else if let present((p, _)) = context.types.store.product_place(dt) { present(p) }
                            else { context.types.store.product_of(dt) }
                        }
                        else { none }
                    if let present(product) = product {
                        let _ = try context.declarations[bound.module_index].interfaces.read_instance(bound.index, product, span)
                        read_types.push(if param_mut { context.types.store.place(Pointee.Product(product), PointerAccess.Mut) } else { read_product_type(context.types.store, product, context.layouts[product.module_index][product.index]) })
                    } else if value.is_text() || (if let ValueType.Store(tid) = value { context.types.store.is_text_data(DataType.Store(tid)) } else { false }) {
                        if index < signature.takes.len() && signature.takes[index] {
                            // A bare interface taken by value keeps its Sized requirement.
                            throw CheckError(CheckPhase.Type, node(parsed, id).span, "unsatisfied interface obligation: a by-value interface argument must be sized")
                        }
                        read_types.push(context.types.store.find_text_data(SliceBacking.Anonymous).or_panic())
                    } else if value.is_bytes() || (if let ValueType.Store(tid) = value { context.types.store.is_byte_view_data(DataType.Store(tid)) } else { false }) {
                        if index < signature.takes.len() && signature.takes[index] {
                            throw CheckError(CheckPhase.Type, node(parsed, id).span, "unsatisfied interface obligation: a by-value interface argument must be sized")
                        }
                        read_types.push(context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic())
                    } else { throw unsupported(span) }
                } else {
                    let val = try expression(context, mut body, argument, reachable && completes, true)
                    let present(value) = val else { completes = false; continue }
                    let prod_opt = match value {
                        ValueType.Product(p) => present(p),
                        ValueType.ReadProduct(p) => present(p),
                        ValueType.ReadByteProduct(p) => present(p),
                        ValueType.Store(tid) => {
                            let dt = DataType.Store(tid)
                            if let present(p) = context.types.store.read_byte_product_of(dt) { present(p) }
                            else if let present((p, _)) = context.types.store.product_place(dt) { present(p) }
                            else { context.types.store.product_of(dt) }
                        },
                        _ => none
                    }
                    if let present(product) = prod_opt {
                        let _ = try context.declarations[bound.module_index].interfaces.read_instance(bound.index, product, span)
                        read_types.push(if param_mut { context.types.store.place(Pointee.Product(product), PointerAccess.Mut) } else { read_product_type(context.types.store, product, context.layouts[product.module_index][product.index]) })
                    } else if value.is_text() || (if let ValueType.Store(tid) = value { context.types.store.is_text_data(DataType.Store(tid)) } else { false }) {
                        if index < signature.takes.len() && signature.takes[index] {
                            // A bare interface taken by value keeps its Sized requirement.
                            throw CheckError(CheckPhase.Type, node(parsed, id).span, "unsatisfied interface obligation: a by-value interface argument must be sized")
                        }
                        read_types.push(context.types.store.find_text_data(SliceBacking.Anonymous).or_panic())
                    } else if value.is_bytes() || (if let ValueType.Store(tid) = value { context.types.store.is_byte_view_data(DataType.Store(tid)) } else { false }) {
                        if index < signature.takes.len() && signature.takes[index] {
                            throw CheckError(CheckPhase.Type, node(parsed, id).span, "unsatisfied interface obligation: a by-value interface argument must be sized")
                        }
                        read_types.push(context.types.store.find_tracked_slice(SliceElement.Byte, SliceBacking.Anonymous).or_panic())
                    } else { throw unsupported(span) }
                }
            },
            GenericType.Store(tid) => {
                let dt = DataType.Store(tid)
                let store = read context.types.store
                if let present(scalar) = store_scalar(tid) {
                    let expected = ValueType.Concrete(scalar)
                    let actual = try expression(context, mut body, argument, reachable && completes, false, false, present(expected))
                    if !scalar.is(Scalar.Unit) { try require_type(store, mut body, actual, expected, span) }
                    completes = completes && actual.is_present()
                } else if let present(payload) = store.optional_payload_of(dt) {
                    completes = (try call_argument_value(context, mut body, argument, reachable && completes, ValueType.Optional(payload))) && completes
                } else if let present((SliceElement.Byte, _)) = store.tracked_slice_of(dt) {
                    let actual = try expression(context, mut body, argument, reachable && completes, true)
                    completes = completes && actual.is_present()
                } else if store.read_product_place(dt).is_present() || store.read_byte_product_of(dt).is_present() {
                    let actual = try place_argument(context, mut body, argument, reachable && completes, true)
                    completes = completes && actual.is_present()
                } else if let present(p) = store.product_of(dt) {
                    let actual = try expression(context, mut body, argument, reachable && completes, false, false, present(ValueType.Product(p)))
                    completes = completes && actual.is_present()
                } else if store.tracked_slice_of(dt).is_present() {
                    let actual = try expression(context, mut body, argument, reachable && completes, false, false, none, false, false, true)
                    completes = completes && actual.is_present()
                } else if let present(e) = store.enumeration_of(dt) {
                    let actual = try expression(context, mut body, argument, reachable && completes, false, false, present(ValueType.Enumeration(e)))
                    completes = completes && actual.is_present()
                } else {
                    let actual = try expression(context, mut body, argument, reachable && completes, true)
                    completes = completes && actual.is_present()
                }
            },
            _ => {
                let actual = try expression(context, mut body, argument, reachable && completes, true)
                completes = completes && actual.is_present()
            }
        }
    }
    let (result_data, result_value): (DataType?, ValueType) = match signature.result {
        GenericType.Store(id) => { let dt = DataType.Store(id); (present(dt), ValueType.from_result(context.types.store, dt)) },
        _ => { let dt = DataType.from_scalar(Scalar.Unit); (present(dt), ValueType.from_result(context.types.store, dt)) }
    }
    let error_data = if let present(err) = signature.error {
        if let GenericType.Store(id) = err {
            let dt = DataType.Store(id)
            if context.types.store.product_of(dt).is_present() || context.types.store.enumeration_of(dt).is_present() || dt.scalar().is_present() {
                present(dt)
            } else { none }
        } else { none }
    } else { none }
    let (effect, out_value) = if let present(err_ty) = error_data {
        if !body.propagating {
            throw CheckError(CheckPhase.Effects, arguments.span, "throwing call requires try or capture")
        }
        if capturing {
            let ok_p = if let present(dt) = result_data, let present(p) = context.types.store.effect_payload(dt) { p }
                else if let ValueType.Optional(cp) = result_value { EffectPayload.Optional(cp) }
                else { EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.Unit)) }
            let err_p = if let present(p) = context.types.store.effect_payload(err_ty) { p } else { EffectPayload.Value(nylon_types.CopyPayload.Scalar(Scalar.Unit)) }
            let outcome = OutcomeType(ok_p, err_p)
            (SpecializedEffect.Capture(outcome), ValueType.Outcome(outcome))
        } else {
            try body.add_effect(err_ty, arguments.span)
            (SpecializedEffect.Propagate(err_ty), result_value)
        }
    } else {
        (SpecializedEffect.Plain, result_value)
    }
    body.specializations.push(Specialization(id, declaration, SpecializationArguments.ReadProducts(take read_types), effect))
    if completes { present(out_value) } else { none }
}

internal fn bound_instance_method<region r>(read context: Context<region r>, read base: CheckedPlace, product: ProductId,
    member: SyntaxNode): FunctionId? throws CheckError {
    let root = base.path.root
    if !root.parameter || !base.path.fields.is_empty() { return none }
    let owner = context.owner.module_index
    let scope = read context.declarations[owner]
    let origin = scope.parameter_owners[context.owner.index]
    if origin >= scope.function_headers.len() { return none }
    let header = read scope.function_headers[origin]
    let present(signature) = header.generics.as_view() else { return none }
    let param_slot = if header.method_receiver.is_present() {
        if root.index == 0usize { return none } else { root.index - 1usize }
    } else { root.index }
    if param_slot >= signature.parameters.len() { return none }
    let parsed = read context.source.syntax
    let bytes = context.source.bytes.as_slice()
    let method = try name(bytes, parsed, member)
    let parameter = signature.parameters[param_slot]
    if let GenericType.Store(p_tid) = parameter,
        let present(index) = context.types.store.mut_generic_param_slot(p_tid),
        let present((contract, _)) = try typed_bound_method(context.declarations, signature.bounds[index], method, member.span) {
        let table = read context.declarations[contract.module_index].interfaces
        let witness = try table.read_instance(contract.index, product, member.span)
        return table.witness_method(witness, method)
    }
    // A `read value: T` (or by-value) parameter calls the method of the bound that declares it, even when the
    // concrete type has another interface method of the same name (`Debug.fmt` beside `Display.fmt`).
    let shared_slot = if let GenericType.Store(p_tid) = parameter {
        if let present(i) = context.types.store.read_generic_param_slot(p_tid) { present(i) }
        else { context.types.store.generic_param_slot(p_tid) }
    } else { none }
    if let present(index) = shared_slot,
        let present((contract, _)) = try typed_bound_method(context.declarations, signature.bounds[index], method, member.span),
        let success(witness) = capture context.declarations[contract.module_index].interfaces.read_instance(contract.index, product, member.span),
        let present(target) = context.declarations[contract.module_index].interfaces.witness_method(witness, method) {
        return present(target)
    }
    let GenericType.ReadInterface(bound) = parameter else { return none }
    let bound_table = read context.declarations[bound.module_index].interfaces
    if let success(witness) = capture bound_table.read_instance(bound.index, product, member.span),
        let present(target) = bound_table.witness_method(witness, method) {
        return present(target)
    }
    let declared = try inherited_read_contract(context.declarations, bound, method, member.span)
    let table = read context.declarations[declared.module_index].interfaces
    let instance = try table.read_instance(declared.index, product, member.span)
    present(table.read_method(instance, method))
}

internal fn default_witness_method<region r>(read context: Context<region r>, read base: CheckedPlace,
    member: SyntaxNode): FunctionId? throws CheckError {
    let root = base.path.root
    if !root.parameter || root.index != 0usize || !base.path.fields.is_empty() { return none }
    let owner = context.owner
    let present(binding) = context.declarations[owner.module_index].interface_defaults.get(owner.index) else { return none }
    let (definition, witness) = *binding
    let method = try name(context.source.bytes.as_slice(), context.source.syntax, member)
    let present(target) = context.declarations[definition.module_index].interfaces.witness_method(witness, method) else {
        if let present(contracts) = context.declarations[definition.module_index].interfaces.typed_methods(definition.index),
            contracts.contains_key(method) { return none }
        if context.declarations[definition.module_index].interfaces.abstract_methods(definition.index).contains_key(method) {
            return none
        }
        // A super-interface method the witness does not carry (a generic implementation's own method):
        // resolve it like any other receiver call on `Self`.
        if ancestor_declares_method(context.declarations, definition, method) { return none }
        throw CheckError(CheckPhase.Type, member.span, "method is not declared by this interface")
    }
    present(target)
}

fn ancestor_declares_method(read declarations: List<Declarations>, definition: interfaces.InterfaceId,
    read method: List<u8>): bool {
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
        let table = read declarations[pm].interfaces
        if let present(contracts) = table.typed_methods(pi), contracts.contains_key(method) { return true }
        if table.abstract_methods(pi).contains_key(method) || table.read_contract(pi, method).is_present() { return true }
        for edge in table.parents(pi) {
            queue.push((edge.contract.module_index, edge.contract.index))
        }
    }
    false
}

internal fn scalar_witness_method<region r>(read context: Context<region r>, scalar: Scalar, read place: CheckedPlace?,
    member: SyntaxNode): FunctionId? throws CheckError {
    if let present(base) = place.as_view(), let present(target) = try default_witness_method(context, base, member) {
        return present(target)
    }
    let method_name = try name(context.source.bytes.as_slice(), context.source.syntax, member)
    if let present(found) = try context.declarations[context.owner.module_index].interfaces.scalar_instance_method(
        scalar, method_name, member.span) {
        return present(found)
    }
    for entry in context.declarations[context.owner.module_index].imports {
        if let present(imported_mod) = entry.value.namespace {
            if let present(found) = try context.declarations[imported_mod].interfaces.scalar_instance_method(
                scalar, method_name, member.span) {
                return present(found)
            }
        }
        if let present(decl) = entry.value.nominal {
            let mod_idx = match decl {
                NominalType.Interface(id) => present(id.module_index),
                _ => none
            }
            if let present(idx) = mod_idx {
                if let present(found) = try context.declarations[idx].interfaces.scalar_instance_method(
                    scalar, method_name, member.span) {
                    return present(found)
                }
            }
        }
    }
    for lib in context.libraries {
        let lib_pkg = context.sources[lib.value].package_index
        for module_index in 0usize..context.declarations.len() {
            if context.sources[module_index].package_index != lib_pkg { continue }
            if let present(found) = try context.declarations[module_index].interfaces.scalar_instance_method(
                scalar, method_name, member.span) {
                return present(found)
            }
        }
    }
    none
}

internal fn enum_witness_method<region r>(read context: Context<region r>, target: EnumId, read place: CheckedPlace?,
    member: SyntaxNode): FunctionId? throws CheckError {
    if let present(base) = place.as_view(), let present(found) = try default_witness_method(context, base, member) {
        return present(found)
    }
    let method_name = try name(context.source.bytes.as_slice(), context.source.syntax, member)
    if let present(found) = try context.declarations[context.owner.module_index].interfaces.enum_instance_method(
        target, method_name, member.span) {
        return present(found)
    }
    for entry in context.declarations[context.owner.module_index].imports {
        if let present(imported_mod) = entry.value.namespace {
            if let present(found) = try context.declarations[imported_mod].interfaces.enum_instance_method(
                target, method_name, member.span) {
                return present(found)
            }
        }
        if let present(decl) = entry.value.nominal {
            let mod_idx = match decl {
                NominalType.Interface(id) => present(id.module_index),
                _ => none
            }
            if let present(idx) = mod_idx {
                if let present(found) = try context.declarations[idx].interfaces.enum_instance_method(
                    target, method_name, member.span) {
                    return present(found)
                }
            }
        }
    }
    for lib in context.libraries {
        let lib_pkg = context.sources[lib.value].package_index
        for module_index in 0usize..context.declarations.len() {
            if context.sources[module_index].package_index != lib_pkg { continue }
            if let present(found) = try context.declarations[module_index].interfaces.enum_instance_method(
                target, method_name, member.span) {
                return present(found)
            }
        }
    }
    none
}

// A by-value generic parameter (`take x: R`, `x: R`, `take h: Holder<R>`) whose substituted type
// is a region product (`SliceReader<region r>`, or a region-free application that stores one).
internal fn by_value_generic_parameter(read store: nylon_types.TypeStore, value: GenericType, owned: bool): bool {
    if let GenericType.Store(tid) = value {
        if store.generic_param_slot(tid).is_present() { return true }
        return owned && tid.same(nylon_types.store.records.TypeId.unit())
    }
    owned && dependent_product_parts(value).is_present()
}

// Such a parameter carries its region as its own backing, like a format message parameter.
fn regional_by_value(mut store: nylon_types.TypeStore, read layouts: List<List<ProductState>>, value: DataType, slot: usize): DataType? {
    let present(product) = store.product_of(value) else { return none }
    if layouts[product.module_index][product.index].region_field.is_none() { return none }
    present(store.region_product(product, SliceBacking.Parameter(slot)))
}

// A specialized free function whose result is a region product views its one by-value region-product
// parameter (`regional_by_value`), so the call's result takes that argument's backing.
internal fn regional_generic_result<region r>(read context: Context<region r>, read body: Body,
    read generic: GenericSignature, arguments: SyntaxNode, result: DataType, span: Span): ValueType? throws CheckError {
    let present(product) = context.types.store.product_of(result) else { return none }
    if context.layouts[product.module_index][product.index].region_field.is_none() { return none }
    let parsed = read context.source.syntax
    let supplied = (arguments.children.end - arguments.children.begin) as usize
    var count = 0usize
    var found = SliceBacking.Anonymous
    for index in 0usize..supplied {
        if index >= generic.parameters.len() { break }
        let owned = index < generic.takes.len() && generic.takes[index]
        if !by_value_generic_parameter(context.types.store, generic.parameters[index], owned) { continue }
        let argument = child(parsed, arguments, index as u32)
        if let present(fact) = body.expressions[argument.index as usize - body.first],
            let present(ValueType.RegionProduct(_, backing)) = fact.scalar {
            count += 1usize
            found = backing
        }
    }
    if count != 1usize { return none }
    if let SliceBacking.Temporary(_) = found { throw unsupported(span) }
    present(ValueType.RegionProduct(product, found))
}

fn value_to_data(mut store: nylon_types.TypeStore, value: ValueType): DataType {
    match value {
        ValueType.Concrete(scalar) => DataType.from_scalar(scalar),
        ValueType.Product(id) => store.product_data(id),
        ValueType.ReadProduct(id) => store.place(Pointee.Product(id), PointerAccess.Read),
        ValueType.MutReceiverResult(id) => store.place(Pointee.Product(id), PointerAccess.Mut),
        ValueType.ReadByteProduct(id) => store.read_byte_product(id),
        ValueType.Enumeration(id) => store.enumeration_data(id),
        ValueType.Optional(payload) => store.optional_data(payload),
        ValueType.Outcome(outcome) => store.outcome_data(outcome),
        ValueType.Array(array) => store.array_data(array),
        ValueType.Store(tid) => DataType.Store(tid),
        ValueType.ByteSlicePointer(acc) => store.byte_slice_pointer(acc),
        ValueType.DoublePointer(access, inner) => {
            let inner_id = store.thin_pointer(inner).id()
            let mode = if let PointerAccess.Mut = access { nylon_types.store.records.ParameterMode.Mut } else { nylon_types.store.records.ParameterMode.Read }
            DataType.Store(store.pointer_type(inner_id, mode))
        },
        ValueType.Text(SliceBacking.Temporary(_)) => store.text_data(SliceBacking.Anonymous),
        ValueType.Text(b) => store.text_data(b),
        ValueType.TrackedSlice(se, b) => store.backing_view(b, se),
        ValueType.MutableBytes(b) => store.mutable_bytes(b),
        ValueType.RegionProduct(id, b) => store.region_product(id, b),
        ValueType.ExclusiveByteDescriptor(id, b) => store.exclusive_byte_descriptor(id, b),
        ValueType.ScalarView(sc, m) => store.place(Pointee.Scalar(sc), if m { PointerAccess.Mut } else { PointerAccess.Read }),
        ValueType.AtomicPlace(sc) => store.read_atomic_pointer(sc),
        ValueType.AtomicOrdering => store.ordering_data(),
        ValueType.VaList => store.va_list_data(),
        ValueType.Callable(id) => store.callable_data(id),
        ValueType.Erased(shape) | ValueType.ErasedPointer(_, shape) => store.erased_data(shape),
        ValueType.RawBytePointer(id, _) => store.raw_byte_pointer(id),
        _ => panic("unsupported specialization result value")
    }
}

// The existing application a parameter annotation written over the generic parameters
// (`Slot<T>`, nested as in `Shared<Slot<T>>`) names at one instance.
fn unit_parameter_product(read store: nylon_types.TypeStore, read sources: List<SourceModule>,
    read declarations: List<Declarations>, owner: usize, read names: List<List<u8>>,
    read arguments: [GenericArgument], target: SyntaxNode): ProductId? {
    if !target.kind.is(NodeKind.TypeApply) { return none }
    let decl_src = source_file(sources, owner)
    let decl_parsed = read decl_src.syntax
    let decl_bytes = decl_src.bytes.as_slice()
    let head = node(decl_parsed, child(decl_parsed, target, 0u32))
    let head_name_node: SyntaxNode? = if head.kind.is(NodeKind.TypeName) && head.children.end - head.children.begin == 1u32 {
        present(node(decl_parsed, child(decl_parsed, head, 0u32)))
    } else if head.kind.is(NodeKind.Name) {
        present(head)
    } else { none }
    let present(hn) = head_name_node else { return none }
    let success(sp) = take capture name(decl_bytes, decl_parsed, hn) else { return none }
    var origin_opt: ProductId? = none
    if let present(found) = declarations[owner].type_names.get(sp), let NominalType.Product(p) = *found {
        origin_opt = present(p)
    } else if let present(imp) = declarations[owner].imports.get(sp), let present(NominalType.Product(p)) = imp.nominal {
        origin_opt = present(p)
    }
    let present(origin) = origin_opt else { return none }
    let res_args = node(decl_parsed, child(decl_parsed, target, 1u32))
    var wanted = List<TypeIdentity>()
    for pos in res_args.children.begin..res_args.children.end {
        let raw = node(decl_parsed, decl_parsed.children[pos as usize])
        if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
        let success(arg_ann) = capture generic_type_argument(decl_parsed, decl_parsed.children[pos as usize]) else { return none }
        var resolved_ti: TypeIdentity? = none
        if arg_ann.kind.is(NodeKind.TypeApply) {
            if let present(inner) = unit_parameter_product(store, sources, declarations, owner, names, arguments, arg_ann) {
                resolved_ti = present(TypeIdentity.Store(store.product_data(inner).id()))
            }
        } else if arg_ann.kind.is(NodeKind.TypeName) && arg_ann.children.end - arg_ann.children.begin == 1u32,
            let success(asp) = take capture name(decl_bytes, decl_parsed, node(decl_parsed, child(decl_parsed, arg_ann, 0u32))) {
            for ni in 0usize..names.len() {
                if names[ni].as_slice() == asp.as_slice() && ni < arguments.len() {
                    resolved_ti = arguments[ni].find_identity(store)
                    break
                }
            }
            if resolved_ti.is_none(), let present(sc) = primitive_scalar(asp.as_slice()) {
                resolved_ti = store.find_identity_named(Pointee.Scalar(sc))
            }
            if resolved_ti.is_none(), let present(found) = declarations[owner].type_names.get(asp) {
                match *found {
                    NominalType.Product(p) => { resolved_ti = store.find_identity_named(Pointee.Product(p)) },
                    NominalType.Enumeration(e) => { resolved_ti = store.find_identity_named(Pointee.Enumeration(e)) },
                    _ => {}
                }
            }
        }
        let present(ti) = resolved_ti else { return none }
        wanted.push(ti)
    }
    if wanted.is_empty() { return none }
    let candidates = read declarations[origin.module_index].products
    for ci in 0usize..candidates.len() {
        if let present(app) = candidates[ci].application.as_view(),
            app.origin.is(origin) && app.arguments.len() >= wanted.len() {
            var eq = true
            for wi in 0usize..wanted.len() {
                if !same_type_identity(app.arguments[wi], wanted[wi]) { eq = false; break }
            }
            if eq { return present(ProductId(origin.module_index, ci)) }
        }
    }
    none
}

internal fn intern_specialization(mut store: nylon_types.TypeStore, take request: Specialization, read sources: List<SourceModule>,
    read layouts: List<List<ProductState>>, mut declarations: List<Declarations>,
    mut instances: Map<(usize, bool, usize, List<(usize, usize, usize)>), FunctionId>,
    mut pending: Deque<DefinitionWork>,
    record_queries: bool,
    read reusable_instances: Set<(usize, bool, usize, List<(usize, usize, usize)>)>,
    mut reused_keys: List<(usize, bool, usize, List<(usize, usize, usize)>)>,
    mut new_instance_keys: Map<(usize, usize), (usize, bool, usize, List<(usize, usize, usize)>)>): FunctionId throws CheckError {
    let owner = request.declaration.module_index
    let declaration = request.declaration.index
    let (explicit, read_types, result, error, result_source) = match take request.arguments {
        SpecializationArguments.Explicit(values, result_dt, error, source, result_vt) => {
            let res_dt = if let present(dt) = result_dt { dt }
                else if let present(vt) = result_vt { value_to_data(mut store, vt) }
                else { DataType.from_scalar(Scalar.Unit) }
            (take values, List<DataType>(), res_dt, error, source)
        },
        SpecializationArguments.ReadProducts(values) => {
            let present(gen) = declarations[owner].function_headers[declaration].generics.as_view() else { throw unsupported(Span(0, 0, 0)) }
            let res_ty = match gen.result {
                GenericType.Store(id) => DataType.Store(id),
                _ => DataType.from_scalar(Scalar.Unit)
            }
            let err_ty = if let present(err) = gen.error {
                if let GenericType.Store(id) = err {
                    let dt = DataType.Store(id)
                    if store.product_of(dt).is_present() || store.enumeration_of(dt).is_present() || dt.scalar().is_present() {
                        present(dt)
                    } else { none }
                } else { none }
            } else { none }
            (List<GenericArgument>(), take values, res_ty, err_ty, none)
        },
        SpecializationArguments.ConsumingMethod(body, self_type, other_type, result, definition, instance, locals) => {
            let types = alloc.vec.from_array([Pointee.Product(self_type).identity_key(), Pointee.Product(other_type).identity_key()])
            let key = (owner, true, declaration, take types)
            if let present(existing) = instances.get(key) { return *existing }
            let index = declarations[owner].functions.len()
            let parameter_owner = declarations[owner].parameters.len()
            declarations[owner].parameter_owners.push(parameter_owner)
            declarations[owner].parameters.push(take locals)
            let parameters = alloc.vec.from_array([store.product_data(self_type), store.product_data(other_type)])
            declarations[owner].functions.push(Function(NodeId(declaration as u32), body, store.product_data(result),
                take parameters, false, 0usize, InlineHint.Default, false, false, none, none, none, none, List<usize>()))
            let default_index = index
            let _ = declarations[owner].interface_defaults.insert(take default_index, (definition, instance))
            var cons_subs = Map<List<u8>, TypeIdentity>()
            let _ = cons_subs.insert(b"Self".to_vec(), TypeIdentity.Store(store.product_data(self_type).id()))
            if let present(app) = declarations[result.module_index].products[result.index].application.as_view() {
                let origin_params = read declarations[app.origin.module_index].products[app.origin.index].parameters
                let limit = if origin_params.len() < app.arguments.len() { origin_params.len() } else { app.arguments.len() }
                for si in 0usize..limit {
                    let arg_ti = app.arguments[si]
                    let _ = cons_subs.insert(origin_params[si].name.as_slice().to_vec(), arg_ti)
                }
            }
            let _ = declarations[owner].member_substitutions.insert(index + 0usize, take cons_subs)
            if record_queries {
                let stable_ok = store.is_declared_product(self_type) && store.is_declared_product(other_type)
                let is_reusable = stable_ok && reusable_instances.contains(key)
                let key_copy = (key.0, key.1, key.2, key.3.as_slice().to_vec())
                let _ = instances.insert(take key, FunctionId(owner, index))
                if is_reusable {
                    reused_keys.push(take key_copy)
                } else {
                    if stable_ok {
                        let _ = new_instance_keys.insert((owner, index), take key_copy)
                    }
                    pending.push_back(DefinitionWork(FunctionId(owner, index), List<GenericArgument>()))
                }
            } else {
                let _ = instances.insert(take key, FunctionId(owner, index))
                pending.push_back(DefinitionWork(FunctionId(owner, index), List<GenericArgument>()))
            }
            return FunctionId(owner, index)
        }
    }
    var types = with_capacity<(usize, usize, usize)>(explicit.len() + read_types.len())
    for argument in explicit.as_slice() {
        types.push(argument.key())
    }
    for dt in read_types.as_slice() {
        let dk = if let present((p, place_access)) = store.product_place(dt) {
            match place_access {
                PointerAccess.Read => Pointee.Product(p).identity_key(),
                PointerAccess.Mut => (994usize, p.module_index, p.index)
            }
        } else if let present(p) = store.product_of(dt) { Pointee.Product(p).identity_key() } else if let present(p) = store.read_byte_product_of(dt) { Pointee.Product(p).identity_key() } else if let present(SliceBacking.Anonymous | SliceBacking.Static) = store.text_backing_of(dt) { (991usize, 0usize, 0usize) } else if let present((SliceElement.Byte, sb)) = store.tracked_slice_of(dt), let SliceBacking.Anonymous | SliceBacking.Static = sb { (992usize, 0usize, 0usize) } else { (993usize, dt.id().index as usize, 0usize) }
        types.push(dk)
    }
    let key = (owner, false, declaration, take types)
    if let present(existing) = instances.get(key) { return *existing }
    var stable_types = List<(usize, usize, usize)>()
    var stable_ok = record_queries
    if record_queries {
        for argument in explicit.as_slice() {
            match argument {
                GenericArgument.Store(tid) => {
                    stable_types.push((950usize, 0usize, 0usize))
                    if !store.push_structural_type_key(tid, mut stable_types) {
                        stable_ok = false
                        break
                    }
                },
                GenericArgument.Constant(sc, val) => {
                    stable_types.push((952usize, sc as usize, val as usize))
                    stable_types.push((953usize, (val >> 64u128) as usize, 0usize))
                },
                GenericArgument.DirectCallback(_) => {
                    stable_ok = false
                    break
                }
            }
        }
        if stable_ok {
            for dt in read_types.as_slice() {
                stable_types.push((951usize, 0usize, 0usize))
                if !store.push_structural_type_key(dt.id(), mut stable_types) {
                    stable_ok = false
                    break
                }
            }
        }
    }
    let (function, helpers) = {
        let header = read declarations[owner].function_headers[declaration]
        let present(signature) = header.generics.as_view() else { throw unsupported(Span(0, 0, 0)) }
        let arguments = explicit.as_slice()
        var parameters = with_capacity<DataType>(signature.parameters.len() + (header.method_receiver.is_present() as usize))
        if let present(mr) = header.method_receiver, let InherentOwner.Product(self_prod) = mr.owner {
            let recv = match mr.access {
                interfaces.Receiver.Mut => store.place(Pointee.Product(self_prod), PointerAccess.Mut),
                interfaces.Receiver.Take => store.product_data(self_prod),
                _ => read_product_type(store, self_prod, layouts[self_prod.module_index][self_prod.index])
            }
            parameters.push(recv)
        } else if let present(mr) = header.method_receiver, let InherentOwner.Slice(element) = mr.owner {
            // A member of `extend<T> [T]`: the receiver is the slice view its access asks for.
            let slice_tid = store.slice_type(element)
            let slice_identity = TypeIdentity.Store(slice_tid)
            let writable = if let interfaces.Receiver.Mut = mr.access { true } else { false }
            parameters.push(if store.identity_is_text(slice_identity) {
                if writable { store.mutable_bytes(SliceBacking.Anonymous) } else { store.text_data(SliceBacking.Anonymous) }
            } else if writable {
                DataType.Store(store.view_type(slice_tid, nylon_types.store.records.ParameterMode.Mut))
            } else if let present(pt) = store.identity_slice_element(slice_identity), let present(se) = SliceElement.from_pointee(pt) {
                store.backing_view(SliceBacking.Anonymous, se)
            } else {
                DataType.Store(store.view_type(slice_tid, nylon_types.store.records.ParameterMode.Read))
            })
        } else if let present(mr) = header.method_receiver, let InherentOwner.Outcome(outcome) = mr.owner {
            parameters.push(match mr.access {
                interfaces.Receiver.Take => DataType.Store(outcome),
                interfaces.Receiver.Mut => DataType.Store(store.view_type(outcome, nylon_types.store.records.ParameterMode.Mut)),
                _ => DataType.Store(store.view_type(outcome, nylon_types.store.records.ParameterMode.Read))
            })
        } else if let present(mr) = header.method_receiver, let InherentOwner.Text = mr.owner {
            parameters.push(store.text_data(SliceBacking.Anonymous))
        } else if let present(mr) = header.method_receiver, let InherentOwner.Scalar(scalar) = mr.owner {
            // A member of `extend bool` or a blanket primitive member: the scalar itself, or its place.
            parameters.push(if let interfaces.Receiver.Mut = mr.access { store.place(Pointee.Scalar(scalar), PointerAccess.Mut) }
                else { DataType.from_scalar(scalar) })
        } else if let present(mr) = header.method_receiver, let InherentOwner.Optional(payload) = mr.owner {
            // A member of `extend<T> T?`: the receiver is the optional itself, or a view of it.
            var components = List<nylon_types.TypeId>()
            components.push(payload)
            let optional = store.structural(nylon_types.store.records.AggregateKind.Optional, take components)
            parameters.push(match mr.access {
                interfaces.Receiver.Take => DataType.Store(optional),
                interfaces.Receiver.Mut => DataType.Store(store.view_type(optional, nylon_types.store.records.ParameterMode.Mut)),
                _ => DataType.Store(store.view_type(optional, nylon_types.store.records.ParameterMode.Read))
            })
        }
        let receiver_offset = parameters.len()
        var format_parameters = List<usize>()
        var regional_slots = List<usize>()
        var product_index = 0usize
        for value in signature.parameters.as_slice() {
            let value_slot = parameters.len()
            if let GenericType.ReadInterface(_) = value {
                if product_index >= read_types.len() { throw unsupported(Span(0, 0, 0)) }
                let rt = read_types[product_index]
                parameters.push(rt)
                product_index += 1usize
            } else if let GenericType.MutDependentProduct(origin, slot) = value {
                if slot >= arguments.len() { throw unsupported(Span(0, 0, 0)) }
                let present(product) = dependent_product_instance(declarations, origin, arguments[slot]) else { throw unsupported(Span(0, 0, 0)) }
                parameters.push(store.place(Pointee.Product(product), PointerAccess.Mut))
            } else if let GenericType.Store(v_tid) = value, let present(slot) = store.read_generic_param_slot(v_tid) {
                let present(rt) = readonly_generic_type_mut(mut store, arguments[slot], layouts) else { throw unsupported(Span(0, 0, 0)) }
                parameters.push(rt)
            } else if let GenericType.Store(v_tid) = value, let present((slot, _)) = store.read_slice_generic_param_of(v_tid) {
                let GenericArgument.Store(tid) = arguments[slot] else { throw unsupported(Span(0, 0, 0)) }
                let present(pt) = store.identity_pointee(TypeIdentity.Store(tid)) else { throw unsupported(Span(0, 0, 0)) }
                let present(se) = SliceElement.from_pointee(pt) else { throw unsupported(Span(0, 0, 0)) }
                parameters.push(store.backing_view(SliceBacking.Parameter(parameters.len()), se))
            } else if let GenericType.RefCellParameter(core, slot) = value {
                let present(rc) = ref_cell_instance(store, declarations, core, arguments[slot]) else { throw unsupported(Span(0, 0, 0)) }
                parameters.push(store.optional_cell(rc, PointerAccess.Read))
            } else if let GenericType.FormatMessage(product) = value {
                format_parameters.push(parameters.len())
                let slot = parameters.len()
                parameters.push(store.region_product(product, SliceBacking.Parameter(slot)))
            } else if let GenericType.DependentProduct2(origin, first, slot) = value {
                let present(prod) = dependent_product2_instance(store, declarations, origin, first, arguments[slot]) else {
                    throw unsupported(Span(0, 0, 0))
                }
                parameters.push(store.product_data(prod))
            } else if let present((origin, slot)) = dependent_product_parts(value) {
                let param_slot = parameters.len() - (header.method_receiver.is_present() as usize)
                let is_read_param = param_slot < signature.takes.len() && !signature.takes[param_slot]
                var resolved_prod: ProductId? = dependent_product_instance(declarations, origin, arguments[slot])
                if resolved_prod.is_none() {
                    let target_ti = arguments[slot].find_identity(store)
                    let origin_hdr = read declarations[origin.module_index].products[origin.index]
                    let use_first = origin_hdr.parameters.len() > 1usize && origin_hdr.parameters[1usize].default_type.is_present()
                    for pi in 0usize..declarations[origin.module_index].products.len() {
                        if let present(app) = declarations[origin.module_index].products[pi].application.as_view(),
                            app.origin.is(origin), !app.arguments.is_empty() {
                            let match_arg = if use_first { app.arguments[0usize] } else { app.arguments[app.arguments.len() - 1usize] }
                            if let present(t_ti) = target_ti, t_ti.same(match_arg) {
                                resolved_prod = present(ProductId(origin.module_index, pi))
                                break
                            }
                        }
                    }
                }
                if let present(prod) = resolved_prod {
                    if is_read_param {
                        parameters.push(read_product_type(store, prod, layouts[prod.module_index][prod.index]))
                    } else {
                        parameters.push(store.product_data(prod))
                    }
                } else { throw unsupported(Span(0, 0, 0)) }
            } else if let GenericType.Store(v_tid) = value, v_tid.same(nylon_types.store.records.TypeId.unit()) {
                let param_slot = parameters.len() - (header.method_receiver.is_present() as usize)
                var resolved_unit: DataType? = none
                if param_slot < header.parameters.len() {
                    let decl_src = source_file(sources, owner)
                    let decl_parsed = read decl_src.syntax
                    let decl_bytes = decl_src.bytes.as_slice()
                    let pnode = node(decl_parsed, header.parameters[param_slot])
                    let ann = node(decl_parsed, child(decl_parsed, pnode, parameter_annotation(decl_parsed, pnode)))
                    var target = ann
                    var pointer_accesses = List<PointerAccess>()
                    while target.kind.is(NodeKind.TypePointer) {
                        pointer_accesses.push(try thin_pointer_access(decl_bytes, decl_parsed, target))
                        target = node(decl_parsed, child(decl_parsed, target, 0u32))
                    }
                    if target.kind.is(NodeKind.TypeApply) {
                        let head = node(decl_parsed, child(decl_parsed, target, 0u32))
                        let head_name_node: SyntaxNode? = if head.kind.is(NodeKind.TypeName) && head.children.end - head.children.begin == 1u32 {
                            present(node(decl_parsed, child(decl_parsed, head, 0u32)))
                        } else if head.kind.is(NodeKind.Name) {
                            present(head)
                        } else { none }
                        let origin_opt: ProductId? = if let present(hn) = head_name_node,
                            let success(sp) = take capture name(decl_bytes, decl_parsed, hn) {
                            if let present(found) = declarations[owner].type_names.get(sp),
                                let NominalType.Product(p) = *found { present(p) }
                            else if let present(imp) = declarations[owner].imports.get(sp),
                                let present(NominalType.Product(p)) = imp.nominal { present(p) }
                            else { none }
                        } else { none }
                        if let present(origin) = origin_opt {
                            let res_args = node(decl_parsed, child(decl_parsed, target, 1u32))
                            var wanted = List<TypeIdentity>()
                            var all_ok = true
                            for pos in res_args.children.begin..res_args.children.end {
                                let raw = node(decl_parsed, decl_parsed.children[pos as usize])
                                if raw.kind.is(NodeKind.TypeRegionArgument) { continue }
                                let success(arg_ann) = capture generic_type_argument(decl_parsed, decl_parsed.children[pos as usize]) else { all_ok = false; break }
                                var resolved_ti: TypeIdentity? = none
                                // A nested application argument (`Shared<Slot<T>>`) names its existing instance.
                                if arg_ann.kind.is(NodeKind.TypeApply),
                                    let present(inner) = unit_parameter_product(store, sources, declarations, owner, signature.names, arguments, arg_ann) {
                                    resolved_ti = present(TypeIdentity.Store(store.product_data(inner).id()))
                                }
                                if arg_ann.kind.is(NodeKind.TypeName) && arg_ann.children.end - arg_ann.children.begin == 1u32,
                                    let success(sp) = take capture name(decl_bytes, decl_parsed, node(decl_parsed, child(decl_parsed, arg_ann, 0u32))) {
                                    for ni in 0usize..signature.names.len() {
                                        if signature.names[ni].as_slice() == sp.as_slice() && ni < arguments.len() {
                                            resolved_ti = arguments[ni].find_identity(store)
                                            break
                                        }
                                    }
                                    if resolved_ti.is_none() {
                                        if let present(sc) = primitive_scalar(sp.as_slice()) {
                                            resolved_ti = present(store.identity_named(Pointee.Scalar(sc)))
                                        } else if let present(found) = declarations[owner].type_names.get(sp) {
                                            match *found {
                                                NominalType.Product(p) => { resolved_ti = present(store.identity_named(Pointee.Product(p))) },
                                                NominalType.Enumeration(e) => { resolved_ti = present(store.identity_named(Pointee.Enumeration(e))) },
                                                _ => {}
                                            }
                                        } else if let present(imp) = declarations[owner].imports.get(sp), let present(nom) = imp.nominal {
                                            match nom {
                                                NominalType.Product(p) => { resolved_ti = present(store.identity_named(Pointee.Product(p))) },
                                                NominalType.Enumeration(e) => { resolved_ti = present(store.identity_named(Pointee.Enumeration(e))) },
                                                _ => {}
                                            }
                                        }
                                    }
                                }
                                if let present(ti) = resolved_ti { wanted.push(ti) } else { all_ok = false; break }
                            }
                            if all_ok && !wanted.is_empty() {
                                let candidates = read declarations[origin.module_index].products
                                var matched_prod: ProductId? = none
                                for ci in 0usize..candidates.len() {
                                    if let present(app) = candidates[ci].application.as_view(),
                                        app.origin.is(origin) && app.arguments.len() >= wanted.len() {
                                        var eq = true
                                        for wi in 0usize..wanted.len() {
                                            if !same_type_identity(app.arguments[wi], wanted[wi]) { eq = false; break }
                                        }
                                        if eq { matched_prod = present(ProductId(origin.module_index, ci)); break }
                                    }
                                }
                                if let present(prod) = matched_prod {
                                    if !pointer_accesses.is_empty() {
                                        var pointee = Pointee.Product(prod)
                                        var index = pointer_accesses.len()
                                        while index > 0usize {
                                            index -= 1usize
                                            let tid = store.thin_pointer_type(nylon_types.ThinPointer(pointer_accesses[index], pointee))
                                            pointee = Pointee.Store(tid)
                                            resolved_unit = present(DataType.Store(tid))
                                        }
                                    } else {
                                        let is_read_param = param_slot < signature.takes.len() && !signature.takes[param_slot]
                                        resolved_unit = present(if is_read_param {
                                            read_product_type(store, prod, layouts[prod.module_index][prod.index])
                                        } else {
                                            store.product_data(prod)
                                        })
                                    }
                                }
                            }
                        }
                    }
                }
                if let present(dt) = resolved_unit {
                    parameters.push(dt)
                } else {
                    let present(sub_ty) = substitute_mut(mut store, value, arguments, layouts) else { throw unsupported(Span(0, 0, 0)) }
                    parameters.push(sub_ty)
                }
            } else {
                let present(sub_ty) = substitute_mut(mut store, value, arguments, layouts) else { throw unsupported(Span(0, 0, 0)) }
                parameters.push(sub_ty)
            }
            // A by-value region product (`take x: R` at `R = SliceReader<region r>`).
            let value_index = value_slot - receiver_offset
            let owned_value = value_index < signature.takes.len() && signature.takes[value_index]
            if parameters.len() == value_slot + 1usize && by_value_generic_parameter(store, value, owned_value),
                let present(value_product) = store.product_of(parameters[value_slot]),
                layouts[value_product.module_index][value_product.index].region_field.is_present() {
                regional_slots.push(value_slot)
            }
        }
        // A region-product result views the one by-value region-product parameter, which then carries
        // its region as its own backing like a format message (`regional_generic_result`).
        var specialized_result = result
        if header.method_receiver.is_none() && regional_slots.len() == 1usize,
            let present(result_product) = store.product_of(result),
            layouts[result_product.module_index][result_product.index].region_field.is_present() {
            let source_slot = regional_slots[0usize]
            let current = parameters[source_slot]
            if let present(regional) = regional_by_value(mut store, layouts, current, source_slot) {
                parameters[source_slot] = regional
                specialized_result = store.region_product(result_product, SliceBacking.Parameter(source_slot))
            }
        }
        let parsed = read source_file(sources, owner).syntax
        let required = required_parameter_count(parsed, header.parameters)
        let offset = parameters.len() - signature.parameters.len()
        var helpers = List<Function>()
        for position in required..header.parameters.len() {
            let default_node = parameter_default(parsed, node(parsed, header.parameters[position])).or_panic()
            let data_type = parameters[position + offset]
            let result = if data_type.scalar().is_present() || store.optional_payload_of(data_type).is_present() { data_type }
                else if let present(SliceBacking.Anonymous) = store.text_backing_of(data_type) { store.text_data(SliceBacking.Static) }
                else if let present(SliceBacking.Static) = store.text_backing_of(data_type) { data_type }
                else { throw unsupported(node(parsed, default_node).span) }
            helpers.push(Function(default_node, default_node, result, List<DataType>(), false, 0usize,
                InlineHint.Default, false, false, none, none, none, none, List<usize>()))
        }
        let defaults = if helpers.is_empty() { none }
            else { present(DefaultArguments(required + offset, declarations[owner].functions.len() + 1usize)) }
        (Function(header.declaration, header.body, specialized_result, take parameters, false, 0usize,
            header.inline_hint, header.unsafe_call, false, none, error, defaults, result_source, take format_parameters), take helpers)
    }
    let index = declarations[owner].functions.len()
    declarations[owner].parameter_owners.push(declaration + 0usize)
    declarations[owner].functions.push(take function)
    if !explicit.is_empty() {
        let key = escaping_closure_key(declaration, explicit.as_slice())
        let entry = if let present(found) = declarations[owner].escaping_closures.get(key) {
            present((found.0.index, ProductId(found.1.module_index, found.1.index), FunctionId(found.2.module_index, found.2.index)))
        } else { none }
        if let present((literal, environment, invoke)) = entry {
            let _ = declarations[owner].closure_envs.insert((index, literal), (environment, invoke))
        }
    }
    if let present(mr) = declarations[owner].function_headers[declaration].method_receiver,
        let InherentOwner.Product(recv_prod) = mr.owner,
        let present(app) = declarations[recv_prod.module_index].products[recv_prod.index].application.as_view() {
        let origin_params = read declarations[app.origin.module_index].products[app.origin.index].parameters
        let limit = if origin_params.len() < app.arguments.len() { origin_params.len() } else { app.arguments.len() }
        var recv_subs = Map<List<u8>, TypeIdentity>()
        for si in 0usize..limit {
            let arg_ti = app.arguments[si]
            let _ = recv_subs.insert(origin_params[si].name.as_slice().to_vec(), arg_ti)
        }
        if !recv_subs.is_empty() {
            let _ = declarations[owner].member_substitutions.insert(index + 0usize, take recv_subs)
        }
    }
    if let present(inherited) = declarations[owner].header_substitutions.get(declaration) {
        var subs = Map<List<u8>, TypeIdentity>()
        var names = inherited.keys()
        while let present(spelling) = names.next() {
            let _ = subs.insert(spelling.as_slice().to_vec(), *inherited.get(spelling).or_panic())
        }
        let _ = declarations[owner].member_substitutions.insert(index + 0usize, take subs)
    }
    let _ = instances.insert(take key, FunctionId(owner, index))
    let stable_key = if stable_ok { present((owner + 0usize, false, declaration + 0usize, take stable_types)) } else { none }
    var was_reused = false
    match take stable_key {
        present(sk) => {
            if helpers.is_empty() && reusable_instances.contains(sk) {
                reused_keys.push(take sk)
                was_reused = true
            } else if helpers.is_empty() {
                let _ = new_instance_keys.insert((owner + 0usize, index + 0usize), take sk)
            }
        },
        none => {}
    }
    if !was_reused {
        pending.push_back(DefinitionWork(FunctionId(owner, index), take explicit))
        for helper in take helpers {
            let helper_index = declarations[owner].functions.len()
            let parameter_owner = declarations[owner].parameter_owners[index]
            declarations[owner].parameter_owners.push(parameter_owner)
            declarations[owner].functions.push(take helper)
            pending.push_back(DefinitionWork(FunctionId(owner, helper_index), List<GenericArgument>()))
        }
    }
    FunctionId(owner, index)
}

fn consuming_type_params(read bytes: [u8], read parsed: Parsed, binder_id: NodeId): List<(List<u8>, SyntaxNode?)> throws CheckError {
    var result = List<(List<u8>, SyntaxNode?)>()
    let binder = node(parsed, binder_id)
    if binder.kind.is(NodeKind.GenericParameters) {
        for pos in binder.children.begin..binder.children.end {
            let param = node(parsed, parsed.children[pos as usize])
            if param.kind.is(NodeKind.GenericParameter) && param.children.end > param.children.begin {
                let pname = try name(bytes, parsed, node(parsed, child(parsed, param, 0u32)))
                let bnd = if param.children.end - param.children.begin >= 2u32 {
                    let second = node(parsed, child(parsed, param, 1u32))
                    if second.kind.is(NodeKind.Bounds) { present(second) } else { none }
                } else { none }
                result.push((take pname, bnd))
            }
        }
    } else if binder.kind.is(NodeKind.GenericParameter) && binder.children.end > binder.children.begin {
        let pname = try name(bytes, parsed, node(parsed, child(parsed, binder, 0u32)))
        let bnd = if binder.children.end - binder.children.begin >= 2u32 {
            let second = node(parsed, child(parsed, binder, 1u32))
            if second.kind.is(NodeKind.Bounds) { present(second) } else { none }
        } else { none }
        result.push((take pname, bnd))
    }
    result
}

fn consuming_find_callable_bound(read parsed: Parsed, bounds_opt: SyntaxNode?): SyntaxNode? {
    let present(bounds) = bounds_opt else { return none }
    for pos in bounds.children.begin..bounds.children.end {
        let item = node(parsed, parsed.children[pos as usize])
        if item.kind.is(NodeKind.TypeCallable) { return present(item) }
    }
    none
}

fn consuming_item_data_type<region r>(read context: Context<region r>, definition: interfaces.InterfaceId,
    instance_index: usize): DataType? {
    let table = read context.declarations[definition.module_index].interfaces
    let assoc_count = table.associated_count(definition.index)
    for ai in 0usize..assoc_count {
        if table.associated_name(definition.index, ai).as_slice() == b"Item" {
            if table.deferred_associated_type(instance_index, ai).is_none() &&
                table.deferred_associated_default(instance_index, ai).is_none() {
                let pt = table.associated_type(instance_index, ai)
                return match pt {
                    Pointee.Scalar(sc) => present(DataType.from_scalar(sc)),
                    Pointee.Product(p) => present(context.types.store.product_data(p)),
                    Pointee.Enumeration(e) => present(context.types.store.enumeration_data(e)),
                    Pointee.Store(tid) => present(DataType.Store(tid)),
                    _ => if let present(ti) = context.types.store.find_identity_named(pt) { present(DataType.Store(ti.id())) } else { none }
                }
            }
        }
    }
    none
}

fn consuming_scan_captures(read bytes: [u8], read parsed: Parsed, root: NodeId,
    mut closure_locals: Set<List<u8>>): (List<(List<u8>, NodeId)>, Set<List<u8>>) {
    var seen_captures = Set<List<u8>>()
    var written_captures = Set<List<u8>>()
    var capture_nodes = List<(List<u8>, NodeId)>()
    var pending = List<NodeId>()
    pending.push(root)
    while let present(current) = pending.pop() {
        let part = node(parsed, current)
        if part.kind.is(NodeKind.Binding) && part.children.end - part.children.begin >= 2u32 {
            let pat = node(parsed, child(parsed, part, 0u32))
            if pat.kind.is(NodeKind.Name) {
                match take capture name(bytes, parsed, pat) {
                    success(lname) => { let _ = closure_locals.insert(take lname) },
                    failure(_) => {}
                }
            }
            pending.push(child(parsed, part, 1u32))
            continue
        }
        if part.kind.is(NodeKind.For) && part.children.end - part.children.begin >= 3u32 {
            let pat = node(parsed, child(parsed, part, 0u32))
            if pat.kind.is(NodeKind.Name) {
                match take capture name(bytes, parsed, pat) {
                    success(lname) => { let _ = closure_locals.insert(take lname) },
                    failure(_) => {}
                }
            }
            pending.push(child(parsed, part, 2u32))
            pending.push(child(parsed, part, 1u32))
            continue
        }
        if part.kind.is(NodeKind.Assign) && part.children.end - part.children.begin >= 2u32 {
            var lhs = child(parsed, part, 0u32)
            while (node(parsed, lhs).kind.is(NodeKind.Field) || node(parsed, lhs).kind.is(NodeKind.Index)) &&
                node(parsed, lhs).children.end > node(parsed, lhs).children.begin {
                lhs = child(parsed, node(parsed, lhs), 0u32)
            }
            if node(parsed, lhs).kind.is(NodeKind.Name),
                let success(wname) = take capture name(bytes, parsed, node(parsed, lhs)) {
                let _ = written_captures.insert(wname.as_slice().to_vec())
            }
        }
        if part.kind.is(NodeKind.Field) && part.children.end > part.children.begin {
            pending.push(child(parsed, part, 0u32))
            continue
        }
        if part.kind.is(NodeKind.Name), let success(cname) = take capture name(bytes, parsed, part) {
            if !closure_locals.contains(cname) && !seen_captures.contains(cname) {
                let _ = seen_captures.insert(cname.as_slice().to_vec())
                capture_nodes.push((cname.as_slice().to_vec(), current))
            }
            continue
        }
        var cpos = part.children.end
        while cpos > part.children.begin {
            cpos -= 1u32
            let child_node = parsed.children[cpos as usize]
            pending.push(child_node)
        }
    }
    (take capture_nodes, take written_captures)
}

internal fn specialize_consuming_method<region r>(read context: Context<region r>, mut body: Body, id: NodeId,
    declaration: NodeId, definition: interfaces.InterfaceId, instance_index: usize,
    self_type: ProductId, base: NodeId, temporary: bool, arguments: SyntaxNode,
    reachable: bool): ValueType? throws CheckError {
    match capture super.super.interface_solving.interface_defaults.specialize_consuming_method(context, mut body, id,
        declaration, definition, instance_index, self_type, base, temporary, arguments, reachable) {
        success(res) => { return res },
        failure(err) => {
            let is_feature = if let CheckPhase.Feature = err.phase { true } else { false }
            if !is_feature || body.product_demand.is_present() || body.closure_demand.is_present() {
                throw err
            }
        }
    }
    let source = context.source
    let parsed = read source.syntax
    let bytes = source.bytes.as_slice()
    let owner = context.owner.module_index
    let def_source = source_file(context.sources, definition.module_index)
    let def_parsed = read def_source.syntax
    let def_bytes = def_source.bytes.as_slice()
    let member = node(def_parsed, declaration)
    let shape = try interfaces.method_shape(def_bytes, def_parsed, member)
    let present(binder_id) = shape.type_binder else { throw unsupported(arguments.span) }
    let present(method_body) = shape.body else { throw unsupported(arguments.span) }
    if shape.parameters.len() != 1usize { throw unsupported(arguments.span) }
    if arguments.children.end - arguments.children.begin != 1u32 {
        throw CheckError(CheckPhase.Type, arguments.span, "function argument count does not match its parameters")
    }
    let result_node = node(def_parsed, shape.result)
    if !result_node.kind.is(NodeKind.TypeApply) || result_node.children.end - result_node.children.begin != 2u32 {
        throw unsupported(result_node.span)
    }
    let def_mounts = read context.package_mounts[context.sources[definition.module_index].package_index]
    let present(NominalType.Product(origin)) = try annotation_nominal(context.sources, context.declarations,
        def_mounts, context.libraries, definition.module_index, node(def_parsed, child(def_parsed, result_node, 0u32))) else {
        throw unsupported(result_node.span)
    }
    let receiver_span = node(parsed, base).span
    if !owned_product_value(context.types.store, context.declarations, context.layouts, self_type) {
        throw unsupported(receiver_span)
    }
    let tparams = try consuming_type_params(def_bytes, def_parsed, binder_id)
    if tparams.is_empty() || tparams.len() > 2usize { throw unsupported(arguments.span) }
    let argument = child(parsed, arguments, 0u32)
    let span = node(parsed, argument).span
    let last_idx = tparams.len() - 1usize
    let callable_bound = consuming_find_callable_bound(def_parsed, tparams[last_idx].1)

    if callable_bound.is_none() {
        // Non-callable generic consuming method (e.g., chain<U: Iterator>(take other: U): Chained<Self, U>)
        if tparams.len() != 1usize { throw unsupported(span) }
        let present(bounds) = tparams[0usize].1 else { throw unsupported(span) }
        if bounds.children.end - bounds.children.begin != 1u32 { throw unsupported(span) }
        let contract = try nominal_bound(context.sources, context.declarations, def_mounts, context.libraries,
            definition.module_index, node(def_parsed, child(def_parsed, bounds, 0u32)))
        if !temporary && (try take_owned_place(context, mut body, base, base, reachable, true)).is_none() {
            throw CheckError(CheckPhase.Ownership, receiver_span, "cannot move out of a viewed place")
        }
        let actual = try expression(context, mut body, argument, reachable)
        if actual.is_none() { return none }
        let present(ValueType.Product(other_type)) = actual else { throw unsupported(span) }
        if !owned_product_value(context.types.store, context.declarations, context.layouts, other_type) { throw unsupported(span) }
        let _ = try context.declarations[contract.module_index].interfaces.read_instance(contract.index, other_type, span)
        let key = binary_product_key(origin, Pointee.Product(self_type), Pointee.Product(other_type))
        let present(product) = context.declarations[origin.module_index].binary_product_instances.get(key) else {
            body.product_demand = present(ProductDemand.Binary(BinaryProductDemand(origin, self_type, other_type, span)))
            throw unsupported(span)
        }
        if !owned_product_value(context.types.store, context.declarations, context.layouts, *product) { throw unsupported(span) }
        body.specializations.push(Specialization(id, FunctionDeclaration(definition.module_index, declaration.index as usize),
            SpecializationArguments.ConsumingMethod(method_body, self_type, other_type, *product, definition, instance_index,
                take shape.locals), if temporary { SpecializedEffect.ConsumingReceiver } else { SpecializedEffect.Plain }))
        return present(ValueType.Product(*product))
    }

    // Callable generic consuming method (e.g., map<B, F>, filter<F>, take_while<F>, skip_while<F>, inspect<F>, filter_map<B, F>, map_while<B, F>)
    if !temporary && (try take_owned_place(context, mut body, base, base, reachable, true)).is_none() {
        throw CheckError(CheckPhase.Ownership, receiver_span, "cannot move out of a viewed place")
    }
    let operand = ungroup(parsed, argument)
    let item = node(parsed, operand)
    let present(cb_node) = callable_bound else { throw unsupported(span) }
    var other_type_opt: ProductId? = none
    var cb_result_dt_opt: DataType? = none

    if item.kind.is(NodeKind.Closure) {
        let arity = item.children.end - item.children.begin
        if arity < 2u32 || arity > 5u32 { throw unsupported(item.span) }
        let has_mode = node(parsed, child(parsed, item, 0u32)).kind.is(NodeKind.Modifier)
        let offset = has_mode as u32
        var mode_taking = false
        if has_mode {
            let mode = node(parsed, child(parsed, item, 0u32)).span
            if read bytes[mode.begin as usize..mode.end as usize] == b"take" { mode_taking = true }
        }
        let parameters = node(parsed, child(parsed, item, offset))
        if !parameters.kind.is(NodeKind.Parameters) { throw unsupported(item.span) }
        let root_pos = arity - 1u32
        let root = child(parsed, item, root_pos)
        if !node(parsed, root).kind.is(NodeKind.Block) { throw unsupported(item.span) }
        let pcount = (parameters.children.end - parameters.children.begin) as usize
        var closure_locals = Set<List<u8>>()
        var param_names = List<List<u8>>()
        var param_types = List<DataType>()
        let item_dt_opt = consuming_item_data_type(context, definition, instance_index)
        for pos in 0usize..pcount {
            let pnode = node(parsed, child(parsed, parameters, pos as u32))
            let pname = if pnode.children.end > pnode.children.begin {
                match take capture name(bytes, parsed, node(parsed, child(parsed, pnode, 0u32))) {
                    success(pn) => {
                        let _ = closure_locals.insert(pn.as_slice().to_vec())
                        pn
                    },
                    failure(_) => List<u8>()
                }
            } else { List<u8>() }
            param_names.push(take pname)
            let pty = if pnode.children.end - pnode.children.begin == 2u32 {
                let p_ann = node(parsed, child(parsed, pnode, 1u32))
                let base_data = try signature_type(context.types.store, context.sources, context.declarations,
                    context.layouts, context.mounts, context.libraries, owner, p_ann, true, false, false, true)
                if let present(op) = pnode.operation {
                    let osp = parsed.tokens[op as usize].span
                    let mode_b = read bytes[osp.begin as usize..osp.end as usize]
                    let acc_opt: PointerAccess? = if mode_b == b"mut" { present(PointerAccess.Mut) }
                        else if mode_b == b"read" { present(PointerAccess.Read) } else { none }
                    if let present(acc) = acc_opt {
                        if let present(sc) = base_data.scalar() { context.types.store.place(Pointee.Scalar(sc), acc) }
                        else if let present(p) = context.types.store.product_of(base_data) { context.types.store.place(Pointee.Product(p), acc) }
                        else if let present(e) = context.types.store.enumeration_of(base_data) { context.types.store.place(Pointee.Enumeration(e), acc) }
                        else if let present(a) = context.types.store.array_of(base_data) { context.types.store.place(Pointee.Array(a), acc) }
                        else { base_data }
                    } else { base_data }
                } else { base_data }
            } else if let present(idt) = item_dt_opt {
                if let present(op) = pnode.operation {
                    let osp = parsed.tokens[op as usize].span
                    let mode_b = read bytes[osp.begin as usize..osp.end as usize]
                    let acc_opt: PointerAccess? = if mode_b == b"mut" { present(PointerAccess.Mut) }
                        else if mode_b == b"read" { present(PointerAccess.Read) } else { none }
                    if let present(acc) = acc_opt {
                        if let present(sc) = idt.scalar() { context.types.store.place(Pointee.Scalar(sc), acc) }
                        else if let present(p) = context.types.store.product_of(idt) { context.types.store.place(Pointee.Product(p), acc) }
                        else if let present(e) = context.types.store.enumeration_of(idt) { context.types.store.place(Pointee.Enumeration(e), acc) }
                        else if let present(a) = context.types.store.array_of(idt) { context.types.store.place(Pointee.Array(a), acc) }
                        else { idt }
                    } else { idt }
                } else { idt }
            } else { throw unsupported(pnode.span) }
            param_types.push(pty)
        }
        let (capture_nodes, written_captures) = consuming_scan_captures(bytes, parsed, root, take closure_locals)
        if let present(env_entry) = context.declarations[owner].closure_envs.get((context.owner.index, operand.index)) {
            let env_id = env_entry.0
            let invoke_fn = env_entry.1
            for ci in 0usize..capture_nodes.len() {
                let cap_name = read capture_nodes[ci].0
                let cap_node = capture_nodes[ci].1
                let present(captured) = context.resolve(body, cap_name) else { continue }
                let (is_param, src_slot) = match captured.binding {
                    Binding.Local(idx) => (false, idx),
                    Binding.Parameter(idx) => (true, idx),
                    _ => { continue }
                }
                let is_owned = context.owns_value(captured.scalar)
                let moved = mode_taking && is_owned
                if moved {
                    let _ = try take_owned_place(context, mut body, cap_node, cap_node, true, true)
                } else if !mode_taking && (is_owned || written_captures.contains(cap_name)) {
                    if is_param { let _ = body.addressed_parameters.insert(src_slot + 0usize) }
                    else { let _ = body.addressed_locals.insert(src_slot + 0usize) }
                }
                body.captures.push(ClosureCapture(operand, is_param, src_slot, ci, moved))
            }
            body.record(operand, Fact(present(ValueType.Product(env_id)), present(Binding.ClosureConstruct(env_id)), none))
            if argument.index != operand.index {
                body.record(argument, Fact(present(ValueType.Product(env_id)), present(Binding.ClosureConstruct(env_id)), none))
            }
            other_type_opt = present(env_id)
            cb_result_dt_opt = present(context.declarations[invoke_fn.module_index].functions[invoke_fn.index].result)
        } else {
            var capture_specs = List<ClosureCaptureSpec>()
            for ci in 0usize..capture_nodes.len() {
                let cap_name = read capture_nodes[ci].0
                let cap_node = capture_nodes[ci].1
                let present(captured) = context.resolve(body, cap_name) else { continue }
                let present(val) = captured.scalar else { throw unsupported(node(parsed, cap_node).span) }
                let present(base_dt) = capture_data_type(context, mut body, val) else { throw unsupported(node(parsed, cap_node).span) }
                let is_owned = context.owns_value(captured.scalar)
                let is_written = written_captures.contains(cap_name)
                let cap_dt = if !mode_taking && (is_owned || is_written) && !context.types.store.is_place(base_dt) {
                    let acc = if is_written || (captured.writable && context.types.store.enumeration_of(base_dt).is_none()) { PointerAccess.Mut } else { PointerAccess.Read }
                    if let present(sc) = base_dt.scalar() { context.types.store.place(Pointee.Scalar(sc), acc) }
                    else if let present(p) = context.types.store.product_of(base_dt) { context.types.store.place(Pointee.Product(p), acc) }
                    else if let present(e) = context.types.store.enumeration_of(base_dt) { context.types.store.place(Pointee.Enumeration(e), acc) }
                    else if let present(a) = context.types.store.array_of(base_dt) { context.types.store.place(Pointee.Array(a), acc) }
                    else { base_dt }
                } else { base_dt }
                let cap_writable = captured.writable || mode_taking
                capture_specs.push(ClosureCaptureSpec(cap_name.as_slice().to_vec(), cap_dt, cap_writable))
            }
            let res_dt = if root_pos >= offset + 2u32 {
                let ann_id = child(parsed, item, offset + 1u32)
                let ann = node(parsed, ann_id)
                if ann.kind.is(NodeKind.TypeApply) &&
                    context.declarations[owner].product_applications.get(ann.span.begin).is_none() {
                    body.product_demand = present(ProductDemand.GenericApplyProduct(owner, ann_id, ann.span))
                    throw unsupported(ann.span)
                }
                try signature_type(context.types.store, context.sources, context.declarations, context.layouts, context.mounts,
                    context.libraries, owner, ann, true, true, false, true)
            } else if cb_node.children.end - cb_node.children.begin >= 2u32 {
                let cb_ret = node(def_parsed, child(def_parsed, cb_node, 1u32))
                if cb_ret.kind.is(NodeKind.TypeName),
                    let present(sc) = primitive_scalar(read def_bytes[cb_ret.span.begin as usize..cb_ret.span.end as usize]) {
                    DataType.from_scalar(sc)
                } else { DataType.from_scalar(Scalar.Unit) }
            } else { DataType.from_scalar(Scalar.Unit) }
            body.closure_demand = present(ClosureDemand(operand, root, res_dt, none, take capture_specs,
                take param_names, take param_types, true, mode_taking))
            throw unsupported(item.span)
        }
    } else if item.kind.is(NodeKind.Name),
        let success(spelling) = capture name(bytes, parsed, item),
        context.resolve(body, spelling).is_none() {
        if let present(env_entry) = context.declarations[owner].closure_envs.get((context.owner.index, operand.index)) {
            let env_id = env_entry.0
            let invoke_fn = env_entry.1
            body.record(operand, Fact(present(ValueType.Product(env_id)), present(Binding.ClosureConstruct(env_id)), none))
            if argument.index != operand.index {
                body.record(argument, Fact(present(ValueType.Product(env_id)), present(Binding.ClosureConstruct(env_id)), none))
            }
            other_type_opt = present(env_id)
            cb_result_dt_opt = present(context.declarations[invoke_fn.module_index].functions[invoke_fn.index].result)
        } else {
            let scope = if let present(ms) = macro_reference_scope(context.source, item.span.begin) { ms } else { owner }
            let fn_decl = try function_target(context, scope, spelling, item.span)
            if fn_decl.module_index != owner { throw unsupported(item.span) }
            let target_hdr = read context.declarations[owner].function_headers[fn_decl.index]
            var param_names = List<List<u8>>()
            var param_types = List<DataType>()
            let res_dt = if let present(fn_idx) = context.declarations[owner].definition_ids[fn_decl.index] {
                let target_fn = read context.declarations[owner].functions[fn_idx]
                for pi in 0usize..target_hdr.parameters.len() {
                    let pnode = node(parsed, target_hdr.parameters[pi])
                    let pname = try name(bytes, parsed, node(parsed, child(parsed, pnode, 0u32)))
                    param_names.push(take pname)
                }
                for pty in target_fn.parameters.as_slice() { param_types.push(pty) }
                target_fn.result
            } else {
                for pi in 0usize..target_hdr.parameters.len() {
                    let pnode = node(parsed, target_hdr.parameters[pi])
                    let pname = try name(bytes, parsed, node(parsed, child(parsed, pnode, 0u32)))
                    param_names.push(take pname)
                    let p_ann = node(parsed, child(parsed, pnode, parameter_annotation(parsed, pnode)))
                    let base_data = try signature_type(context.types.store, context.sources, context.declarations,
                        context.layouts, context.mounts, context.libraries, owner, p_ann, true, false, false, true)
                    let pty = if let present(op) = pnode.operation {
                        let osp = parsed.tokens[op as usize].span
                        let mode_b = read bytes[osp.begin as usize..osp.end as usize]
                        let acc_opt: PointerAccess? = if mode_b == b"mut" { present(PointerAccess.Mut) }
                            else if mode_b == b"read" { present(PointerAccess.Read) } else { none }
                        if let present(acc) = acc_opt {
                            if let present(sc) = base_data.scalar() { context.types.store.place(Pointee.Scalar(sc), acc) }
                            else if let present(p) = context.types.store.product_of(base_data) { context.types.store.place(Pointee.Product(p), acc) }
                            else if let present(e) = context.types.store.enumeration_of(base_data) { context.types.store.place(Pointee.Enumeration(e), acc) }
                            else if let present(a) = context.types.store.array_of(base_data) { context.types.store.place(Pointee.Array(a), acc) }
                            else { base_data }
                        } else { base_data }
                    } else { base_data }
                    param_types.push(pty)
                }
                let res_node = node(parsed, target_hdr.result)
                if !res_node.kind.is(NodeKind.Block) {
                    try signature_type(context.types.store, context.sources, context.declarations, context.layouts,
                        context.mounts, context.libraries, owner, res_node, true, true, false, true)
                } else { DataType.from_scalar(Scalar.Unit) }
            }
            body.closure_demand = present(ClosureDemand(operand, target_hdr.body, res_dt, none,
                List<ClosureCaptureSpec>(), take param_names, take param_types, true, false))
            throw unsupported(item.span)
        }
    } else {
        let actual = try expression(context, mut body, argument, reachable)
        if actual.is_none() { return none }
        let present((env_id, invoke_fn)) = closure_env_from_value(context, actual) else { throw unsupported(span) }
        other_type_opt = present(env_id)
        cb_result_dt_opt = present(context.declarations[invoke_fn.module_index].functions[invoke_fn.index].result)
    }

    let present(other_type) = other_type_opt else { throw unsupported(span) }
    let present(cb_result_dt) = cb_result_dt_opt else { throw unsupported(span) }
    let self_ti = TypeIdentity.Store(context.types.store.product_data(self_type).id())
    let other_ti = TypeIdentity.Store(context.types.store.product_data(other_type).id())
    let b_ti_opt: TypeIdentity? = if tparams.len() == 2usize {
        let unwrap_opt = if cb_node.children.end - cb_node.children.begin >= 2u32 {
            node(def_parsed, child(def_parsed, cb_node, 1u32)).kind.is(NodeKind.TypeOptional)
        } else { false }
        if unwrap_opt, let present(cp) = context.types.store.optional_payload_of(cb_result_dt) {
            if let present(cp_tid) = copy_payload_to_store_id(context.types.store, cp) {
                present(TypeIdentity.Store(cp_tid))
            } else { none }
        } else {
            present(TypeIdentity.Store(cb_result_dt.id()))
        }
    } else { none }

    let res_args = node(def_parsed, child(def_parsed, result_node, 1u32))
    var wanted = List<TypeIdentity>()
    for ai in res_args.children.begin..res_args.children.end {
        let targ = node(def_parsed, def_parsed.children[ai as usize])
        if targ.kind.is(NodeKind.TypeRegionArgument) { continue }
        let inner = if targ.kind.is(NodeKind.TypeArgument) && targ.children.end - targ.children.begin == 1u32 {
            node(def_parsed, child(def_parsed, targ, 0u32))
        } else { targ }
        let sp = read def_bytes[inner.span.begin as usize..inner.span.end as usize]
        if sp == b"Self" { wanted.push(TypeIdentity.Store(context.types.store.product_data(self_type).id())) }
        else if sp == tparams[last_idx].0.as_slice() { wanted.push(TypeIdentity.Store(context.types.store.product_data(other_type).id())) }
        else if tparams.len() == 2usize && sp == tparams[0usize].0.as_slice(), let present(bti) = b_ti_opt {
            wanted.push(TypeIdentity.Store(bti.id()))
        } else { throw unsupported(inner.span) }
    }

    var found_prod: ProductId? = none
    let candidates = read context.declarations[origin.module_index].products
    for ci in 0usize..candidates.len() {
        if let present(app) = candidates[ci].application.as_view(),
            app.origin.is(origin) && app.arguments.len() == wanted.len() {
            var eq = true
            for pi in 0usize..wanted.len() {
                if !same_type_identity(app.arguments[pi], wanted[pi]) { eq = false; break }
            }
            if eq { found_prod = present(ProductId(origin.module_index, ci)); break }
        }
    }
    let present(result_prod) = found_prod else {
        body.product_demand = present(ProductDemand.MultiGeneric(owner, origin, take wanted, span))
        throw unsupported(span)
    }
    if !owned_product_value(context.types.store, context.declarations, context.layouts, result_prod) {
        throw unsupported(span)
    }
    body.specializations.push(Specialization(id, FunctionDeclaration(definition.module_index, declaration.index as usize),
        SpecializationArguments.ConsumingMethod(method_body, self_type, other_type, result_prod, definition, instance_index,
            take shape.locals), if temporary { SpecializedEffect.ConsumingReceiver } else { SpecializedEffect.Plain }))
    present(ValueType.Product(result_prod))
}
